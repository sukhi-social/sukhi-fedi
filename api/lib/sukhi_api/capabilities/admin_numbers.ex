# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.AdminNumbers do
  @moduledoc """
  Raw numbers that only the old `/admin` pages could show, for the people
  who run the server and for their scripts. gov does not draw these (it
  says what they mean instead, `docs/GOV_PLAN.ja.md` §3b); they are here
  so `/admin` can close without taking them away.

    * `GET /api/admin/pull_federation` — `SukhiFedi.PullFederation.Stats.report/1`,
      the same JSON as `/admin/pull_federation.json`, over the last 24 hours.
    * `GET /api/admin/wt_relay` — the latest snapshot the WebTransport edge
      relay sent (`SukhiFedi.WtRelayTelemetry.snapshot/0`): `received_at`
      (unix seconds), `conntrack`, and `routes` with per-second rates. When
      the relay has not reported since the gateway started, `received_at`
      is `null` and `routes` is `[]`.

  Admin-only through their scope (the router, `SukhiApi.AdminAuth`).
  """

  use SukhiApi.Capability

  alias SukhiApi.GatewayRpc

  @hours 24

  @impl true
  def routes do
    [
      {:get, "/api/admin/pull_federation", &pull_federation/1, scope: "admin:read"},
      {:get, "/api/admin/wt_relay", &wt_relay/1, scope: "admin:read"}
    ]
  end

  def pull_federation(_req) do
    case GatewayRpc.run(SukhiFedi.PullFederation.Stats, :report, [@hours]) do
      {:ok, %{} = report} -> ok(200, report)
      other -> trouble(other)
    end
  end

  def wt_relay(_req) do
    case GatewayRpc.run(SukhiFedi.WtRelayTelemetry, :snapshot, []) do
      {:ok, %{} = snap} -> ok(200, snap)
      {:ok, nil} -> ok(200, %{received_at: nil, conntrack: nil, routes: []})
      other -> trouble(other)
    end
  end

  defp trouble({:unavailable, why}), do: ok(503, GatewayRpc.unavailable_body(why))
  defp trouble(_), do: ok(500, %{error: "internal_error"})

  defp ok(status, body) do
    {:ok, %{status: status, body: JSON.encode!(body), headers: [{"content-type", "application/json"}]}}
  end
end
