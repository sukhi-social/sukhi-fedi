# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.AdminWorkTest do
  @moduledoc "`GET /api/admin/work`: the maintenance scripts running now, and the ones that just ended."

  use ExUnit.Case, async: false

  alias SukhiApi.Router

  defmodule FakeRpc do
    def call(mod, fun, args), do: call(mod, fun, args, 5_000)

    def call(SukhiFedi.OAuth, :verify_bearer, _args, _t) do
      {:ok,
       {:ok,
        %{
          account: %{id: "019a0000-0000-7000-8000-000000000009", username: "kuro", is_admin: true},
          app: %{id: 7, name: "gov"},
          scopes: ["admin:read"]
        }}}
    end

    def call(SukhiFedi.ServerActivity, :work, [], _t) do
      case Application.get_env(:sukhi_api, :fake_work) do
        nil -> {:error, :not_connected}
        work -> {:ok, work}
      end
    end

    def call(_, _, _, _), do: {:error, :not_connected}
  end

  setup do
    keys = [:gateway_rpc_impl, :enabled_addons, :fake_work]
    prev = for k <- keys, do: {k, Application.get_env(:sukhi_api, k)}

    Application.put_env(:sukhi_api, :gateway_rpc_impl, FakeRpc)
    Application.put_env(:sukhi_api, :enabled_addons, :all)
    Application.delete_env(:sukhi_api, :fake_work)

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> Application.delete_env(:sukhi_api, k)
        {k, v} -> Application.put_env(:sukhi_api, k, v)
      end)
    end)
  end

  defp get(path) do
    {:ok, resp} =
      Router.handle(%{method: "GET", path: path, query: "", headers: [{"authorization", "Bearer t"}]})

    {resp.status, JSON.decode!(resp.body)}
  end

  test "what is running and how far, and what ended with how to run it again" do
    Application.put_env(:sukhi_api, :fake_work, %{
      running: [
        %{
          id: "019a0000-0000-7000-8000-0000000000a1",
          name: "wipe_remote",
          stage: "deleting",
          percent: 60,
          eta_s: 120,
          done: 6,
          total: 10,
          failed: 0,
          started_at: ~U[2026-12-15 09:00:00Z],
          stale: false
        }
      ],
      ended: [
        %{
          id: "019a0000-0000-7000-8000-0000000000a2",
          name: "refetch_actors",
          state: "failed",
          done: 1,
          failed: 1,
          finished_at: ~U[2026-12-15 08:00:00Z],
          last_error: "boom",
          rerun_command: "bin/sukhi_fedi rpc 'SukhiFedi.Maintenance.RefetchActors.run(:execute)'"
        }
      ]
    })

    assert {200, %{"running" => [running], "ended" => [ended]}} = get("/api/admin/work")

    assert %{
             "name" => "wipe_remote",
             "stage" => "deleting",
             "percent" => 60,
             "eta_s" => 120,
             "stale" => false,
             "started_at" => "2026-12-15T09:00:00Z"
           } = running

    assert %{
             "state" => "failed",
             "last_error" => "boom",
             "finished_at" => "2026-12-15T08:00:00Z",
             "rerun_command" => "bin/sukhi_fedi rpc " <> _
           } = ended
  end

  test "nothing going on is two empty lists" do
    Application.put_env(:sukhi_api, :fake_work, %{running: [], ended: []})
    assert {200, %{"running" => [], "ended" => []}} = get("/api/admin/work")
  end

  test "a gateway that can't be reached is a 503" do
    assert {503, %{"error" => "gateway_not_connected"}} = get("/api/admin/work")
  end
end
