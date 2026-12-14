# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.AdminInvites do
  @moduledoc """
  Invite codes, read side, for gov.sukhi.social (`/admin/invite_codes`
  until gov takes over). Transport only: the codes are
  `SukhiFedi.InviteCodes`'.

    * `GET /api/admin/invite_codes` — the newest 100, each with who
      issued it, in whose name, how many have used it and who

  A bare array: there are rarely more than a few dozen codes, and the
  newest are the ones an admin looks for. Admin-only through its scope
  (the router, `SukhiApi.AdminAuth`).
  """

  use SukhiApi.Capability

  alias SukhiApi.GatewayRpc
  alias SukhiApi.Views.AdminInvite

  @limit 100

  @impl true
  def routes do
    [{:get, "/api/admin/invite_codes", &list/1, scope: "admin:read"}]
  end

  def list(_req) do
    case GatewayRpc.run(SukhiFedi.InviteCodes, :list, [[limit: @limit]]) do
      {:ok, codes} when is_list(codes) -> ok(200, AdminInvite.render_list(codes, DateTime.utc_now()))
      {:unavailable, why} -> ok(503, GatewayRpc.unavailable_body(why))
      _ -> ok(500, %{error: "internal_error"})
    end
  end

  defp ok(status, body) do
    {:ok, %{status: status, body: JSON.encode!(body), headers: [{"content-type", "application/json"}]}}
  end
end
