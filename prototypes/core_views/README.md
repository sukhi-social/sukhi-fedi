# Core views prototype

sukhi's records (name records and profiles, notes and their parts, what people do and mark, what
it keeps about other servers) and home / public / tag timelines, written as **views of facts** on
`ecto_hosi` 0.3 (hosigraph `f15cf25`, 0.3.0-rc.3), to grow into sukhi's vocabulary
before porting every schema. Nothing in `elixir/` uses it, and `elixir/` stays on `ecto_hosi` 0.2.1.

```sh
mix deps.get
HOSI_BUILD=none mix test                      # in-memory stand-in
HOSI_BUILD=source HOSI_REAL=1 HOSI_JAR=/path/datalevin-standalone.jar mix test
HOSI_BUILD=source HOSI_REAL=1 HOSI_DTLV=/path/dtlv mix test   # the native Datalevin
HOSI_REAL=1 PROBE_SIZE=20000 MIX_ENV=test mix run script/probe.exs
```

The real-engine runs need libhosi (and `HOSI_JAVA` if `java` is older than 21). `ECTO_HOSI_PATH`
and `HOSI_PATH` use a local hosigraph checkout. After changing `HOSI_BUILD`, run
`mix deps.compile hosi --force`. All 66 tests passed on the native `dtlv` (Datalevin 1.2.10, Linux
aarch64, libhosi of `f15cf25`); not run on the JVM.

## Mapping

