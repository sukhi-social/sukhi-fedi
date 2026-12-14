# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.AdminPeers do
  @moduledoc """
  The servers we choose to be near, read side, for gov.sukhi.social
  (`/admin/relays` and `/admin/map_peers` until gov takes over; the bubble
  is `SukhiApi.Capabilities.AdminBubble`, as it belongs to the moderation
  addon). Transport only: the lists are `SukhiFedi.Relays`' and
  `SukhiFedi.MapPeers`'.

    * `GET /api/admin/relays`                       — relays we follow, and what each answered
    * `GET /api/admin/map_peers`                    — servers on the map
    * `GET /api/admin/map_peers/candidates?q=`      — servers we already hear from, busiest first, not yet on the map

  Bare arrays: each list is a handful, a candidate list at most 50.
  Admin-only through its scope (the router, `SukhiApi.AdminAuth`).
  """

  use SukhiApi.Capability

  alias SukhiApi.GatewayRpc
  alias SukhiApi.Views.{AdminRelay, AdminServer}

  @candidates 50

  @impl true
  def routes do
    [
      {:get, "/api/admin/relays", &relays/1, scope: "admin:read"},
      {:get, "/api/admin/map_peers", &map_peers/1, scope: "admin:read"},
      {:get, "/api/admin/map_peers/candidates", &map_candidates/1, scope: "admin:read"}
    ]
  end

  def relays(_req) do
    with {:ok, rows} when is_list(rows) <- GatewayRpc.run(SukhiFedi.Relays, :list, []) do
      ok(200, AdminRelay.render_list(rows))
    else
      other -> failure(other)
    end
  end

  def map_peers(_req) do
    with {:ok, rows} when is_list(rows) <- GatewayRpc.run(SukhiFedi.MapPeers, :list, []) do
      ok(200, AdminServer.render_list(rows))
    else
      other -> failure(other)
    end
  end

  def map_candidates(req) do
    with {:ok, current} when is_list(current) <- GatewayRpc.run(SukhiFedi.MapPeers, :domains, []),
         {:ok, hosts} when is_list(hosts) <-
           GatewayRpc.run(SukhiFedi.MapPeers, :known_hosts, [[query: q(req), limit: @candidates]]) do
      taken = MapSet.new(current)

      ok(
        200,
        for(%{domain: d, notes: n} <- hosts, not MapSet.member?(taken, d), do: %{domain: d, notes: n})
      )
    else
      other -> failure(other)
    end
  end

  # `?q=` — a part of the domain; blank means "the first ones".
  @doc false
  def q(req) do
    case req[:query] do
      q when is_binary(q) and q != "" ->
        case q |> URI.decode_query() |> Map.get("q") do
          s when is_binary(s) -> s |> String.trim() |> String.slice(0, 100) |> blank_nil()
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp blank_nil(""), do: nil
  defp blank_nil(s), do: s

  defp failure({:unavailable, why}), do: ok(503, GatewayRpc.unavailable_body(why))
  defp failure(_), do: ok(500, %{error: "internal_error"})

  defp ok(status, body) do
    {:ok,
     %{
       status: status,
       body: JSON.encode!(body),
       headers: [{"content-type", "application/json"}]
     }}
  end
end
