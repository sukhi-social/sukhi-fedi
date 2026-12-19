# sukhi-fedi Architecture

> **This document is the canonical architecture reference.** A fresh
> contributor can rebuild the system from scratch using only this file
> plus the code. The companion docs are
> [`ADDONS.md`](ADDONS.md), which specifies the addon ABI, and
> [`CODE_STYLE.md`](CODE_STYLE.md), which fixes where concerns live
> inside the code.

## 1. Product intent

`sukhi-fedi` is a **federated (ActivityPub) SNS server** with Mastodon-
and Misskey-compatible APIs. Users sign in locally, publish Notes,
follow remote actors, and receive posts from any compatible fediverse
server.

Design north star: **one Elixir gateway + one Elixir delivery node +
one distributed-Erlang plugin node**, coordinated by **PostgreSQL
(system of record) + NATS (event plane)**. Nothing else is a hard
dependency. ActivityPub JSON-LD + HTTP-Signature work is served
in-process by `SukhiFedi.Fedi` over NATS Micro (the `fedify.*.v1`
subjects); the Bun worker that used to own that slice is retired
(v0.3.0), kept only for rollback and golden fixtures.

## 2. Boundary lines

```
 users (HTTPS)                                    remote servers (HTTPS)
      │                                                   ▲
      ▼                                                   │
 ╔══════════════════════════════════╗     ╔══════════════════════════════════╗
 ║      elixir — 案内人 (gateway)    ║     ║      delivery — 配達員            ║
 ║  Bandit/Plug  / WS streaming     ║     ║  Outbox.Relay                     ║
 ║  OAuth / WebAuthn / session      ║     ║  (polls every 2 s → Oban)         ║
 ║  inbox POST receive + dispatch   ║     ║  Oban :delivery / :federation     ║
 ║  Outbox *write side* (Ecto.Multi)║     ║  HTTP POST + retries              ║
 ║  WebFinger / NodeInfo            ║     ║  Collection-Synchronization       ║
 ║  Routes /api/v1 + /api/admin →api║     ║  signs in process (SukhiShared)   ║
 ╚═════════════════════════════╤════╝     ╚═════════════════════════════╤════╝
                               │                                        │
                               ▼                                        │
                PostgreSQL (system of record, Ecto) ◄───reads outbox────┘
                + outbox (gateway writes, delivery reads)
                + delivery_receipts (delivery writes, idempotency)
                + oban_jobs (shared table, disjoint queues; `discarded` = dead letters)
                               │
                               ▼
                NATS (plain core — no JetStream, nothing durable)
                ├─ fedify.*.v1  request/reply — translate / verify
                └─ stream.*     pub/sub       — streaming fan-out
                               │
                ┌──────────────┼────────────────┐
                ▼                               ▼
 ╔══════════════════════════════════╗  ╔═════════════════════════════╗
 ║  SukhiFedi.Fedi 翻訳家+印鑑職人  ║  ║  api — REST plugin node     ║
 ║  NATS Micro service "fedify"     ║  ║  (:sukhi_api, BEAM node)    ║
 ║    fedify.translate.v1           ║  ║  :rpc-invoked from gateway  ║
 ║                                  ║  ║  Mastodon / Misskey APIs    ║
 ║    fedify.verify.v1              ║  ║  capabilities auto-register ║
 ║    fedify.inbox.v1               ║  ║                             ║
 ║    fedify.ping.v1                ║  ║                             ║
 ║  queue group "fedify-workers"    ║  ║                             ║
 ║  NO HTTP server — NATS-only      ║  ║                             ║
 ╚══════════════════════════════════╝  ╚═════════════════════════════╝
```

Since **v0.3.0** the left-bottom box (「翻訳家 + 印鑑職人」) runs **natively in
Elixir as `SukhiFedi.Fedi`**, in-process on the gateway (and delivery). It
answers the same `fedify.*.v1` NATS Micro subjects on the same `fedify-workers`
queue group, so the topology above is unchanged — only the responder moved from
a sidecar into the BEAM. The worker under `bun/` is retired — and it never
ran on Bun: it is Node.js 24+ under the old directory name. It is kept as a
rollback path and as the build-time oracle that mints the golden fixtures the
native port is checked against (the code was removed; see git tag `bun-last`). Read "Bun" below as "the `fedify` service", now native.

Rules enforced by this split:

1. **Only the gateway speaks HTTP to users.** The `fedify` service has no HTTP
   server; the delivery node speaks HTTP only outbound to remote inboxes.
2. **Only the gateway writes to the core schema** (notes, follows,
   outbox row inserts, …). The delivery node reads `outbox`, `accounts`,
   `follows`, `relays` and writes `delivery_receipts` — a narrow,
   stable projection.
3. **All outbound ActivityPub deliveries live on the delivery node**,
   never Bun and never the gateway. Gateway inserts Oban jobs by
   fully-qualified worker string (`SukhiDelivery.Delivery.Worker`) into
   the shared `oban_jobs` table; only delivery polls the `:delivery`
   queue, so only delivery executes them.

   Web Push rides the same arrangement on the `:push` queue
   (`SukhiDelivery.Push.Worker`) — a push POST is outbound HTTP, so it
   belongs here for the same reason. The gateway decides *whether* to
   knock (`WebPush.deliverable?/3`); delivery only carries it.

   > A queue named only in `config.exs` will not run in production:
   > `runtime.exs` replaces `:queues` wholesale, so every queue has to
   > appear in both. A missing one drains nowhere, silently.
4. **Gateway ↔ Delivery is Postgres + NATS.** No distributed Erlang on
   that edge. Distributed Erlang is reserved for the `api/` plugin node,
   which needs synchronous request/reply for Mastodon REST.
5. **The `fedify` service owns JSON-LD + HTTP Signature only.** That narrow
   slice is now served natively by `SukhiFedi.Fedi`; the retired Bun port
   (built on Fedify) is byte-checked against it via golden fixtures.
