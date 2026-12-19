# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.AdminPullPeers do
  @moduledoc """
  "Pull Federation の相手" on gov.sukhi.social: the hosts this server has
  exchanged Pull Federation traffic with, busiest first, and which of
  them are failing (what the Peers table of the old
  `/admin/pull_federation` page showed). Transport only: the reading is
  `SukhiFedi.PullFederation.Stats.peers/1`'s. gov says what each row
  means; the totals stay in `GET /api/admin/pull_federation`.

    * `GET /api/admin/pull_peers` — a list, at most 30. Each has `host`,
      `capable` (it declares Pull Federation), `last_at` (latest
      exchange), `counts` (`notify_sent`, `notify_failed`,
      `notify_received`, `pull_ok`, `pull_failed`, `activities_applied`,
      `activities_rejected`, `stream_served`, each 0 when absent), and
      `notify` / `pull`: `{"failures", "last_error"}` while sending a
      notification to it, or pulling from it, keeps failing, else `null`.

  Admin-only through its scope (the router, `SukhiApi.AdminAuth`).
  """

  use SukhiApi.Capability

  alias SukhiApi.GatewayRpc

  @limit 30
  @kinds ~w(notify_sent notify_failed notify_received pull_ok pull_failed
            activities_applied activities_rejected stream_served)

  @impl true
  def routes do
    [{:get, "/api/admin/pull_peers", &pull_peers/1, scope: "admin:read"}]
  end

  def pull_peers(_req) do
    case GatewayRpc.run(SukhiFedi.PullFederation.Stats, :peers, [@limit]) do
      {:ok, peers} when is_list(peers) ->
        ok(200, Enum.map(peers, &render/1))

      {:unavailable, why} ->
        ok(503, GatewayRpc.unavailable_body(why))

      _ ->
        ok(500, %{error: "internal_error"})
    end
  end

  defp render(p) do
    counts = Map.get(p, :counts, %{})

    %{
      host: p.host,
      capable: Map.get(p, :capable, false),
      last_at: utc(Map.get(p, :last_at)),
      counts: Map.new(@kinds, &{&1, Map.get(counts, &1, 0)}),
      notify: failing(Map.get(p, :notify)),
      pull: failing(Map.get(p, :pull))
    }
  end

  # Only a host that is failing now is worth a word.
  defp failing(%{failures: n} = s) when is_integer(n) and n > 0,
    do: %{failures: n, last_error: Map.get(s, :last_error)}

  defp failing(_), do: nil

  # The stat tables keep naive UTC.
  defp utc(%NaiveDateTime{} = t), do: NaiveDateTime.to_iso8601(t) <> "Z"
  defp utc(%DateTime{} = t), do: DateTime.to_iso8601(t)
  defp utc(_), do: nil

  defp ok(status, body) do
    {:ok, %{status: status, body: JSON.encode!(body), headers: [{"content-type", "application/json"}]}}
  end
end
