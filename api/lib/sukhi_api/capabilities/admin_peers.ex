# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.AdminPeers do
  @moduledoc """
  The servers we choose to be near, for gov.sukhi.social (`/admin/relays`
  and `/admin/map_peers` until gov takes over; the bubble is
  `SukhiApi.Capabilities.AdminBubble`, as it belongs to the moderation
  addon). Transport only: the lists, the changes and their audit rows are
  `SukhiFedi.Relays`' and `SukhiFedi.MapPeers`'.

    * `GET    /api/admin/relays`                  — relays we follow, and what each answered
    * `POST   /api/admin/relays`                  — follow one: `{"url": "<the relay's actor URL>"}`
    * `DELETE /api/admin/relays/:id`              — leave one (the `Undo` goes to it)
    * `GET    /api/admin/map_peers`               — servers on the map
    * `GET    /api/admin/map_peers/candidates?q=` — servers we already hear from, busiest first, not yet on the map
    * `POST   /api/admin/map_peers`               — put one on the map: `{"domain": "…"}`
    * `DELETE /api/admin/map_peers?domain=`       — take one off

  Following a relay can be refused: `422` with `unsafe_url` (not a public
  https address), `relay_unreachable` (its actor could not be fetched) or
  `relay_no_inbox`; `409 already_subscribed`.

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
      {:post, "/api/admin/relays", &follow_relay/1, scope: "admin:write"},
      {:delete, "/api/admin/relays/:id", &leave_relay/1, scope: "admin:write"},
      {:get, "/api/admin/map_peers", &map_peers/1, scope: "admin:read"},
      {:get, "/api/admin/map_peers/candidates", &map_candidates/1, scope: "admin:read"},
      {:post, "/api/admin/map_peers", &add_map_peer/1, scope: "admin:write"},
      {:delete, "/api/admin/map_peers", &remove_map_peer/1, scope: "admin:write"}
    ]
  end

  def relays(_req) do
    with {:ok, rows} when is_list(rows) <- GatewayRpc.run(SukhiFedi.Relays, :list, []) do
      ok(200, AdminRelay.render_list(rows))
    else
      other -> failure(other)
    end
  end

  def follow_relay(req) do
    admin = req.assigns.current_account

    case decode_body(req) |> Map.get("url") |> text() do
      nil ->
        blank(:url)

      url ->
        case GatewayRpc.run(SukhiFedi.Relays, :subscribe, [url, admin]) do
          {:ok, relay} -> ok(200, AdminRelay.render(relay))
          {:error, :unsafe_url} -> ok(422, %{error: "unsafe_url"})
          {:error, :unreachable} -> ok(422, %{error: "relay_unreachable"})
          {:error, :no_inbox} -> ok(422, %{error: "relay_no_inbox"})
          {:error, :already_subscribed} -> ok(409, %{error: "already_subscribed"})
          other -> failure(other)
        end
    end
  end

  def leave_relay(req) do
    admin = req.assigns.current_account

    case GatewayRpc.run(SukhiFedi.Relays, :unsubscribe, [req[:path_params]["id"], admin.id]) do
      {:ok, relay} -> ok(200, AdminRelay.render(relay))
      {:error, :not_found} -> ok(404, %{error: "relay_not_found"})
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

  def add_map_peer(req) do
    admin = req.assigns.current_account

    case decode_body(req) |> Map.get("domain") |> domain() do
      nil ->
        blank(:domain)

      d ->
        case GatewayRpc.run(SukhiFedi.MapPeers, :add, [d, admin.id]) do
          {:ok, server} -> ok(200, AdminServer.render(server))
          other -> failure(other)
        end
    end
  end

  def remove_map_peer(req) do
    admin = req.assigns.current_account

    case query_domain(req) do
      nil ->
        blank(:domain)

      d ->
        case GatewayRpc.run(SukhiFedi.MapPeers, :remove, [d, admin.id]) do
          {:ok, server} -> ok(200, AdminServer.render(server))
          {:error, :not_found} -> ok(404, %{error: "map_peer_not_found"})
          other -> failure(other)
        end
    end
  end

  # ── shared with AdminBubble ──────────────────────────────────────────────

  @doc false
  # A domain as typed: trimmed, lower case; blank (or not text) is nil.
  def domain(s) when is_binary(s), do: s |> String.trim() |> String.downcase() |> blank_nil()
  def domain(_), do: nil

  @doc false
  # `?domain=` of a DELETE, as `domain/1` reads it.
  def query_domain(req) do
    case req[:query] do
      q when is_binary(q) and q != "" -> q |> URI.decode_query() |> Map.get("domain") |> domain()
      _ -> nil
    end
  end

  @doc false
  # A JSON object body, or an empty map.
  def decode_body(req) do
    case JSON.decode(req[:body] || "") do
      {:ok, %{} = body} -> body
      _ -> %{}
    end
  end

  @doc false
  def blank(field),
    do: ok(422, %{error: "validation_failed", details: %{field => ["can't be blank"]}})

  defp text(s) when is_binary(s), do: s |> String.trim() |> blank_nil()
  defp text(_), do: nil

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