6. **Mastodon/Misskey REST runs on the api plugin node**, reached via
   distributed Erlang `:rpc` — no HTTP hop, no JSON-over-NATS envelope.

These boundaries are *module-level* (OTP app namespaces, schema
ownership, no shared registered names), so the gateway/delivery split
is a deployment choice, not a code one: `combined/` assembles both
apps into a single-BEAM release for small single-box deployments
(`docker-compose.combined.yml`). Rules 1–6 hold unchanged in either
topology; only the process count differs.

**Web fronts.** The pages people read (web-next, web-board, web-room…) are
separate processes. The gateway has no UI of its own beyond the legal pages,
the public preview a crawler gets for a profile or a note, `/map`, the setup
page, `/admin` (closing: the admin screens are now web-gov, a separate
front at `gov.<domain>` that reads and writes through `/api/admin/*`) and
the nodeinfo monitor: sign-in, the OAuth account picker and
consent page (`/oauth/authorize`, which asks `GET /api/v1/sukhi/oauth/authorize`
what to show) are the front's. Either the front sits in front of the gateway
(production), or the gateway sits in front and forwards GETs to the fronts
behind it on a private network; in the second shape the consent page, which
needs the front to see the browser's own cookies, cannot work. The browser
reaches only the outermost one, so rule 1 holds.
Each front serves a static `/.sukhi/web.json` listing the paths it can
answer; the operator lists the fronts' URLs and, where two could answer,
who wins in the required `/etc/sukhi/instance.json` (`routes`, first match
wins). Each route must explicitly select `relay`, `web-next`, `web-simple`,
`web-board`, or `web-room`. `web-room` is a reserved name for the day the room (`/room`) is
split out; until then the room is built inside `web-next` (`web-next/server/room/`). Paths with a
dot-led segment (`/.well-known/…`, `/.sukhi/…`) are the gateway's alone and
are never forwarded. Everything the gateway itself routes (`/api`,
`/oauth`, federation, media) is matched first and is not claimable. The one
place this is decided is `SukhiFedi.Web.Upstreams`; the one place a request
crosses is `SukhiFedi.Web.Proxy`. Each front is its own image: `sukhi-fedi-web-next` (`web-next/`) and
`sukhi-fedi-web-board` (`web-natadeco/`, the natadeco SvelteKit server; also
still pushed as `sukhi-fedi-natadeco-ssr`). The old `web/` SPA is gone and no
image is built for it (`web-simple` stays an accepted front name so an
existing config still loads). Each answers `/.sukhi/web.json` itself, generated
from its own route table. Design notes and the migration order:
`gateway-web-split/DESIGN.md` (project files).

### 2.1 Where the data lives

Accounts and how they sign in, the audit trail and the outbox are in
PostgreSQL (`SukhiFedi.AccountRepo`), with the job queues and the raw bodies.
The rest of the business data (notes, follows, …) is in hosigraph, which the
application code reaches as if it were Ecto (`docs/STORE.md`).

```
                         SukhiFedi.Repo  (looks like Ecto)
                                │
                  Ecto.Adapters.Hosi (ecto_hosi)
                  Ecto queries compiled to Datalog;
                  hosigraph, its khana (khana-rkt) in this process;
                  one database, one writer.
                  Not crash-atomic. docs/STORE.md

   Accounts, audit, outbox ── PostgreSQL (`DB_*`, `SukhiFedi.AccountRepo`);
        the delivery node reads them through `SukhiDelivery.QueueRepo`, and
        its relay turns an outbox row into a job in one transaction.

   Job queues (Oban) ── PostgreSQL (`DB_*`): one `oban_jobs` table for the
        gateway's and the delivery node's queues. Jobs are not in the same
        store as the business rows, so "enqueue in the same transaction"
        does not hold for them: the row is written first, the job after, and a
        job that runs twice must be harmless (`delivery_receipts`). The outbox
        relay polls the outbox every 2 seconds; there is no LISTEN/NOTIFY.

   Raw bodies ── the `raw_blobs` table of the same PostgreSQL (or S3,
        `SUKHI_RAW_BACKEND=s3`).
```

Delivery and the gateway share the one Datalevin writer, so the delivery node
runs inside the `combined` release.

Sections below that speak of SQL migrations for business tables describe the
earlier PostgreSQL store and are being rewritten. The outbox sections (§4.1,
§5, §6.1, §12) describe it as it is now.

### 4.1 Nothing durable rides on NATS

There is no JetStream. NATS carries request/reply (`fedify.*`) and
best-effort pub/sub (`stream.*`) — both fine to lose, both retried or
simply skipped by the caller.

Durability is Postgres's job from the outbox on: `SukhiFedi.Outbox.enqueue_multi/6`
writes an `outbox` row as the last step of the write it describes,
`SukhiDelivery.Outbox.Relay` turns that row into an Oban job in one
PostgreSQL transaction, and `oban_jobs` carries it from there. A broker in
the middle could only add a dual write — a window where one side has the
event and the other doesn't — which is what an outbox pattern exists to close.

The first hop is not one transaction: the thing the event describes is in
hosigraph, the `outbox` row in PostgreSQL (§5.2).

The `sns.outbox.*` names below survive as the *subject* column of the
`outbox` table: still the routing key `Outbox.Consumer` dispatches on,
just never published to a broker.

### 4.2 Subject taxonomy

```
sns.<context>.<aggregate>.<op>[.<variant>]
```

