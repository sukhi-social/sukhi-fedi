# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Web.WebSurfaceTest do
  use ExUnit.Case, async: true

  # This file exists because `/metrics` was open for months and nobody
  # decided that — it was the default, and defaults don't get revisited.
  # It carried no personal data, but it handed anyone the exact version
  # of every dependency, the internal database host and name, and every
  # table name.
  #
  # So: every door in the router is listed below, on one of two lists.
  # Adding a route makes this test fail until you put it on one, which
  # is the whole point — the question "may this be reached from the
  # internet?" gets asked once, by a person, at the time the door is cut.
  #
  # It is a yes/no about *reachability from the edge*, not about who is
  # authorised once they arrive. Most `@edge` routes still want a session
  # or a bearer; that lives with the route. This list only answers "is
  # this meant to be answerable from outside at all".

  @router Path.join(__DIR__, "../../../lib/sukhi_fedi/web/router.ex")

  # Meant to be reachable from the internet.
  @edge [
    # ── User-facing login (session_token cookie minter)
    "post /login",
    "post /login/totp",
    "post /login/email/request",
    "post /login/email",
    "post /login/passkey/options",
    "post /login/passkey",
    "post /logout",
    # the browser's accounts, one at a time (switch / sign one out); cookie only
    "post /auth/sessions/primary",
    "post /auth/sessions/remove",
    "post /signup/email/request",
    "post /signup/email/confirm",
    "post /signup/session",

    # ── Legal pages (static HTML baked at compile time)
    "get /privacy",
    "get /terms",
    "get /legal",
    "get /support",
    "get /licenses",
    "get /licenses/rust",
    "get /credits",

    # ── Password set / change / remove (session_token cookie required)
    "post /settings/password",
    "post /settings/password/remove",

    # ── Login-factor management (cookie-gated; see SecurityController)
    "get /auth/state",
    "post /settings/reauth/request",
    "post /settings/email/request",
    "post /settings/email/confirm",
    "post /settings/totp/setup",
    "post /settings/totp/enable",
    "post /settings/totp/disable",
    "post /settings/passkeys/options",
    "post /settings/passkeys",
    "post /settings/passkeys/:id/rename",
    "post /settings/passkeys/:id/delete",
    "get /settings/sessions",
    "post /settings/sessions/:id/revoke",
    # the Matrix account page's calls: the same cookie and re-proof as the
    # ones above, and 404 while the addon is off
    "get /settings/matrix/state",
    "post /settings/matrix/devices/:device_id/sign_out",
    "post /settings/matrix/reset",

    # ── Self-cleanup (archive own old posts; cookie-gated, reauth on execute)
    "post /settings/cleanup/preview",
    "post /settings/cleanup/execute",

    # ── Closing one's own account (cookie-gated, reauth on request)
    "get /settings/close/status",
    "post /settings/close/request",
    "post /settings/close/cancel",

    # ── The few files the gateway hands out itself (custom emoji, the
    #    placeholder avatar) — no page, icon or manifest: those are the web front's
    "get /static/*path",

    # ── Anything no route above names: a page of a web front (WEB_UPSTREAMS)
    #    when one claims it, the `/@alice` preview for a crawler, else 404
    "get /*path",

    # ── ActivityPub / well-known (handled natively by Elixir)
    "get /.well-known/webfinger",
    "get /.well-known/host-meta",
    "get /users/:name",
    "get /users/:name/featured",
    "get /users/:name/followers",
    "get /users/:name/following",
    "get /users/:name/invites/:code",
    "get /users/:name/pendingFollowers",
    "get /users/:name/pendingFollowing",
    "get /users/:name/outbox",
    "get /users/:name/notes/:note_id",
    "get /users/:name/notes/:note_id/replies",
    "get /users/:name/quote-auth/:id",
    "post /users/:name/inbox",
    "post /inbox",

    # ── Pull Federation (signed by the peer; see docs/PULL_FEDERATION.md)
    "post /pull/v1/notify",
    "get /pull/v1/stream",

    # ── NodeInfo (Elixir-native)
    "get /.well-known/nodeinfo",
    "get /nodeinfo/2.0",
    "get /nodeinfo/2.1",

    # ── Uploaded media
    "get /uploads/*path",

    # ── Remote media proxy
    "get /proxy/media/:id",
    "get /proxy/avatar/:id",
    "get /proxy/header/:id",
    "get /proxy/deco/:id/:n",

    # ── Human-facing HTML + JSON proxy for nodeinfo lookup
    "get /",
    "get /posts/:id",
    "get /d/:slug/p/:id",
    "get /api/nodeinfo",
    "get /api/watchers",
    "post /api/watchers",
    "get /api/stats/stream",

    # ── Health
    # `/up` says only "the BEAM answers". Deliberately no version, no
    # counts — a load balancer needs one bit, and one bit is all it gets.
    "get /up",

    # `/.sukhi/intake.json` is the same shape: open or closed since when,
    # why, and when to come back (SukhiShared.Intake.public/1). No path,
    # no count, no backup location; it never touches the store.
    "get /.sukhi/intake.json",

    # ── Mastodon/Misskey REST API — dispatched to plugin nodes
    "get /api/v1/streaming",
    "get /api/v1/streaming/user",
    "get /api/v1/streaming/user/notification",
    "get /api/wt",
    "get /api/map",

    # ── The API's own reference (built on the plugin node from the routes it
    #    serves; lists endpoints and the scope each needs, no data)
    "get /api/docs",
    "get /api/docs.json",
    # The feedback inbox: anonymous callers are welcome by design (a person
    # who has not signed in can still say something is wrong). Held by its
    # own per-peer limit (5 / 15 min) at the route, a 2000-char cap in the
    # changeset, and storage that keeps no IP. Reading it is admin-only
    # (`/api/v1/admin/feedback`, behind the `match` below).
    "post /api/v1/feedback",
    # Asking to join: no account yet, so open; held by a per-peer limit
    # (10 / 15 min, one bucket for the family) at the route, a per-address
    # mail limit in the context, and a changeset on every field. Applications
    # nobody confirmed are deleted after three hours.
    "post /api/v1/join",
    "post /api/v1/join/*_",
    "match /api/v1/*_",
    "match /api/v1-bonfire/*_",
    "match /api/i/*_",
    "match /api/emojis",
    "match /api/emoji",
    "match /api/admin/*_",
    "match /api/v2/*_",
    # Where the authorization server is (RFC 8414): public by its nature,
    # endpoint addresses only.
    "get /.well-known/oauth-authorization-server",
    # Matrix clients register themselves before anyone signs in (RFC 7591);
    # ClientRegistration decides what is accepted. 404 unless the addon is on or sukhi-matrix is connected.
    "match /oauth/register",
    # Token, revoke and authorize; introspect answers only its one client's
    # credentials, and is 404 while none is set.
    "match /oauth/*_",

    # ── Matrix (the :matrix addon; 404 unless instance.json turns it on)
    "match /_matrix/*_",
    "get /.well-known/matrix/*_"
  ]

  # Must not answer a stranger. Each one says why, and how it is held shut.
  @closed [
    # PromEx scrape output. No personal data, but it names every
    # dependency and its version, the internal db host and name, every
    # table, and the shape of the load. Behind the `:metrics_token`
    # bearer; 404 when no token is configured, so a fresh operator is
    # closed by default rather than open by default.
    "get /metrics",

    # The JSON shape of the same telemetry (live snapshot + stored
    # history). Same bearer, same 404-when-unconfigured.
    "get /api/metrics"
  ]

  test "every route in the router is declared, on exactly one list" do
    declared = @edge ++ @closed
    actual = routes()

    duplicates = declared -- Enum.uniq(declared)
    assert duplicates == [], "declared twice: #{inspect(duplicates)}"

    undeclared = actual -- declared
    stale = declared -- actual

    assert undeclared == [],
           """
           New doors in the router that nobody has decided about:

           #{Enum.map_join(undeclared, "\n", &"    #{&1}")}

           May each of these be reached from the internet? Put it on
           @edge if yes, on @closed (with a note saying how it is held
           shut) if no. Answering here is the point of this test.
           """

    assert stale == [],
           """
           Declared here but no longer in the router:

           #{Enum.map_join(stale, "\n", &"    #{&1}")}

           If the route is gone, drop the line.
           """
  end

  # Routes are read from the source rather than from Plug.Router, which
  # compiles them into `do_match/4` clauses and keeps no table to ask.
  defp routes do
    @router
    |> File.read!()
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      case Regex.run(~r/^  (get|post|put|patch|delete|match|options) "([^"]*)"/, line) do
        [_, method, path] -> ["#{method} #{path}"]
        nil -> []
      end
    end)
  end
end
