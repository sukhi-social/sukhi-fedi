# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.AdminBubble do
  @moduledoc """
  The bubble, for gov.sukhi.social (`/admin/bubble_instances` until gov
  takes over). Transport only: the list, the changes and their audit rows
  are `SukhiFedi.Addons.Moderation`'s, so this capability comes and goes
  with the moderation addon.

    * `GET    /api/admin/bubble_instances`               — servers in the bubble
    * `GET    /api/admin/bubble_instances/candidates?q=` — servers we already know, not yet in it
    * `POST   /api/admin/bubble_instances`               — bring one in: `{"domain": "…"}`
    * `DELETE /api/admin/bubble_instances?domain=`       — take one out

  Bare arrays (a handful; candidates at most 50). Admin-only through its
  scope (the router, `SukhiApi.AdminAuth`).
  """

  use SukhiApi.Capability, addon: :moderation

  alias SukhiApi.Capabilities.AdminPeers
  alias SukhiApi.GatewayRpc
  alias SukhiApi.Views.AdminServer

  @moderation SukhiFedi.Addons.Moderation
  @candidates 50

  @impl true
  def routes do
    [
      {:get, "/api/admin/bubble_instances", &bubble/1, scope: "admin:read"},
      {:get, "/api/admin/bubble_instances/candidates", &bubble_candidates/1, scope: "admin:read"},
      {:post, "/api/admin/bubble_instances", &add/1, scope: "admin:write"},
      {:delete, "/api/admin/bubble_instances", &remove/1, scope: "admin:write"}
    ]
  end

  def bubble(_req) do
    with {:ok, rows} when is_list(rows) <- GatewayRpc.run(@moderation, :list_bubble_instances, []) do
      ok(200, AdminServer.render_list(rows))
    else
      other -> failure(other)
    end
  end

  def bubble_candidates(req) do
    with {:ok, current} when is_list(current) <- GatewayRpc.run(@moderation, :list_bubble_instances, []),
         {:ok, domains} when is_list(domains) <-
           GatewayRpc.run(@moderation, :known_domains, [AdminPeers.q(req), [limit: @candidates]]) do
      taken = MapSet.new(current, & &1.domain)
      ok(200, for(d <- domains, not MapSet.member?(taken, d), do: %{domain: d}))
    else
      other -> failure(other)
    end
  end

  def add(req) do
    admin = req.assigns.current_account

    case req |> AdminPeers.decode_body() |> Map.get("domain") |> AdminPeers.domain() do
      nil ->
        AdminPeers.blank(:domain)

      d ->
        case GatewayRpc.run(@moderation, :add_bubble_instance, [d, admin.id]) do
          {:ok, server} -> ok(200, AdminServer.render(server))
          other -> failure(other)
        end
    end
  end

  def remove(req) do
    admin = req.assigns.current_account

    case AdminPeers.query_domain(req) do
      nil ->
        AdminPeers.blank(:domain)

      d ->
        case GatewayRpc.run(@moderation, :remove_bubble_instance, [d, admin.id]) do
          {:ok, %{domain: gone}} -> ok(200, %{domain: gone})
          {:error, :not_found} -> ok(404, %{error: "bubble_instance_not_found"})
          other -> failure(other)
        end
    end
  end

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
