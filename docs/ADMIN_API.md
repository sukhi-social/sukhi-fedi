<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
# The admin API: how a route is written

`/api/admin/*` is the one API behind gov.sukhi.social (the plan:
[sukhi-fedi#230](https://github.com/sukhi-social/sukhi-fedi/pull/230),
`docs/GOV_PLAN.ja.md`). Every new admin route follows the same four rules,
so the gov page can treat them all alike.

## 1. Who may call it: the route says so, the router checks

Declare the route with an admin scope. That alone makes it admin-only:

```elixir
{:get, "/api/admin/relays", &list/1, scope: "admin:read"},
{:post, "/api/admin/relays", &add/1, scope: "admin:write"}
```

`SukhiApi.Router` checks the scope, then `SukhiApi.AdminAuth.check/2` checks
`is_admin`, before the handler runs. The handler does not check again; it
reads the admin from `req.assigns.current_account`. A route that must ride an
ordinary scope (so the site's own cookie reaches it) adds `admin: true`.
`api/test/sukhi_api/admin_gate_test.exs` walks every route, so a path under
`/api/admin/` without an admin scope fails the tests.

Reads take `admin:read`, anything that changes something takes `admin:write`.

## 2. Lists: `?page=&per_page=`, answered with `items` and `pagination`

Use `SukhiApi.OffsetPagination` (20 a page by default, at most 100):

```json
{"items": [ … ], "pagination": {"page": 1, "per_page": 20, "total": 42, "total_pages": 3}}
```

A list that is always short (a handful of relays) may answer a bare array,
but say so in the route's moduledoc.

## 3. Errors: a status and `{"error": "<code>"}`

The code is a stable word the page can map to a sentence
(`web-gov/src/api.js`, `sayError`): `admin_required`, `insufficient_scope`,
`<thing>_not_found`, `validation_failed` (with `details`), `invalid_id`,
`rate_limited`. A gateway that cannot be reached is 503 with
`GatewayRpc.unavailable_body/1`. Never put a stack trace or an internal
message in the body.

## 4. Changes: the admin's id goes to the context, the context writes the audit

The handler passes `admin.id` to the gateway context, and the context writes
the `admin_audits` row in the same transaction as the change
(`SukhiFedi.Audit.add_multi/2`, last step). The API node writes no audit of
its own. A change without an audit row is a bug (today: announcements, the
plan's §2).

## Reading what the page shows

A number the page shows is the shaped answer, not a raw count: the admin
should be able to tell from it whether anything needs them (the plan's
§3b). Raw numbers stay in `/api/metrics` and the `sukhi`
shell.