| sukhi today | Here |
|---|---|
| table | `ap/type`: `actor`, `note`, `announce`, `like`, `follow`, `server`, `nodeinfo`, `relay`, `emoji`, `media`, `poll`, `poll-option`, `preview-card`, `profile`, `bookmark`, `pin`, `block`, `mute`, `account-note`, `list`, `list-member`, `draft`, `scheduled`, `marker`, `notification`, `push-subscription`, `poll-vote`, `follow-request`, `follow-invite`, `group-membership`, `conversation-participant`, `announcement-dismissal`, `quote-authorization`, `cleanup-entry`, `pull-entry`, `pull-head`, `deco`, `deco-note`, `deco-follower`, `deco-pref`, `report`, `feedback`, `inbound-event`, `outbound-event`, `tombstone` |
| `accounts` `username`, `domain`, `ap_id`, `actor_type` | the name record (`CoreViews.Actor`): `ap/preferred-username`, `actor/domain`, `ap/uri`, `actor/kind`; owned by `:nobody`; a tombstone when closed |
| `accounts` display name, bio, emojis, fields, pictures, public keys, inboxes, aliases, move, group rules | the profile record (`CoreViews.Profile`, `profile/*`), one per actor by `profile/actor`, owned by the actor: erased when the account is closed. Secrets, settings and running state stay in PostgreSQL; `is_bot` is the name record's `kind` |
| `bookmarks`, `pinned_notes`, `blocks`, `mutes`, `account_notes` | `bookmark`, `pin`, `block`, `mute`, `account-note`, each with its own `<type>/by` and `<type>/note` or `<type>/target`; the marker's; marks on a note go with it |
| `lists`, `list_accounts` | `list`, and `list-member` made by `for_list/2` (the list's maker owns it; it goes with the list) |
| `notes_drafts`, `scheduled_statuses`, `markers` | `draft` (one per person), `scheduled`, `marker` (one per timeline); `marker/last-read` stays text: a client may send an old number |
| `notifications` | `notification`, the receiver's; one per (to, from, kind, note), and a second rule for those without a note (a nil never conflicts); goes with its note and when its sender's account is closed |
| `poll_votes`, `push_subscriptions`, `follow_invites` | `poll-vote` (goes with the poll or choice), `push-subscription` (one per endpoint), `follow-invite` (one per code) |
| `follow_requests` `followee_id`, `follower_uri`, `follower_inbox` | `follow-request/to`, `/from` (a name record, not a URI; the follower's); the inbox is on the follower's profile |
| `group_memberships` `member_uri`, `group_id` | `group-membership/member`, `/group`: name records; the member's; goes when the group is wiped |
| `conversation_participants`, `announcement_dismissals` | `conversation-participant`, `announcement-dismissal`; the announcement is a PostgreSQL row, so its id is a value, not a reference (deleting it leaves dismissals that match nothing) |
| `quote_authorizations` `requester_actor_uri` | `quote-authorization`, made by `for_note/2` (the quoted note's maker's); the requester is a name record, the quoting object stays a URI |
| `note_cleanup_ledger` | `cleanup-entry`; `note_id` is a value (the note is gone); erased with the account |
| `pull_log`, `pull_heads` | `pull-entry` (one per actor and `seq`), `pull-head` (one per actor; `seq` counts with `inc`) |
| `decos` | a board found from outside is a Group actor of this server, held like a person (as Bonfire holds a group): a PostgreSQL `accounts` row for its keys, a name record (`kind: Group`, `{slug}-deco`) and a profile. What only a board has is `deco` (nobody's; `deco/actor`, `deco/slug` unique); who made it and who set the topic are forgotten when they leave |
| `deco_notes`, `deco_followers`, `deco_prefs` | `deco-note` made by `for_note/3` (the note's maker's), `deco-follower` (a name record, not a URI; the follower's), `deco-pref`; all go with the board. The i18n maps are kept as given: cleaning them stays in the app |
| `reports`, `feedback_items` | `report`, `feedback`: nobody's, kept; the people in them are forgotten (nilify) when their accounts are closed |
| `inbound_events`, `outbound_events` `actor_uri` | `inbound-event`, `outbound-event`: their actor's (a name record made before the event is recorded), so an erase reaches them |
| `notes.ap_id` | `ap/uri` (unique, set once) |
| `notes.account_id` | `ap/attributed-to`, and `hosi/owner` |
| boost / reaction `account_id`, `note_id` | `ap/actor`, `ap/object` |
| reaction `emoji` | `ap/content` |
| `follows.followee_id` | `ap/object` |
| `follows.follower_uri`, `state` | `follow/actor-uri`, `follow/state` |
| (none) | follow `follower_id` = `ap/actor`, and `hosi/owner` |
| `note_media`, `note_tags`, `tags` | `ap/attachment`, `ap/tag`: many values on the note |
| `media` | `media` (`CoreViews.Media`); `media/url` is a file (`hosi_file`), handed to `delete_files:` on erase |
| `polls`, `poll_options` | `poll` and `poll-option` records; made only by `for_note/2`, `for_poll/2`, so their `hosi/owner` is the note's; they go with the note |
| `preview_cards` | `preview-card`, one per note; made by `for_note/2`; goes with the note |
| `created_at` | `ap/registered-at` (stored here; boosts: `announce/at`) and `ap/published` |
| note delete | tombstone; boosts and reactions of the note go in the same write |
| `instance_blocks`, `bubble_instances`, `map_peers`, `monitored_instances` | one `server` record by `server/domain` (`CoreViews.Server`) |
| `nodeinfo_snapshots` | `nodeinfo` records pointing at the server (they go with it) |
| `relays` | `relay` (`relay/actor-uri` unique) |
| `custom_emojis` | `emoji` (a shortcode is one per server, this one included) |
| `tags` | none: a note's `ap/tag` |
| `delivery_receipts` and the tables already in PostgreSQL (`pull_*`, `metric_samples`, ...) | stay out of hosigraph |
| `created_by` of the above | `server/decided-by`, `relay/decided-by`: a name record, forgotten when the account is closed |

`ap/actor`, `ap/object` and `ap/content` are not in the hosigraph plan's attribute table yet.

## IDs

A record's id is a UUIDv7 (the Repo has `ids: :uuidv7`), made in the changeset when it is stored
here, local or remote. The API gives it as it is. Code: `ids.ex`, `records.ex`.

| Field | Attribute | What it is |
|---|---|---|
| `id` | (the record's own) | UUIDv7, made here, set once. A deleted note keeps it on its tombstone. |
| `registered_at` | `ap/registered-at`; boosts: `announce/at` | the time in the id, to the second |
| `published_at` | `ap/published` | when its server says it was published; local: `registered_at` |
| `backfilled` | `sukhi/backfilled` | note and boost: came in by backfill, not as it happened |

* An id's time is the system clock's, never earlier than the last id made in this BEAM
  (`precision: :monotonic`). If the clock steps back, ids stay in order while the BEAM runs, but
  ids made after a restart can sort before ones made just before it. Once on the real engine a
  test saw the clock step back 101 s (the VM had just woken from the Mac's sleep).
* Timelines sort and page by the id alone. `highest_in` walks (time, id), and the time is the
  id's, so the walk is in id order. What a server says (`published_at`) is shown, never sorted by.
* A backfilled post is placed when it came, at the top: `backfilled` lets a client say so.
* `s1k..` is the same UUID in a form for URLs (35 characters, reversible). `Records.resolve/1`
  takes the UUID or that form (also grouped or in upper case).
* Timelines take `max_id`, `since_id` and `min_id` as either form. An undone boost's id still
  names its place.
* An account's name record has the id of its row in PostgreSQL (a UUIDv7 too), so a reference to
  an account points at a record, and that record owns what the account made.

Open:

1. **`insert_all` and direct writes make no stored time,** and `insert_all` cannot be given an
   id. Only the changesets do it: a row without `registered_at` has no place in the (account,
   time) index. Many records go through `Repo.write_batch/2` with their changesets.
2. **The changesets accept `id` from their attributes** (an import, a test), so the app must not
   pass a client's parameters through for it.
3. Not built: `ap/compat-id`, `ap/alt-id`, the `s0kin` / `s0kex` aliases, remote fetch, and
   stamping `ap/uri` on local records. How the API shows `backfilled` is not decided.

## What fits

* Secrets and settings stay in PostgreSQL; the name record is all hosigraph needs of an account.
  Its local name and its (name, domain) are unique, and stay taken on the tombstone.
* `EXISTS (SELECT 1 FROM note_media ..)` becomes `not is_nil(n.media_ids)`; the `note_tags` join
  becomes `^tag in n.tags`.
* The timeline code keeps its shape: `highest_in` for candidates, Ecto queries for the gates.

## What does not fit as it is

1. **Unique rules cross types.** Boosts, reactions and follows share `ap/actor` and `ap/object`.
   The boost rule as a hosigraph tuple refused a second emoji reaction. Here each rule has
   `where: [eq: [type: ..]]`, which the adapter keeps: a direct hosigraph write passes it by.
2. **Indexes cross types.** With boosts and reactions on one (actor, time) index, reading 5 boosts
   behind 10,000 newer reactions took 12.7 s (1.2 ms without them). With `announce/at`: 1.4 ms.
   Every shared pair used in a `hosi_tuple` needs this check.
3. **A follow needs the follower's name record** to have an owner; a write without it is refused.
   `SukhiFedi.Schema.Follow` has only the URI, and the inbound `Follow` path writes it before the
   actor is resolved: it would have to make or find the name record first (not built). The same
   for a remote actor's boosts and reactions.
4. **`erase_account` takes the name record** and leaves it as a tombstone. What it owned goes, and
   others' boosts of its notes go with the notes (`ap/object` cascades). Others' follows of it:
   not checked.
5. **Long id lists fail.** `id in ^ids` plus another condition did not compile in Datalevin at
   10,240 ids (5,120 worked). sukhi's "ask again for twice as many" reaches that for a gate that
   matches almost nothing. Here the walk goes on from the last place in steps of at most 2,000.
   From reading the code, 0.2.0 writes the same clause; not run on 0.2.0.
6. **Attachments lose their order**: many values are a set.
7. **A reference must name a record that is there**, on the real engine. The stand-in does not
   check it. The engine's refusal says the id "is taken by another record", which misleads.
8. **Equal times slow the walk.** With 11,000 notes of one second, each further 2,000-place step
   of `highest_in` took longer, up to 5.06 s against a 5 s timeout (the same without the IDs). The
   test now spaces them a second apart.
9. **`Repo.facts/1` and `Repo.erase_account/1` do not take UUID text** with `ids: :uuidv7`: they
   take a struct or the id as kept (a 128-bit integer), and `facts` answers ids in that form. The
   tests turn ids into it with `kept/1`. Yet `erase_account`'s `erased:` answers UUID text.

## Timings

20,000 public notes by 100 authors, a viewer who follows 50; Datalevin 1.2.10 on a JVM, Linux
aarch64, median of 5. One machine, one run.

| Read | Time |
|---|---|
| home | 18 ms |
| home with a keyword gate | 16 ms |
| home with `only_media`, nothing matches (walks everything) | 1.4 s |
| public, as sukhi queries it (`order_by` + `limit`) | 1.1 s |
| newest 100 by `Repo.highest(:"ap/registered-at", ..)` | 6 ms |

`public` here is still the query. Moving it to `Repo.highest` is the likely fix; that index also
holds follows and reactions, so it needs the same check as item 2. 0.2.0 was not timed.

## Left out

Lists, blocks and mutes (their id lists come in as options), the bubble timeline, preloads, boost
wrappers' accounts, caching, `with_refs`, HTML sanitizing, and the other note fields. Nothing
converts existing data. The timings above were taken before the IDs were added.

## One difference from `SukhiFedi.Timelines`

`boost_account_ids` there is `following -- (excluded -- (hide_boosts -- hidden))`. `--` is
right-associative, so a list's "hide boosts" does nothing, and boosts by blocked or muted accounts
are not dropped. This prototype drops them. `elixir/` is not changed.