| Subject                            | Direction | Emitted by                                  | Consumed by                  |
| ---------------------------------- | --------- | ------------------------------------------- | ---------------------------- |
| `sns.outbox.note.created`          | pub       | `Notes.create_note/1`, `create_status/2`    | `Outbox.Consumer` → fan-out  |
| `sns.outbox.note.deleted`          | pub       | `Notes.delete_note/2`                       | `Outbox.Consumer` → fan-out  |
| `sns.outbox.follow.requested`      | pub       | `Social.request_follow/2`                   | `Outbox.Consumer` → fan-out  |
| `sns.outbox.follow.undone`         | pub       | `Social.unfollow/2`                         | `Outbox.Consumer` → fan-out  |
| `sns.outbox.join.requested`        | pub       | `Social.join_group/2`                       | `Outbox.Consumer` → `Join` to the group |
| `sns.outbox.join.undone`           | pub       | `Social.leave_group/2`                      | `Outbox.Consumer` → `Leave` to the group |
| `sns.outbox.actor.updated`         | pub       | `Accounts.update_credentials/2`             | `Outbox.Consumer` → Update(Person) (inline; no Bun) |
| `sns.outbox.like.created`          | pub       | `Notes.favourite/2`                         | `Outbox.Consumer` → fan-out  |
| `sns.outbox.like.undone`           | pub       | `Notes.unfavourite/2`                       | `Outbox.Consumer` → fan-out  |
| `sns.outbox.announce.created`      | pub       | `Notes.reblog/2`                            | `Outbox.Consumer` → fan-out  |
| `sns.outbox.announce.undone`       | pub       | `Notes.unreblog/2`                          | `Outbox.Consumer` → fan-out  |
| `sns.outbox.add.created`           | pub       | `Notes.pin/2`                               | `Outbox.Consumer` → fan-out  |
| `sns.outbox.remove.created`        | pub       | `Notes.unpin/2`                             | `Outbox.Consumer` → fan-out  |
| `sns.outbox.oauth.app_registered`  | pub       | `OAuth.register_app/1`                      | _(local audit only)_         |

### 4.3 NATS Micro service (`fedify`)

Service name: `fedify`, queue group `fedify-workers`. Served natively by
`SukhiFedi.Fedi` in-process on each gateway, so replicas auto-share load; the
retired Bun worker answered these same endpoints and can be brought back on the
same queue group for rollback.

The gateway itself no longer goes over NATS for these: `Federation.FedifyClient`
calls `Fedi.Service.call/2` in-process (same dispatch, same JSON-shaped result).
The wire form is for the delivery node (`translate`) and for rollback. There is
no `sign` endpoint: the delivery worker signs in process with
`SukhiShared.HttpSignature`, so an actor's private key never rides NATS.

| Endpoint              | Request                                                       | Response                                 |
| --------------------- | ------------------------------------------------------------- | ---------------------------------------- |
| `fedify.ping.v1`      | raw bytes                                                     | echoes request (health check)            |
| `fedify.translate.v1` | `{object_type, payload}`                                      | `{ok:true, data:{…}}`                    |
| `fedify.verify.v1`    | `{method, url, headers, body}`                                | `{ok:true, data:{ok:bool, …}}`           |
| `fedify.inbox.v1`     | `{raw}` (incoming AP activity as parsed JSON)                 | `{ok:true, data:{action, …}}` instruction|

Core `object_type` values accepted by translate (in
`bun/services/fedify_service.ts`): `note`, `follow`, `accept`,
`announce`, `actor`, `dm`, `add`, `remove`, `like`, `undo`, `delete`.
Addons contribute additional keys under an `<addon_id>.<type>`
namespace; core keys cannot be overridden (`addons/loader.ts` enforces
this at startup).

Service discovery: NATS Micro auto-publishes `$SRV.{PING,INFO,STATS}.fedify`.

## 5. Transactional Outbox

The foundational correctness pattern. Without it, `DB insert + NATS pub`
is two independent writes and a crash between them loses or duplicates
events.

### 5.1 Schema

Migration `priv/account_repo/migrations/20261120000002_create_outbox_and_audits.exs`
(ids made UUIDv7 by `20261203000001_uuidv7_ids.exs`):

```
outbox(
  id uuid PRIMARY KEY,             -- UUIDv7, made by the application (monotonic)
  aggregate_type text NOT NULL,    -- "note", "follow", …
  aggregate_id   text NOT NULL,
  subject        text NOT NULL,    -- e.g. "sns.outbox.note.created"
  payload        jsonb NOT NULL,
  headers        jsonb NOT NULL DEFAULT '{}',
  status         text NOT NULL DEFAULT 'pending',   -- pending | published | failed
  attempts       integer NOT NULL DEFAULT 0,
  last_error     text,
  inserted_at    timestamptz NOT NULL DEFAULT now(),
  published_at   timestamptz
)
-- partial index — keeps hot set tiny once published rows dominate
create index(:outbox, [:id], where: "status = 'pending'")
create index(:outbox, [:aggregate_type, :aggregate_id])
```

There is no trigger and no `NOTIFY`: the relay polls (§5.3).

Plus `delivery_receipts` (migration `core/20260420000002`):

```
delivery_receipts(
  id bigserial PRIMARY KEY,
  activity_id  text NOT NULL,   -- ActivityPub Activity id
  inbox_url    text NOT NULL,
  status       text NOT NULL,   -- delivered | failed | gone
  delivered_at timestamptz,
  inserted_at  timestamptz NOT NULL
)
unique_index(delivery_receipts, [activity_id, inbox_url])
```

### 5.2 Write path (producer)

All domain writes that need federation use
`SukhiFedi.Outbox.enqueue_multi/6` as the last step of the `Ecto.Multi`
that makes the domain write:

```elixir
Ecto.Multi.new()
|> Ecto.Multi.insert(:note, Note.changeset(%Note{}, attrs))
|> Outbox.enqueue_multi(:outbox_event,
     "sns.outbox.note.created", "note",
     & &1.note.id,
     fn %{note: note} -> %{note_id: note.id, …} end)
|> Repo.transaction()
```

The domain rows are in hosigraph and the `outbox` in PostgreSQL, so this
is not one transaction. A Multi with a `Multi.run` step (which
`enqueue_multi` is) runs step by step: each store write is made, and seen,
at once, and a step that fails has the earlier ones undone (`Ecto.Hosi.Tx`).
What that means here:

- The store is written first and the outbox last, so when the relay picks
  up an event, the thing it describes is already there.
- A rollback does not take back an `outbox` row already written. Keep the
  outbox step last, so nothing after it can fail.
