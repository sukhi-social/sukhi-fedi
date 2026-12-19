# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.AdminToday do
  @moduledoc """
  The first page of gov.sukhi.social ("きょうのこと"): what is waiting for
  an admin. Transport only: what counts as waiting is `SukhiFedi.Today`'s.

    * `GET /api/admin/today` — a bare array, one entry per kind of waiting
      work: `kind` (`join_applications`, `reports`, `feedback`, `update`,
      `suspensions`),
      `count`, and `oldest_at`, when the oldest of them came in. A kind with
      nothing waiting is left out, so `[]` means there is nothing to do.
      `update` also has `state` (`update_available`, `rejected`, `error`,
      `stale`) and `version` (the waiting version, or null).

  Admin-only through its scope (the router, `SukhiApi.AdminAuth`).
  """

  use SukhiApi.Capability

  alias SukhiApi.GatewayRpc
  alias SukhiApi.Views.Timestamp

  @impl true
  def routes do
    [{:get, "/api/admin/today", &today/1, scope: "admin:read"}]
  end

  def today(_req) do
    case GatewayRpc.run(SukhiFedi.Today, :waiting, []) do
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
      kind: Map.get(item, :kind),
      count: Map.get(item, :count),
      oldest_at: Timestamp.iso8601(Map.get(item, :oldest_at))
    }
    |> Map.merge(Map.take(item, [:state, :version]))
  end

  defp ok(status, body) do
    {:ok, %{status: status, body: JSON.encode!(body), headers: [{"content-type", "application/json"}]}}
  end
end
