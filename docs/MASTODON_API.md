# Mastodon REST API — supported surface

What this is, what it deviates on, and what to expect when you talk
to sukhi-fedi with a Mastodon client. Endpoint coverage tracks the
capabilities under `api/lib/sukhi_api/capabilities/`. Discovery is
the source of truth: `mix run --eval 'IO.inspect SukhiApi.Registry.routes()'`
inside `api/` prints the live route table.

## Conventions and global deviations

- **IDs.** An account (a PostgreSQL row) has a UUIDv7; a store record has an
  integer, rendered as a decimal string. Both go out through
  `SukhiApi.Views.Id.encode/1`. Wire-format compatible with Mastodon's
  string ids; lexical ordering is **not** chronological. Snowflake
  migration is deferred (see OPEN_QUESTIONS Q6).
- **Pagination.** Standard Mastodon `max_id` / `since_id` / `min_id` /
  `limit`. Index endpoints emit `Link: <url>; rel="prev|next"` headers.
- **OAuth.** PKCE + password grant + client_credentials. Scopes are
  enforced server-side; unknown scopes are not rejected at app
  registration (a forward-compat choice — addons declare their own).
- **Bearer cache.** Verified tokens are positive-cached in
  `:sukhi_api` for 60 s (see `SukhiApi.TokenCache`); revocation has
  up to 60 s of staleness.
- **Per-token rate limit.** 300 req / 5 min (Mastodon's published
  authenticated REST default). Returns `429` with `Retry-After`.
- **Times.** Always ISO-8601 UTC.

## OAuth

| Method | Path                                | Notes |
| ------ | ----------------------------------- | ----- |
| POST   | `/api/v1/apps`                      | Returns `client_id` / `client_secret`. Scopes default to `read`. |
| POST   | `/api/v1/apps/verify_credentials`   | Echoes the app row for the bearer's client. |
| GET    | `/api/v1/sukhi/oauth/authorize`     | sukhi's own, not Mastodon's. JSON: what the signed-in browser should be shown (`login` / `pick` / `consent` / `redirect`). The page at `/oauth/authorize` is the web front's, drawn from this. |
| POST   | `/api/v1/sukhi/oauth/authorize`     | The person said yes: the redirect that carries the authorization code (JSON). |
| POST   | `/oauth/token`                      | `authorization_code`, `password`, `client_credentials`, `refresh_token`. |
| POST   | `/oauth/revoke`                     | RFC 7009; idempotent. |

## Accounts

| Method | Path                                                  | Scope |
| ------ | ----------------------------------------------------- | ----- |
| GET    | `/api/v1/accounts/verify_credentials`                 | read |
| PATCH  | `/api/v1/accounts/update_credentials`                 | write:accounts |
| GET    | `/api/v1/accounts/:id`                                | (public) |
| GET    | `/api/v1/accounts/:id/{followers,following,statuses}` | (public) |
| GET    | `/api/v1/accounts/lookup?acct=user@host&resolve=1`    | Fans out via WebFinger + ActorFetcher on miss. |
| GET    | `/api/v1/accounts/search`                             | Local handles + remote with `resolve=true`. |

**Deviation.** No `featured_tags` block on the account view (no
`featured_tags` table). The `locked` field is always `false`; we
don't have an account-level lock column yet.

## Statuses

| Method | Path | Scope |
| ------ | ---- | ----- |
| POST   | `/api/v1/statuses` | write:statuses |
| GET    | `/api/v1/statuses/:id` | (visibility-checked) |
| DELETE | `/api/v1/statuses/:id` | write:statuses |
| GET    | `/api/v1/statuses/:id/{reblogged_by,favourited_by}` | (public) |
| GET    | `/api/v1/statuses/:id/context` | Thread; remote replies require resolution first. |

`POST /api/v1/statuses` accepts `status`, `media_ids[]`,
`in_reply_to_id` (numeric local id **or** http(s) URI of a remote
note — the latter auto-fetches + mirrors via
`Federation.NoteFetcher`), `spoiler_text`, `visibility`. Polls (via
`poll[options][]`, `poll[expires_in]`, `poll[multiple]`) are
**not yet** wired into `create_status/2` — only standalone Poll
read + vote endpoints are live (see Polls below).

