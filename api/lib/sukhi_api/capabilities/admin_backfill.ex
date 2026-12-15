# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.AdminBackfill do
  @moduledoc """
  "フォロー先の過去の投稿" on gov.sukhi.social: how far the outbox
  backfill of followed remote accounts has got (what the old
  `/admin/backfill` page showed). Transport only: the reading is
  `SukhiFedi.Federation.OutboxBackfill.progress/0`'s.

    * `GET /api/admin/backfill` — `{"counts": {...}, "unfinished": [...]}`.
      `counts` has `done`, `running`, `pending`, `failed` and `untouched`
      (never tried: picked up again on the next restart). `unfinished`
      lists the accounts not done yet, failed first, each with `username`,
      `domain`, `actor_uri`, `state`, `mirrored` (posts copied so far),
      `attempted_at` and `error`. Done accounts are only counted.

  Admin-only through its scope (the router, `SukhiApi.AdminAuth`).
  """

  use SukhiApi.Capability

  alias SukhiApi.GatewayRpc
  alias SukhiApi.Views.Timestamp

  @impl true
  def routes do
    [{:get, "/api/admin/backfill", &backfill/1, scope: "admin:read"}]
  end

  def backfill(_req) do
    case GatewayRpc.run(SukhiFedi.Federation.OutboxBackfill, :progress, []) do
      {:ok, %{} = p} ->
        ok(200, %{
          counts: Map.get(p, :counts, %{}),
          unfinished: Enum.map(Map.get(p, :unfinished, []), &render/1)
        })

      {:unavailable, why} ->
        ok(503, GatewayRpc.unavailable_body(why))

      _ ->
        ok(500, %{error: "internal_error"})
    end
  end

  defp render(a) do
    %{
      username: a.username,
      domain: a.domain,
      actor_uri: Map.get(a, :actor_uri),
      state: a.state,
      mirrored: Map.get(a, :mirrored, 0),
      attempted_at: Timestamp.iso8601(Map.get(a, :attempted_at)),
      error: Map.get(a, :error)
    }
  end

  defp ok(status, body) do
    {:ok, %{status: status, body: JSON.encode!(body), headers: [{"content-type", "application/json"}]}}
  end
end