- A node that stops between the store write and the outbox row leaves the
  row with no event: the note is there and never federated. For a local
  post's `note.created`, `SukhiFedi.Outbox.CatchUp` looks every ten minutes
  at the posts of the last day (not the newest five minutes) and queues the
  event again from what the post kept (`note/federation`). Other events
  (Update, Delete, follows, reactions, DMs) are not picked up yet
  (CODE_STYLE §9).

Implemented call sites (all reachable from the api plugin node via
`SukhiApi.GatewayRpc` — no NATS RPC on this edge):

- `SukhiFedi.Notes.create_note/1`, `create_status/2`  → `sns.outbox.note.created`
- `SukhiFedi.Notes.delete_note/2`                     → `sns.outbox.note.deleted`
- `SukhiFedi.Notes.favourite/2`, `unfavourite/2`      → `sns.outbox.like.{created,undone}`
- `SukhiFedi.Notes.reblog/2`, `unreblog/2`            → `sns.outbox.announce.{created,undone}`
- `SukhiFedi.Notes.pin/2`, `unpin/2`                  → `sns.outbox.{add,remove}.created`
- `SukhiFedi.Social.request_follow/2`, `unfollow/2`   → `sns.outbox.follow.{requested,undone}`
- `SukhiFedi.Social.join_group/2`, `leave_group/2`    → `sns.outbox.join.{requested,undone}`
- `SukhiFedi.Accounts.update_credentials/2`           → `sns.outbox.actor.updated`
- `SukhiFedi.OAuth.register_app/1`                    → `sns.outbox.oauth.app_registered`