**Sukhi extension: `title`, `as_article` (writing an article).** A
status with a `title` is a titled post (stored in `notes.title`, the same
column an imported `Article` uses). `title` is trimmed, blank means none,
and more than 120 characters is `422` (`details.title`) — the limit is on
this write path only, never on what we import. `as_article` (boolean; the
strings `"false"` / `"0"` read as false) picks the wire type: `true` sends
an AP `Article` (with an excerpt in `summary`, because Mastodon shows an
`Article` as title + `summary` + link and drops `content`), otherwise a
`Note` with `name` and the title quoted at the head of the body. Without a
`title`, `as_article` does nothing. The wire shape lives in
`SukhiFedi.AP.Titled`. Read back, `Status.title` is the bare title.

**Sukhi extension: `delivery`.** A Status the viewer wrote themself,
within the last 2 days, carries `delivery`: `"delivering"` (still on its
way out), `"delivered"` (nothing is waiting), or `"delayed"` (a send is
being retried or was given up on). For anyone else's post it is `null`.
`DELETE /api/v1/statuses/:id` returns it for the Delete's own trip. It is
three words on purpose. `delivery_progress` is the same trip as a
timeline: `stage` is `received` → `signing` → `queued` → `sending` →
`done`, and `percent` (steps of 10, never 100 before `done`) is set only
while `sending`. No server names and no exact counts are in the API, the
web UI, or anything else the author sees (the admin pages are unchanged).
The web client shows it in a small card at the bottom right (not inside the post), stepping through the stages one at a time, about 0.3 s apart (the percent jumps to the real value, and shows 100% before "done"; the card stays 10 s after "done"),
so a fast delivery is still readable.
Read from `outbox` + `oban_jobs` by `SukhiFedi.DeliveryStatus`; Pull
Federation posts count as delivered once logged.

**Deviation.** `visibility: "direct"` rejected with
`:direct_visibility_not_supported`. Mention extraction + addressing
land with DM work (OPEN_QUESTIONS Q4).

## Interactions

| Method | Path | Scope |
| ------ | ---- | ----- |
| POST   | `/api/v1/statuses/:id/favourite` | write:favourites |
| POST   | `/api/v1/statuses/:id/unfavourite` | write:favourites |
| POST   | `/api/v1/statuses/:id/reblog` | write:statuses |
| POST   | `/api/v1/statuses/:id/unreblog` | write:statuses |
| POST   | `/api/v1/statuses/:id/{bookmark,unbookmark}` | write:bookmarks |
| POST   | `/api/v1/statuses/:id/{pin,unpin}` | write:accounts |
| GET    | `/api/v1/bookmarks` | read:bookmarks |
| GET    | `/api/v1/favourites` | read:favourites |

Local-to-local interactions emit Mastodon-shaped notifications for
the note author; remote interactions arrive via the inbox path and
notify the same way.

## Follows

| Method | Path | Scope |
| ------ | ---- | ----- |
| POST   | `/api/v1/accounts/:id/{follow,unfollow}` | write:follows |
| GET    | `/api/v1/follow_requests` | read:follows |
| GET    | `/api/v1/accounts/relationships?id[]=…` | read:follows |

Local-target follows land as `accepted` synchronously and skip the
outbox; remote-target follows ride the `sns.outbox.follow.requested`
path and flip to `accepted` when the remote's `Accept(Follow)`
returns through the inbox.

## Groups

Joining a remote group (a Bonfire `Group` actor, say) is a membership, kept
apart from a follow: a follower reads, a member may post. The paths are the
ones Bonfire's draft groups API names, so a client written for it reaches
sukhi the same way. `:id` is the group's account id, as for `follow`.

| Method | Path | Scope |
| ------ | ---- | ----- |
| POST   | `/api/v1-bonfire/groups/:id/{join,leave}` | write:follows |

Both answer with the `Relationship`, which carries `group: {member, role}`
once a membership exists (absent for any other account).

- **join** also follows the group — a member who can't see the group's posts
  has little to be a member of — then sends `Join`. Until the group's
  `Accept` comes back, `requested` is true and `group.member` is false; a
  `Reject` deletes the membership. A local account is refused (422).
- **leave** deletes the membership and sends `Leave`. The follow stays;
  `unfollow` is the separate choice. Leaving a group you aren't in is a
  200, as `unfollow` is.

Remote actor ingest mirrors the actor type and a Group's declared `openness`,
`capabilities.acceptsJoins`, and `postingRestrictedToMods`. `Account` renders
them as `group`, `group_openness`, `group_accepts_joins`, and
`group_posting_restricted_to_mods`.

