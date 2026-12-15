# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.AdminReach do
  @moduledoc """
  The servers our posts are not reaching, one entry per server, for gov's
  "きょうのこと" and its server page. Transport only: what counts as not
  reaching is `SukhiFedi.Reach`'s.

    * `GET /api/admin/reach` — a bare array, longest-troubled first, at
      most 50: `host`, `retrying` and `given_up` (sends), `inboxes`,
      `since` (when the oldest late send was queued), `resting_until`
      (the end of the server's announced rest, FEP-f799, or `null`) and
      `last_error` (for "くわしく"). `[]` means nothing is late.

  Admin-only through its scope (the router, `SukhiApi.AdminAuth`).
  """

  use SukhiApi.Capability

  alias SukhiApi.GatewayRpc
  alias SukhiApi.Views.Timestamp

  @impl true
  def routes do
    [{:get, "/api/admin/reach", &reach/1, scope: "admin:read"}]
  end

  def reach(_req) do
    case GatewayRpc.run(SukhiFedi.Reach, :unreached, []) do
      {:ok, items} when is_list(items) ->
        ok(200, Enum.map(items, &render/1))

      {:unavailable, why} ->
        ok(503, GatewayRpc.unavailable_body(why))

      _ ->
        ok(500, %{error: "internal_error"})
    end
  end

  defp render(item) do
    %{
      host: Map.get(item, :host),
      retrying: Map.get(item, :retrying, 0),
      given_up: Map.get(item, :given_up, 0),
      inboxes: Map.get(item, :inboxes, 0),
      since: Timestamp.iso8601(Map.get(item, :since)),
      resting_until: Timestamp.iso8601(Map.get(item, :resting_until)),
      last_error: Map.get(item, :last_error)
    }
  end

  defp ok(status, body) do
    {:ok, %{status: status, body: JSON.encode!(body), headers: [{"content-type", "application/json"}]}}
  end
end
