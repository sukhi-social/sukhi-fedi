# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.AdminWork do
  @moduledoc """
  "走っている作業" on gov.sukhi.social: maintenance scripts that are running
  now, and the ones that ended in the last day. Transport only: what counts
  as running, stalled or recent is `SukhiFedi.ServerActivity.work/1`'s.

    * `GET /api/admin/work` — `{"running": [...], "ended": [...]}`.
      A running entry has `name`, `stage`, `percent` and `eta_s` (null when
      the script could not count ahead), `done`, `total`, `failed`,
      `started_at`, and `stale` (no word from it for a while: it may have
      stopped). An ended entry has `name`, `state` (`done` or `failed`),
      `done`, `failed`, `finished_at`, `last_error`, and for a failed one
      `rerun_command`, the shell line to run it again.

  Admin-only through its scope (the router, `SukhiApi.AdminAuth`).
  """

  use SukhiApi.Capability

  alias SukhiApi.GatewayRpc
  alias SukhiApi.Views.{Id, Timestamp}

  @impl true
  def routes do
    [{:get, "/api/admin/work", &work/1, scope: "admin:read"}]
  end

  def work(_req) do
    case GatewayRpc.run(SukhiFedi.ServerActivity, :work, []) do
      {:ok, %{} = work} ->
        ok(200, %{
          running: Enum.map(Map.get(work, :running, []), &render_running/1),
          ended: Enum.map(Map.get(work, :ended, []), &render_ended/1)
        })

      {:unavailable, why} ->
        ok(503, GatewayRpc.unavailable_body(why))

      _ ->
        ok(500, %{error: "internal_error"})
    end
  end

  defp render_running(r) do
    %{
      id: Id.encode(r.id),
      name: r.name,
      stage: Map.get(r, :stage),
      percent: Map.get(r, :percent),
      eta_s: Map.get(r, :eta_s),
      done: Map.get(r, :done, 0),
      total: Map.get(r, :total, 0),
      failed: Map.get(r, :failed, 0),
      started_at: Timestamp.iso8601(Map.get(r, :started_at)),
      stale: Map.get(r, :stale, false)
    }
  end

  defp render_ended(r) do
    %{
      id: Id.encode(r.id),
      name: r.name,
      state: r.state,
      done: Map.get(r, :done, 0),
      failed: Map.get(r, :failed, 0),
      finished_at: Timestamp.iso8601(Map.get(r, :finished_at)),
      last_error: Map.get(r, :last_error),
      rerun_command: Map.get(r, :rerun_command)
    }
  end

  defp ok(status, body) do
    {:ok, %{status: status, body: JSON.encode!(body), headers: [{"content-type", "application/json"}]}}
  end
end