Posting into a joined group is a sukhi extension on `POST /api/v1/statuses`:
pass `group_id` with the group's account id (an `audience` a client sends is
ignored: the server decides it). The post must be public, the actor must be a Group when its type is known,
accepted membership is required, and moderator-only posting is refused. The
stored note's group renders on `Status` as `group` (a normal Account object).
A post that someone else wrote counts as the group's only once that group's own
`Announce` of it has arrived; a post's own `audience` claim is not believed.
On the wire the scalar FEP-1b12 `audience` is present on both activity and
object, with the group additionally in `cc`, and the group's inbox is a
delivery recipient so Bonfire can relay the post back with `Announce`.

## Timelines

| Method | Path | Scope |
| ------ | ---- | ----- |
| GET    | `/api/v1/timelines/home` | read:statuses |
| GET    | `/api/v1/timelines/public?local=1&only_media=1` | (public) |
| GET    | `/api/v1/timelines/tag/:hashtag?local=1` | (public) |
| GET    | `/api/v1/timelines/list/:list_id` | read:lists |

Hashtags are lower-cased; the tag timeline matches case-insensitively.
Public TL defaults to `local=true`.

## Notifications

| Method | Path | Scope |
| ------ | ---- | ----- |
| GET    | `/api/v1/notifications?types[]=…&exclude_types[]=…` | read:notifications |
| GET    | `/api/v1/notifications/:id` | read:notifications |
| POST   | `/api/v1/notifications/clear` | write:notifications |
| POST   | `/api/v1/notifications/:id/dismiss` | write:notifications |

Types emitted today: `follow`, `favourite`, `reblog`. `mention`,
`poll`, `update`, `status`, `follow_request` are valid columns but
no writer hits them yet.

### Pace (sukhi's own)

*Ambient* notifications (everything but `mention` and `follow_request`, the
types in `WebPush.direct_types/0`) can be slowed and folded, per account:

- `PATCH update_credentials` takes `notification_hold_minutes` (0–1440;
  unset = never chosen, treated as 0) and `notification_grouping`
  (boolean). `verify_credentials` returns both under `source`. Changing only
  these sends no actor `Update` to peers.
- With a hold, an ambient row is invisible to the list, `:id`, `clear` and
  `dismiss` until it is that old, and is not streamed on arrival. Direct
  rows are never held. The row is stored in full at once.
- With grouping, ambient rows of one kind in a page (same post, or same type
  with no post) come back as one row, the newest, with
  `group: {accounts: [...]}` (newest first). Page with `Link` as usual: its
  `next` is the oldest id the page consumed. A group does not span pages.
- Any of the four routes also accepts `hold_minutes=N` and `grouping=true`,
  which ask for a slower pace than the account's, never a faster one. A
  client with a house pace (web-next) sends them on every call so it
  applies whatever the account chose.

The rule lives in `SukhiFedi.Notifications` (`pace/2`, `scope/3`).

### Translation

`POST /api/v1/statuses/:id/translate` (scope `read:statuses`, body or query
`lang=ja|ko|en`) answers Mastodon's `Translation`: `content` (sanitised HTML),
`spoiler_text`, `detected_source_language`, `provider` (`LibreTranslate` or
`DeepL`), and an empty `poll` and `media_attachments`. `GET /api/v2/instance`
says `configuration.translation.enabled` — true when the server has its own
translator. A translation is for the asker only: it is never stored on the
post or federated. Design and limits: [`TRANSLATION.md`](TRANSLATION.md).

- The post must be one the caller may read (`404` otherwise). A direct message
  is `403 not_translatable`, to anyone.
- The engine is the one the person chose in settings and never changes by
  itself. `deepl` (their own key) is used for public and unlisted posts; a
  followers-only post is sent to the server's own translator instead, and
  `provider` says so.