Local-only writes (no outbox event because they don't federate):
`Notes.bookmark/2`, `Notes.unbookmark/2`, OAuth token mint / revoke /
refresh, session lookups.

### 5.3 Relay path (consumer of outbox, producer to NATS)

`SukhiDelivery.Outbox.Relay` is a singleton GenServer in the supervision tree:

1. On boot: an immediate tick, to catch rows left from a prior run.
2. Then a tick every 2 seconds. There is no `LISTEN/NOTIFY`.
3. Each tick, in one transaction:
   ```
   SELECT FROM outbox WHERE status='pending'
   ORDER BY id LIMIT 100
   ```
   No row lock is taken: there is one relay (§12).
4. For each row: one `SukhiDelivery.Outbox.DispatchWorker` job,
   via `Oban.insert_all/2`.
5. One `update_all` flips those ids to `status='published',
   published_at=now()`.

Steps 4 and 5 share the transaction the rows were read in, so a row
is never published without its job, nor a job left without its row. If
anything raises, the whole batch rolls back and stays `pending` for the
next tick — the retry budget lives on the Oban job, not on the row.

## 6. End-to-end flows

### 6.1 Local user posts a Note

End-to-end flow live as of PR3 + PR5:

```
POST /api/v1/statuses (Bearer token)
   │  matched by /api/v1/*_ in router.ex → PluginPlug → :rpc api node
   │  SukhiApi.Capabilities.MastodonStatuses.create/1
   │  → after auth plug stamps req.assigns.current_account
   │  → GatewayRpc.call(SukhiFedi.Notes, :create_status, [account, attrs])
   ▼
SukhiFedi.Notes.create_status/2
   Ecto.Multi:
     insert notes
     attach media (note_media join + stamp media.attached_at)
     insert outbox(sns.outbox.note.created)   (last; PostgreSQL)
                         │
                         ▼
              SukhiDelivery.Outbox.Relay (next tick, within 2 s)
                         │  one Oban job per row + mark published,
                         │  in one transaction
                         ▼
         SukhiDelivery.Outbox.DispatchWorker (queue :outbox_dispatch)
                         │  → SukhiDelivery.Outbox.Consumer
                         │  resolves actor + recipient inboxes
                         │  (followers + relays + recipient-specific extras)
                         │  FedifyClient.translate("note", payload)
                         │  → Bun handleBuildNote signs + serializes
                         ▼
         enqueue_jobs(body, actor_uri, activity_id, inboxes)
           Oban.insert_all — one INSERT per fan-out, not one per inbox
                         │
                         ▼ (one Oban job per follower inbox)
         SukhiDelivery.Delivery.Worker (Oban queue :delivery, max_attempts 10)
          1. check delivery_receipts(activity_id, inbox_url) — skip if delivered
          2. resolve body from args["raw_json"] (no DB round-trip)
          3. attach Collection-Synchronization header
          4. sign in process: read the actor's private JWK from the DB,
             SukhiShared.JWK.private_key/1 → SukhiShared.HttpSignature.sign_post/5
             (cavage or RFC 9421, per host via SigSpec); no NATS hop, and the
             private key never leaves the node
          5. Req.post inbox_url  via named Finch pool (size 50 × 4)
          6. on 2xx → insert delivery_receipt
          7. on non-2xx / error → Oban exp backoff, max 10 attempts
```

All the work that is invariant across a fan-out (body encode, follower
digest) happens exactly once per activity rather than once per recipient.
See `SukhiDelivery.Delivery.FanOut` (legacy helper, kept for richer fan-out
scenarios). The signature itself is per recipient (it covers the inbox's
host and a fresh date); the private JWK is turned into a key record each
time, which is integer decoding, not a key import.

The same `Outbox.Consumer` path covers note delete, follow / unfollow,
favourite / unfavourite, reblog / unreblog, and pin / unpin — each
maps to a different translator key but the Relay → Consumer →
Worker shape is identical. `sns.outbox.actor.updated` is the one that does
not go through the translator: the handler builds the `Update(Person)` itself
(`SukhiDelivery.Outbox.Handlers.Social.actor_updated/1` →
`AP.ActorJson.build_update/1`) and enqueues it to followers and relays.

A transient failure in the dispatch job — the translator restarting, so
nothing can be signed for a few seconds — comes back as `{:error, _}`
and Oban retries it on `DispatchWorker.backoff/1`: 11 spaced attempts
over ~27 minutes, then the job rests in `discarded`, which is the
dead-letter shelf. The Worker's `delivery_receipts` covers idempotency
if a later attempt gets further than the one before it.

### 6.2 Remote server delivers to our inbox

```
POST /users/alice/inbox  (external Mastodon)
   │
   ▼
Elixir InboxController (captures raw body + headers)
   │
   ▼
FedifyClient.verify(%{raw: body})
   │   in-process → Fedi.Service.call("fedify.verify.v1", …) → Verifier
   │   (was NATS Micro → Bun handleVerify before v0.3.0)
   │   {ok: true} or {ok: false}
   ▼
FedifyClient.inbox(%{raw: body})
   │   in-process → Fedi.Service.call("fedify.inbox.v1", …) → Inbox
   │   returns an Instructions map
   ▼
Instructions.execute(instruction)
   │   Follow / Accept / Create(Note) / Announce / Like / Delete / Undo
   │   + FEP-8fcf: if request carried a Collection-Synchronization
   │     header, enqueue FollowerSyncWorker to reconcile local follows
   ▼
DB writes + (sometimes) an Oban job (e.g. an Accept back)
   │
   ▼
202 Accepted
```

`Instructions.execute/1` also catches incoming `Delete` to scrub local
object mirrors and `Undo(Follow)` to remove follow rows. DMs are
materialised into local notes with `visibility = "direct"` and
conversation participants are recorded.

**The signer, not the actor, is what we know.** `execute/3` takes the
HTTP-signature key owner's host and compares it with the activity's
`actor`. Same host ⇒ the inline body is the actor's own word and every
handler runs. Different host ⇒ the activity was forwarded, and only the
handlers that re-resolve and re-fetch on their own run.

One thing does survive forwarding: a **FEP-8b32 Object Integrity
Proof**. `Fedi.Oip.verify_inbound/1` runs on every inbox POST (after
the suspension gate, so a suspended peer can never make us fetch their
key) and binds the proof key's `controller` to the activity's own
`actor`. A broken proof is a 401 — never a silent downgrade to
HTTP-signature-only handling. A *good* one is passed down as
`author_signed?`, the single fact about a forwarded body we can hold:
the author signed these exact bytes, whoever carried them.

**Relays.** A relay subscription is an outbound `Follow` of `as:Public`
(`SukhiFedi.Relays`, managed in gov under つながる → relays, signed by the admin
who joined — this server has no instance actor). Once the relay answers
`Accept`, its inbox joins the outbound fan-out
(`Relays.get_active_inbox_urls/0`, read by the delivery node) and its
host is admitted as an inbound *source* (`Relays.accepted_host?/1`).
Everything a relay forwards arrives on the forwarded branch above, so
`AP.Instructions.Relayed` decides how to believe it:

* `author_signed?` ⇒ the body *is* the author's word, so a public
  `Create` goes straight to `Instructions.Mirror` — no round trip.
  Only fedify-family peers attach a proof today, so this is the fast
  path, not yet the common one.
* otherwise ⇒ fetch the object from its own origin before mirroring —
  one signed GET per relayed activity, the price of the relay carrying
  the notice and never the authority.

A proof on an `Announce` vouches for the Announce, not for the note it
points at, so that path always fetches. Relayed `Update`/`Delete` are
dropped either way: a deletion cannot be verified by fetching (a 404 is
also what a briefly broken origin returns), and a signed document can
be replayed by anyone — neither is a button a relay should hold.
Mirrored notes land on the federated public timeline, never a home
feed, and never raise a mention notification: a mention meant for a
local user is delivered to their inbox by the author's own server, and
that copy takes the trusted path.

### 6.3 WebFinger (local actor lookup)

```
GET /.well-known/webfinger?resource=acct:alice@example.tld
   ▼
WebfingerController (Elixir, no Bun call)
   1. parse acct → username, domain
   2. if domain == our domain:
        Accounts.get_account_by_username/1
        build JRD (subject, links: self → actor URL)
        cache in ETS :webfinger table (10 min TTL)
   3. else: 404 (we don't proxy foreign webfingers)
```

### 6.4 NodeInfo

```
GET /.well-known/nodeinfo            → discovery JSON (links to /nodeinfo/2.1)
GET /nodeinfo/2.1                    → static info (version, software, usage)
   ▼
NodeinfoController (Elixir, pure)
```

### 6.5 Followers / following collections

`GET /users/:name/followers` and `GET /users/:name/following` are
served by `SukhiFedi.Web.CollectionController` with a single JOIN query
(`Social.list_followers/2` / `Social.list_following/2`) — no per-item
round-trip to hydrate account data.

### 6.6 Remote-actor model and the local↔remote follow flow

The `accounts` table is a unified directory of **local users** and
**remote shadow actors**. A row is local iff `domain IS NULL`; remote
rows carry `actor_uri` + `inbox_url` + (optionally) `shared_inbox_url`
upserted from a fetched Actor JSON by
`SukhiFedi.Federation.RemoteAccounts.upsert_from_actor_json/1`.

```
Local user follows alice@misskey.example
   │
   ▼
GET /api/v1/accounts/lookup?acct=alice@misskey.example&resolve=true
   │  SukhiFedi.Accounts.lookup_by_acct(acct, resolve: true)
   │  → WebFinger.resolve_self → ActorFetcher.fetch
   │  → RemoteAccounts.upsert_from_actor_json → shadow Account
   ▼
POST /api/v1/accounts/:id/follow      (id = shadow account id)
   │  SukhiFedi.Social.request_follow
   │  → state="pending" (remote target) + sns.outbox.follow.requested
   ▼
SukhiDelivery.Outbox.Handlers.Social.follow
   │  followee_endpoints(account) → actor_uri + shared_inbox_url||inbox_url
   │  Bun follow translator + HTTP-Signature → POST remote inbox
   ▼
Misskey replies Accept(Follow) to our /inbox
   │  Bun inbox.v1 → {action: "save", object: AcceptJSON}
   │  AP.Instructions.maybe_handle_follow_accept
   │  → match inner Follow's actor (local URI) + object (remote shadow URI)
   │  → flip Follow.state → "accepted"
   ▼
Misskey starts pushing alice's posts via Create(Note) to our /inbox
   │  AP.Instructions.maybe_mirror_create_note
   │  → RemoteAccounts.upsert (refresh) + Note row insert (ap_id unique)
   ▼
home timeline join lights up
```

**Local-target follow shortcut:** `Social.request_follow` detects
`target.domain == nil` and lands the row as `accepted` with no outbox
event. Same for unfollow.

**Public timeline scope:** `Timelines.public/1` LEFT JOINs accounts
and filters `domain IS NULL` (default `local: true`) so remote-author
notes never leak into the local public TL.

**Disambiguation:** `(username)` is no longer globally unique. Every
`Repo.get_by(Account, username:)` that intends "the local user" must
also pass `domain: nil`; the repo-wide audit already enforces this.

## 7. Addon system

Three layers can each host addon-contributed code; they declare
themselves with matching ids and share the same `ENABLED_ADDONS` /
`DISABLE_ADDONS` env vars.

### Gateway (`elixir/lib/sukhi_fedi/`)

```elixir
defmodule SukhiFedi.Addons.Streaming do
  use SukhiFedi.Addon, id: :streaming
  @impl true
  def supervision_children,
    do: [SukhiFedi.Addons.Streaming.Registry, SukhiFedi.Addons.Streaming.NatsListener]
end
```

`SukhiFedi.Addon.Registry` scans compiled modules for the persistent
`@sukhi_fedi_addon` attribute at boot, verifies each addon's
`abi_version` major against core (`"1"`), applies the enable/disable
filter, and returns supervision children + NATS subscriptions. Major-
version mismatch is a boot-time crash. An addon's tables are Ecto schemas the
store derives its schema from (docs/STORE.md); nothing to migrate.

### Bun (`bun/addons/`)

```ts
const myAddon: BunAddon = {
  id: "my_addon",
  abi_version: "1.0",
  translators: { "my_addon.widget": handleBuildWidget },
};
export default myAddon;
```

Register in `bun/addons/loader.ts` (static list — Bun imports are
compile-time). Addons contribute extra `fedify.translate.v1` keys
under their own `<addon_id>.<type>` namespace. Core translators
cannot be overridden.

### API plugin node (`api/lib/sukhi_api/capabilities/`)

Each file one capability; `use SukhiApi.Capability, addon: :mastodon_api`
tags it. Untagged capabilities are treated as core. `SukhiApi.Registry`
discovers them at boot via `:application.get_key(:sukhi_api, :modules)`
and filters by the same env vars. DB access goes back through the
gateway (`gateway_rpc`) so the plugin node doesn't run its own Ecto
pool.

See `docs/ADDONS.md` for the full ABI.

## 8. API plugin node (distributed Erlang)

The Mastodon / Misskey REST surface runs as a **separate BEAM node**
under `api/`. The gateway reaches it with `:rpc.call/5` via
`SukhiFedi.Web.PluginPlug`; no HTTP hop, no JSON-over-NATS envelope,
just Erlang distribution over the docker-compose network.

```
client  ──HTTPS──▶  Elixir gateway (node gateway@elixir)
                    └─ router match "/api/v1/*_" or "/api/admin/*_"
                       └─ SukhiFedi.Web.PluginPlug
                          └─ :rpc.call(api@api, SukhiApi.Router, :handle, [req])
                                           │
                                           ▼
                                   api BEAM node (node api@api)
                                   SukhiApi.Registry (auto-discovery)
                                     └─ Capabilities.MastodonInstance
                                     └─ Capabilities.<more>       ← one file = one feature
```

**Request / response contract** (see `SukhiApi.Capability` moduledoc):

```
req  :: %{method: "GET" | "POST" | …, path: "/api/v1/…",
          query: "a=1&b=2", headers: [{k, v}], body: binary}
resp :: %{status: 200, body: iodata, headers: [{k, v}]}
```

**Adding an endpoint** — drop a file in `api/lib/sukhi_api/capabilities/`:

```elixir
defmodule SukhiApi.Capabilities.InstancePeers do
  use SukhiApi.Capability, addon: :mastodon_api  # or omit for core

  @impl true
  def routes, do: [{:get, "/api/v1/instance/peers", &peers/1}]

  def peers(_req), do: {:ok, %{status: 200, body: "[]",
                               headers: [{"content-type", "application/json"}]}}
end
```

That's the entire change. No router edit, no manifest update — the
`use SukhiApi.Capability` macro persists a module attribute;
`SukhiApi.Registry` scans `:application.get_key(:sukhi_api, :modules)`
at runtime and picks up every such module.

**Authenticated endpoints** declare a 4-tuple route with a `scope:` keyword:

```elixir
def routes do
  [{:get, "/api/v1/accounts/verify_credentials", &show/1, scope: "read:accounts"}]
end

def show(req) do
  %{current_account: account, current_app: app, scopes: scopes} = req[:assigns]
  …
end
```

`SukhiApi.Router` parses the `Authorization: Bearer <token>` header,
calls `SukhiFedi.OAuth.verify_bearer/1` on the gateway via
`GatewayRpc`, checks scope superset, and stamps
`req.assigns.current_account` / `current_app` / `scopes` before
dispatching. Missing token → 401, scope mismatch → 403, gateway
unreachable → 503. 3-tuple routes remain unauthenticated.

**Test injection**: `SukhiApi.GatewayRpc.call/3,4` consults
`Application.get_env(:sukhi_api, :gateway_rpc_impl)` first; tests set
this to a fake module that returns canned responses, with no
distributed Erlang round-trip. Production uses the real `:rpc.call`.

**Failure modes**:

- no `plugin_nodes` configured → 503 `{"error":"plugin_unavailable"}`
- node unreachable at `:rpc` time → 503 `{"error":"plugin_rpc_failed"}`
- handler crashes on the remote node → remote catches and returns 500
- path not covered by any capability → remote returns 404
- token verification fails → 401 / 403 / 503 per scope plug above

### 8.1 Mastodon-compatible REST surface (PR1–PR3.5)

Tagged `addon: :mastodon_api`. Each capability lives in
`api/lib/sukhi_api/capabilities/`; views render Mastodon JSON
shapes from `api/lib/sukhi_api/views/`.

| Capability                       | Routes                                                                                                                                                                                                                                                                                                                                                  |
| -------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `MastodonInstance`               | `GET /api/v1/instance`                                                                                                                                                                                                                                                                                                                                  |
| `OAuthApps`                      | `POST /api/v1/apps`, `POST /api/v1/apps/verify_credentials`                                                                                                                                                                                                                                                                                             |
| `OAuth`                          | `GET`/`POST /api/v1/sukhi/oauth/authorize` (JSON: what to show / the redirect), `POST /oauth/token` (auth code / refresh / client_credentials), `POST /oauth/revoke`                                                                                                                                                                                                       |
| `MastodonAccounts`               | `verify_credentials`, `update_credentials`, `lookup`, `relationships`, `:id`, `:id/statuses`, `:id/followers`, `:id/following`                                                                                                                                                                                                                          |
| `MastodonFollows`                | `:id/follow`, `:id/unfollow`                                                                                                                                                                                                                                                                                                                            |
| `BonfireGroups`                  | `POST /api/v1-bonfire/groups/:id/join`, `POST /api/v1-bonfire/groups/:id/leave` (Bonfire's draft groups API; join also follows) |
| `MastodonStatuses`               | `POST /api/v1/statuses`, `GET /:id`, `DELETE /:id`, `GET /:id/context`                                                                                                                                                                                                                                                                                  |
| `MastodonInteractions` (PR3.5)   | `:id/{favourite,unfavourite,reblog,unreblog,bookmark,unbookmark,pin,unpin}`, `GET /api/v1/{bookmarks,favourites}`                                                                                                                                                                                                                                       |
| `MastodonTimelines`              | `GET /api/v1/timelines/home`, `GET /api/v1/timelines/public`                                                                                                                                                                                                                                                                                            |
| `MastodonMedia`                  | `POST /api/v1/media` (sync), `POST /api/v2/media` (async 202), `GET /api/v1/media/:id`, `PUT /api/v1/media/:id`                                                                                                                                                                                                                                         |

Views: `MastodonAccount` (+ `render_credential` for self),
`MastodonRelationship`, `MastodonStatus` (counts + viewer flags via
`%{counts:, viewer:}` ctx), `MastodonMedia`, `Id` (snowflake-ready id
encoder). Pagination helper at `SukhiApi.Pagination` parses
`?max_id=`/`?since_id=`/`?min_id=`/`?limit=` and emits Mastodon
`Link: <…>; rel="next"` headers.

OAuth tables (`oauth_apps`, `oauth_authorization_codes`,
`oauth_access_tokens`) live in `core/migrations` — not in an addon —
so the future `:misskey_api` addon can share the same token store
without crossing the cross-addon FK rule (`ADDONS.md §Migrations`).
Tokens are stored as SHA-256 hashes; the plaintext is returned to
the client only at mint time.

### 8.2 Server-side media uploads

`POST /api/v1/media` accepts `multipart/form-data` (parsed by the
plug-less `SukhiApi.Multipart` since the api node doesn't run a Plug
pipeline). The capability forwards the file bytes to gateway via
`:rpc`, and `SukhiFedi.Addons.Media.create_from_upload/3` PUTs them
into the S3-compatible store (in prod: the rustfs accessory). The
gateway route `/uploads/<key>` proxies them back out of that store,
so the bucket URL and credentials never leave the instance. There is
no on-disk path — without S3 configured the upload stops at
`{:error, :s3_not_configured}`. Inline cap is **8 MiB** to fit the
distributed Erlang transport; presigned-URL flow for larger uploads
is in `TODO.md`.

The existing `generate_upload_url/3` (S3/R2 presigned PUT) is kept
in place for future client-direct uploads but is not yet exposed
through a capability.

## 9. Observability (OpenTelemetry-free)

- **Metrics**: `PromEx` exposes `/metrics` on port 4000. External
  scraper (self-hosted Prometheus, Grafana Cloud Free, …) pulls from
  there. Out of the box: Ecto / Oban / Plug / BEAM system metrics;
  custom metrics via `:telemetry.execute` + `telemetry_metrics`.
- **Dashboards**: not provided in-repo. Point a Grafana instance at
  the Prometheus scraper consuming `http://<host>:4000/metrics`.
- **Traces**: deliberately **not** instrumented. We rejected
  OpenTelemetry / Jaeger / otelcol because (a) Fedify's OTel
  integration is heavy, (b) the operational tax doesn't pay off at our
  scale, and (c) structured logs with a `request_id` cover the
  replay-the-path use case. `elixir/mix.exs` has zero `opentelemetry_*`
  deps on purpose.
- **Structured logging**: every controller / worker should log with
  `Logger.metadata(request_id: …)` so a single incident can be
  reconstructed via `grep`.

Custom metrics to emit as we build each feature:
| Metric                            | Type      | Where                |
| --------------------------------- | --------- | -------------------- |
| `sukhi_outbox_pending_count`      | gauge     | `Outbox.Relay` tick  |
| `sukhi_outbox_publish_rate`       | counter   | `Outbox.Relay`       |
| `sukhi_delivery_success_rate`     | counter   | `Delivery.Worker`    |
| `sukhi_delivery_failure_rate`     | counter   | `Delivery.Worker`    |
| `sukhi_fedify_latency_ms`         | histogram | `FedifyClient`       |
| `sukhi_inbox_request_rate`        | counter   | `InboxController`    |
| `sukhi_delivery_pool_utilization` | gauge     | Finch telemetry       |

## 10. Environment variables

| Var                              | Service | Default                 | Purpose                            |
| -------------------------------- | ------- | ----------------------- | ---------------------------------- |
| `DB_HOST` / `USER` / `PASS` / `NAME` | Elixir | (required in prod) | Postgres connection                |
| `DB_POOL_SIZE`                   | Elixir  | `10`                    | Ecto pool size                     |
| `NATS_HOST` / `NATS_PORT`        | Elixir  | `127.0.0.1:4222`        | NATS client                        |
| `NATS_URL`                       | Bun     | `nats://localhost:4222` | NATS client                        |
| `PLUGIN_NODES`                   | Elixir  | `api@api` (compose)     | Space/comma node list for `:rpc`   |
| `RELEASE_COOKIE`                 | Elixir+api | `sukhi_fedi_dev_cookie` | distributed Erlang shared secret |
| `DOMAIN` / `INSTANCE_TITLE`      | api     | `localhost:4000` / `sukhi-fedi` | NodeInfo / WebFinger output |
| `ENABLED_ADDONS` / `DISABLE_ADDONS` | all  | `all` / `""`            | Comma-separated addon ids          |
| `OJAK_SHADOW` / `OJAK_LD_BACKEND` | Elixir | unset / `native`    | ojak-ex NIF switches (shadow-compare verifiers / RsaSignature2017 via ojak); see `SukhiFedi.Fedi.Ojak` |
| `SMTP_HOST` / `SMTP_PORT` / `SMTP_USERNAME` / `SMTP_PASSWORD` / `MAIL_FROM` | Elixir | _(unset → log transport)_ | Transactional mail (email verification / login codes). Point at OCI Email Delivery (`smtp.email.<region>.oci.oraclecloud.com:587`, approved sender as `MAIL_FROM`) or any SMTP relay |
| `S3_BUCKET` / `S3_ENDPOINT` / `S3_ACCESS_KEY_ID` / `S3_SECRET_ACCESS_KEY` / `S3_REGION` / `S3_PUBLIC_URL` | Elixir | _(unset)_ | Where media lives (rustfs in prod). Uploads fail without it |

## 11. Running locally

### Dev stack
```bash
# postgres + nats + gateway + delivery + api (bun is retired,
# behind the `disabled` profile). See the README quick start for the minimal
# .env + build-from-source override that makes this reachable on the host.
docker-compose up --build
# http://localhost:4000             — Elixir gateway (Mastodon API; pages are a web front's)
# http://localhost:4000/metrics     — PromEx (scrape externally)
```

### Test stack (hermetic, distinct ports)
```bash
docker-compose -f docker-compose.test.yml up -d
# Postgres : localhost:15432   (db: sukhi_fedi_test, ephemeral tmpfs)
# NATS     : localhost:14222   (monitor: :18222)
# fedify-service : NATS Micro service queue "fedify-workers"
```

### Running tests

```bash
# Elixir unit tests (hermetic, no live deps):
cd elixir && mix test --no-start

# Elixir integration tests (needs docker-compose.test.yml up):
cd elixir && mix test --only integration

```

## 12. Horizontal scale posture

- The BEAM nodes are **stateless** — all state lives in Postgres or
  NATS. `mix release` + `docker compose up --scale gateway=N` adds
  gateway replicas; the native `fedify.*.v1` service runs in each and
  auto-load-balances via the NATS Micro queue group `fedify-workers`.
- `Outbox.Relay` takes no row lock, so it runs once: two relays would
  read the same pending rows and deliver them twice. Running more than one
  needs `FOR UPDATE SKIP LOCKED` on its read first.
- ETS caches (WebFinger JRDs, remote actor fetches, imported CryptoKeys
  in the fedify service) are **node-local**; misses fall back to Postgres or a remote
  HTTP fetch, so cache inconsistency across nodes is harmless.
- Future `SUKHI_ROLE=inbox|api|worker|all` env switch lets a single
  image start with different supervision subtrees, so a node can
  specialize in e.g. inbox intake under DoS without affecting user API.

## 13. Migration philosophy (strangler-fig)

The repo arrived at its current shape via small, always-mergeable
stages; each kept `mix test` + `bun test` green and could ship
independently.

```
0   scaffolding            ✅ done
1   Outbox infra           ✅ done
2   NATS Micro (additive)  ✅ done
2-b remove old ap.*        ✅ all moved to fedify.*; ap.* surface and bun/main.ts deleted
3   HTTP consolidation     ✅ WebFinger / NodeInfo / ActorFetcher / RateLimitPlug
3-b Bun HTTP removal       ✅ bun/lib/ deleted (no Hono server); bun/api/ handlers removed
3-c Plugin API (api/)      ✅ distributed-Erlang plugin node; capabilities auto-register
4   Delivery to Elixir     ✅ Worker uses FedifyClient + delivery_receipts
4-b Finch pool + E2E       ✅ Finch pool 50×4 per host
5   God-module split       ✅ db_nats_listener split into 5 Nats.* modules,
                              then the whole db.* surface was removed once no
                              caller remained
6   docs + dead-code purge ✅ stale docs removed; README/ARCHITECTURE align
7   Hot-path optimisation  ✅ FanOut precomputes (body, digest), Oban.insert_all,
                              Outbox.Relay bulk update_all, partial outbox index,
                              per-statement NOTIFY, notes/follows indexes,
                              Bun CryptoKey cache
8   Strangler-fig sweep    ✅ removed pre-refactor web controllers (16),
                              ap.* surface, db.* surface, mfm/key_cache addons,
                              streaming HTTP controller; context modules pruned
                              to live functions only
9   Mastodon API MVP       ✅ OAuth 2.0 + Bearer auth plug; accounts /
                              statuses / timelines / media / interactions
                              capabilities; Outbox.Consumer wires
                              note/follow/like/announce/add/remove subjects
                              into Bun translators + Worker fan-out.
                              See TODO.md for what's deferred (Misskey API,
                              streaming WS, push).
```

If you're adding a feature, first decide which stage it belongs in and
whether it should be deferred until the stage completes. `TODO.md`
tracks the punch list of work that hasn't been picked up yet.