- `auto=true` (sukhi's own; JSON, form or query) says the page is asking by itself
  because the person turned on quiet auto-translation. It is refused with `403`
  `auto_off` unless the account has `translate_auto` on — checked first, before
  anything about the post is read. An automatic request is also refused
  (`403` `not_translatable`) for a post behind a content warning, counts against
  its own hourly allowance (120), and never takes the server translator's last free
  place, so a person's press always has one. Everything else is as for a press.
- Refusals: `422` `unsupported_language`, `too_long` (over 3,000 characters),
  `no_key`, `key_rejected`, `quota`; `503` `translation_disabled` (no server
  translator) or `engine_unavailable`; `429` `busy` with `retry-after` — wait
  that long and do not retry on your own.
- `PATCH update_credentials` takes `translate_reads` and `translate_learns`
  (comma lists of language codes, at most eight), `translate_engine`
  (`libre` or `deepl`; blank = `libre`), `translate_auto` (boolean, default
  `false`: turns quiet auto-translation on), `translate_deepl_key` (write-only; a
  string that is not a DeepL key is a `422`) and `translate_deepl_key_clear`
  (`true` removes the key and returns the engine to `libre`).
  `verify_credentials` returns `translate_reads`, `translate_learns`,
  `translate_engine` and `translate_auto` under `source`, plus `translate_deepl_key_hint` — the last
  four characters of the key, the only part that ever comes back. Changing only
  these sends no actor `Update` to peers.

### Timeline look (sukhi's own)

Two more private preferences ride `update_credentials` and come back under
`source` in `verify_credentials`. Neither is sent to peers (no actor `Update`).

- `home_filter` — the filter the home timeline starts with: a comma list of
  `hide_boosts`, `hide_sensitive`, `only_media`. Unknown tokens are dropped,
  the rest sorted; empty clears it. Returned as `""` when none. The gateway
  does not apply it: a client reads it and sends the matching query flags to
  `/api/v1/timelines/home` itself.
- `boost_hide_name` — boolean. A boost row leaves out the booster's name.
  Display only; clients honour it.

## Lists

| Method | Path | Scope |
| ------ | ---- | ----- |
| GET    | `/api/v1/lists` | read:lists |
| POST   | `/api/v1/lists` | write:lists |
| GET    | `/api/v1/lists/:id` | read:lists |
| PUT    | `/api/v1/lists/:id` | write:lists |
| DELETE | `/api/v1/lists/:id` | write:lists |
| GET    | `/api/v1/lists/:id/accounts` | read:lists |
| POST   | `/api/v1/lists/:id/accounts` | write:lists |
| DELETE | `/api/v1/lists/:id/accounts` | write:lists |
| GET    | `/api/v1/timelines/list/:list_id` | read:lists |

Members must be accounts the owner already follows in `accepted`
state. `account_ids[]` not satisfying that constraint are silently
skipped on POST (Mastodon clients re-list immediately afterwards).

## Polls

| Method | Path | Scope |
| ------ | ---- | ----- |
| GET    | `/api/v1/polls/:id` | read:statuses |
| POST   | `/api/v1/polls/:id/votes` | write:statuses |

`choices[]` accepts 0-based option indices (Mastodon's wire form)
or absolute `PollOption` PKs. The response is the same poll object
re-rendered with updated tallies + `voted: true`.

## Media

| Method | Path | Scope |
| ------ | ---- | ----- |
| POST   | `/api/v2/media` | write:media |
| GET    | `/api/v1/media/:id` | write:media |
| PUT    | `/api/v1/media/:id` | write:media |

Inline upload is capped at 8 MiB (distributed Erlang transport
limit). >8 MiB uploads will move to a presigned-PUT flow; design
parked in OPEN_QUESTIONS Q5.

## Instance / discovery

| Method | Path | Notes |
| ------ | ---- | ----- |
| GET    | `/api/v1/instance` | Mastodon v1 instance shape. |
| GET    | `/api/v2/instance` | v2 (subset). |
| GET    | `/.well-known/webfinger` | `acct:` and `?resource=` URI form both accepted. |
| GET    | `/.well-known/nodeinfo` + `/nodeinfo/2.1` | Mastodon-flavoured. |

Who runs the server is visible the Mastodon way. `contact_account` (v1) and
`contact.account` (v2) hold the contact person (`INSTANCE_CONTACT`, else the
oldest local admin), rendered as an ordinary Account. Every local admin's
Account carries `roles: [{"id": "admin", "name": "Admin", "color": ""}, …]`
in front of any badges an admin handed out; it is derived from the admin flag,
never stored, and a remote account never wears it. Like Mastodon, nothing about
roles is put in the ActivityPub actor.

## Gaps

Tracked in [`TODO.md`](../TODO.md) and [`OPEN_QUESTIONS.md`](../OPEN_QUESTIONS.md):

- **Streaming WebSocket** — `/api/v1/streaming/*` (Q2).
- **Search** — `/api/v2/search` (Q1).
- **Web Push** — `/api/v1/push/subscription`.
- **Moderation** (`/api/v1/{blocks,mutes,reports,domain_blocks}`, `/api/admin/*`) — capability layer present, REST surface missing (Q9).
- **Scheduled statuses, Conversations, Trends, Suggestions, Directory** — design pending.
- **Misskey native API** — a separate surface (Q3); shares the underlying contexts but ships behind `addon: :misskey_api`.

## Curl walkthrough

`scripts/smoke.sh` runs OAuth → verify_credentials → status → home
TL → media upload → status with media, against a running instance.
Set `BASE_URL` to point it elsewhere than the default
`http://localhost:4000`.
