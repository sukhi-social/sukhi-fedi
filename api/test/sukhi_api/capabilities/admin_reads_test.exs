# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.AdminReadsTest do
  @moduledoc """
  The read-only admin lists gov needs: invite codes, relays, the map, the
  bubble. Who may call them is the router's (`admin_gate_test.exs`); this
  is what they say.
  """

  use ExUnit.Case, async: false

  alias SukhiApi.Router

  @admin "019a0000-0000-7000-8000-000000000009"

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

    def call(mod, fun, args, _t) do
      send(Application.fetch_env!(:sukhi_api, :fake_pid), {:rpc, mod, fun, args})

      case Map.fetch(Application.get_env(:sukhi_api, :fake_answers, %{}), {mod, fun}) do
        {:ok, answer} -> {:ok, answer}
        :error -> {:error, :not_connected}
      end
    end
  end

  setup do
    keys = [:gateway_rpc_impl, :enabled_addons, :fake_answers, :fake_pid]
    prev = for k <- keys, do: {k, Application.get_env(:sukhi_api, k)}

    Application.put_env(:sukhi_api, :gateway_rpc_impl, FakeRpc)
    Application.put_env(:sukhi_api, :enabled_addons, :all)
    Application.put_env(:sukhi_api, :fake_pid, self())
    Application.put_env(:sukhi_api, :fake_answers, %{})

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> Application.delete_env(:sukhi_api, k)
        {k, v} -> Application.put_env(:sukhi_api, k, v)
      end)
    end)
  end

  defp answer(table), do: Application.put_env(:sukhi_api, :fake_answers, table)

  defp get(path, query \\ "") do
    {:ok, resp} =
      Router.handle(%{
        method: "GET",
        path: path,
        query: query,
        headers: [{"authorization", "Bearer t"}]
      })

    {resp.status, JSON.decode!(resp.body)}
  end

  defp person(id, name), do: %{id: id, username: name}

  describe "GET /api/admin/invite_codes" do
    test "the newest 100, with who issued it, in whose name, who used it, and whether it still opens" do
      far = DateTime.add(DateTime.utc_now(), 86_400, :second)
      past = DateTime.add(DateTime.utc_now(), -86_400, :second)

      answer(%{
        {SukhiFedi.InviteCodes, :list} => [
          %{
            id: "019a0000-0000-7000-8000-0000000000c1",
            code: "ABCD-1234",
            note: "for the reading group",
            max_uses: 3,
            uses_count: 1,
            expires_at: far,
            created_at: ~U[2026-12-01 00:00:00Z],
            issued_by: person(@admin, "kuro"),
            on_behalf_of: person("019a0000-0000-7000-8000-0000000000a2", "shiro"),
            uses: [%{account: person("019a0000-0000-7000-8000-0000000000a3", "mike"), used_at: ~U[2026-12-02 00:00:00Z]}]
          },
          %{id: "019a0000-0000-7000-8000-0000000000c2", code: "X", max_uses: 1, uses_count: 1, issued_by: nil, uses: []},
          %{id: "019a0000-0000-7000-8000-0000000000c3", code: "Y", max_uses: 5, uses_count: 0, expires_at: past}
        ]
      })

      assert {200, [open, used_up, expired]} = get("/api/admin/invite_codes")
      assert_received {:rpc, SukhiFedi.InviteCodes, :list, [[limit: 100]]}

      assert open["state"] == "open"
      assert open["code"] == "ABCD-1234"
      assert open["issued_by"] == %{"id" => @admin, "username" => "kuro"}
      assert open["on_behalf_of"]["username"] == "shiro"
      assert [%{"account" => %{"username" => "mike"}, "used_at" => "2026-12-02T00:00:00Z"}] = open["used_by"]

      assert used_up["state"] == "used_up"
      assert used_up["issued_by"] == nil
      assert expired["state"] == "expired"
      assert expired["used_by"] == []
    end

    test "gateway down → 503" do
      assert {503, _} = get("/api/admin/invite_codes")
    end
  end

  describe "GET /api/admin/relays" do
    test "each relay with what it answered" do
      answer(%{
        {SukhiFedi.Relays, :list} => [
          %{
            id: "019a0000-0000-7000-8000-0000000000e1",
            actor_uri: "https://relay.example/actor",
            inbox_uri: "https://relay.example/inbox",
            state: "accepted",
            decided_by_id: @admin,
            registered_at: ~U[2026-12-01 00:00:00Z]
          }
        ]
      })

      assert {200, [relay]} = get("/api/admin/relays")
      assert relay["actor_uri"] == "https://relay.example/actor"
      assert relay["state"] == "accepted"
      assert relay["created_at"] == "2026-12-01T00:00:00Z"
    end
  end

  describe "the map" do
    test "servers on it, with whether we still reach them" do
      answer(%{
        {SukhiFedi.MapPeers, :list} => [
          %{domain: "a.example", software_name: "mastodon", version: "4.3", last_polled_at: ~U[2026-12-14 00:00:00Z], consecutive_failures: 0},
          %{domain: "b.example", consecutive_failures: 4, last_polled_at: ~U[2026-12-14 00:00:00Z]},
          %{domain: "c.example", inactive: true},
          %{domain: "d.example"}
        ]
      })

      assert {200, rows} = get("/api/admin/map_peers")
      assert Enum.map(rows, & &1["reach"]) == ["reachable", "failing", "gone_quiet", "unknown"]
      assert hd(rows)["software"] == "mastodon"
    end

    test "candidates: busiest first, not those already on the map; ?q= goes through trimmed" do
      answer(%{
        {SukhiFedi.MapPeers, :domains} => ["a.example"],
        {SukhiFedi.MapPeers, :known_hosts} => [%{domain: "a.example", notes: 90}, %{domain: "e.example", notes: 12}]
      })

      assert {200, [%{"domain" => "e.example", "notes" => 12}]} =
               get("/api/admin/map_peers/candidates", "q=%20exam%20")

      assert_received {:rpc, SukhiFedi.MapPeers, :known_hosts, [[query: "exam", limit: 50]]}
    end
  end

  describe "the bubble" do
    test "servers in it, and candidates not yet in it" do
      answer(%{
        {SukhiFedi.Addons.Moderation, :list_bubble_instances} => [%{domain: "a.example", registered_at: ~U[2026-12-01 00:00:00Z]}],
        {SukhiFedi.Addons.Moderation, :known_domains} => ["a.example", "f.example"]
      })

      assert {200, [%{"domain" => "a.example", "created_at" => "2026-12-01T00:00:00Z"}]} =
               get("/api/admin/bubble_instances")

      assert {200, [%{"domain" => "f.example"}]} = get("/api/admin/bubble_instances/candidates")
      assert_received {:rpc, SukhiFedi.Addons.Moderation, :known_domains, [nil, [limit: 50]]}
    end
  end

  describe "GET /api/admin/today" do
    test "each kind of waiting work, with how many and since when" do
      answer(%{
        {SukhiFedi.Today, :waiting} => [
          %{kind: "join_applications", count: 2, oldest_at: ~U[2026-12-11 09:00:00Z]},
          %{kind: "reports", count: 1, oldest_at: ~U[2026-12-12 10:00:00Z]}
        ]
      })

      assert {200,
              [
                %{"kind" => "join_applications", "count" => 2, "oldest_at" => "2026-12-11T09:00:00Z"},
                %{"kind" => "reports", "count" => 1, "oldest_at" => "2026-12-12T10:00:00Z"}
              ]} = get("/api/admin/today")
    end

    test "the update item carries its state and the waiting version" do
      answer(%{
        {SukhiFedi.Today, :waiting} => [
          %{kind: "update", count: 1, oldest_at: nil, state: "update_available", version: "sha-3f9e0a1"}
        ]
      })

      assert {200,
              [
                %{
                  "kind" => "update",
                  "count" => 1,
                  "oldest_at" => nil,
                  "state" => "update_available",
                  "version" => "sha-3f9e0a1"
                }
              ]} = get("/api/admin/today")
    end

    test "nothing waiting is an empty list" do
      answer(%{{SukhiFedi.Today, :waiting} => []})
      assert {200, []} = get("/api/admin/today")
    end
  end

  describe "GET /api/admin/reach" do
    test "one entry per server, with its times as ISO 8601" do
      answer(%{
        {SukhiFedi.Reach, :unreached} => [
          %{
            host: "slow.example",
            retrying: 3,
            given_up: 1,
            inboxes: 2,
            since: ~U[2026-12-14 09:00:00Z],
            resting_until: ~U[2026-12-16 00:00:00Z],
            last_error: "timeout"
          }
        ]
      })

      assert {200,
              [
                %{
                  "host" => "slow.example",
                  "retrying" => 3,
                  "given_up" => 1,
                  "inboxes" => 2,
                  "since" => "2026-12-14T09:00:00Z",
                  "resting_until" => "2026-12-16T00:00:00Z",
                  "last_error" => "timeout"
                }
              ]} = get("/api/admin/reach")
    end

    test "nothing late is an empty list" do
      answer(%{{SukhiFedi.Reach, :unreached} => []})
      assert {200, []} = get("/api/admin/reach")
    end
  end

  describe "the raw numbers /admin used to be the only place for" do
    test "GET /api/admin/pull_federation is Stats.report over the last day, as is" do
      report = %{
        window_hours: 24,
        derived: %{saved_pct: 90, pulls_ok: 12},
        totals: %{"pull_ok" => %{n: 12, sum_ms: 340, max_ms: 80}},
        gauges: %{advertised: true, capable_peers: 3},
        hourly: [%{hour: "2026-12-14T10:00:00", kinds: %{"pull_ok" => 2}}],
        kinds: ["pull_ok"]
      }

      answer(%{{SukhiFedi.PullFederation.Stats, :report} => report})

      assert {200, body} = get("/api/admin/pull_federation")
      assert body == JSON.decode!(JSON.encode!(report))
      assert_received {:rpc, SukhiFedi.PullFederation.Stats, :report, [24]}
    end

    test "GET /api/admin/wt_relay is the relay's latest snapshot" do
      snap = %{
        received_at: 1_797_200_000,
        conntrack: %{"count" => 40},
        routes: [%{"table" => "wt", "dport" => 443, "pkts" => 10, "pps" => 2.5}]
      }

      answer(%{{SukhiFedi.WtRelayTelemetry, :snapshot} => snap})

      assert {200, %{"received_at" => 1_797_200_000, "routes" => [%{"pps" => 2.5}]}} =
               get("/api/admin/wt_relay")
    end

    test "a relay that never reported keeps the same shape, empty" do
      answer(%{{SukhiFedi.WtRelayTelemetry, :snapshot} => nil})

      assert {200, %{"received_at" => nil, "conntrack" => nil, "routes" => []}} =
               get("/api/admin/wt_relay")
    end

    test "an unreachable gateway is a 503" do
      answer(%{})
      assert {503, %{"error" => _}} = get("/api/admin/pull_federation")
    end
  end

  describe "GET /api/admin/backfill" do
    test "how many in each state, and the accounts not done yet, as they are" do
      at = ~U[2026-12-15 10:00:00Z]

      answer(%{
        {SukhiFedi.Federation.OutboxBackfill, :progress} => %{
          counts: %{done: 40, running: 1, pending: 2, failed: 1, untouched: 3},
          unfinished: [
            %{
              username: "hana",
              domain: "example.org",
              actor_uri: "https://example.org/users/hana",
              state: "failed",
              mirrored: 0,
              attempted_at: at,
              error: "outbox_unreachable"
            },
            %{
              username: "mori",
              domain: "example.net",
              actor_uri: "https://example.net/users/mori",
              state: "untouched",
              mirrored: 0,
              attempted_at: nil,
              error: nil
            }
          ]
        }
      })

      assert {200, body} = get("/api/admin/backfill")
      assert body["counts"] == %{"done" => 40, "running" => 1, "pending" => 2, "failed" => 1, "untouched" => 3}

      assert [
               %{
                 "username" => "hana",
                 "state" => "failed",
                 "attempted_at" => "2026-12-15T10:00:00Z",
                 "error" => "outbox_unreachable"
               },
               %{"username" => "mori", "state" => "untouched", "attempted_at" => nil}
             ] = body["unfinished"]

      assert_received {:rpc, SukhiFedi.Federation.OutboxBackfill, :progress, []}
    end

    test "an unreachable gateway is a 503" do
      answer(%{})
      assert {503, %{"error" => _}} = get("/api/admin/backfill")
    end
  end

  describe "GET /api/admin/pull_peers" do
    test "busiest first, every count present, and a failure only while it is failing" do
      answer(%{
        {SukhiFedi.PullFederation.Stats, :peers} => [
          %{
            host: "a.example",
            capable: true,
            last_at: ~N[2026-12-15 09:30:00],
            counts: %{"notify_sent" => 120, "notify_failed" => 3, "pull_ok" => 40},
            notify: %{failures: 4, last_error: "timeout"},
            pull: %{failures: 0, last_error: nil}
          },
          %{
            host: "b.example",
            capable: false,
            last_at: ~N[2026-12-14 20:00:00],
            counts: %{"stream_served" => 5},
            notify: nil,
            pull: nil
          }
        ]
      })

      assert {200, [a, b]} = get("/api/admin/pull_peers")

      assert %{
               "host" => "a.example",
               "capable" => true,
               "last_at" => "2026-12-15T09:30:00Z",
               "notify" => %{"failures" => 4, "last_error" => "timeout"},
               "pull" => nil
             } = a

      assert a["counts"]["notify_sent"] == 120
      assert a["counts"]["activities_applied"] == 0
      assert %{"host" => "b.example", "capable" => false, "notify" => nil, "pull" => nil} = b
      assert b["counts"]["stream_served"] == 5

      assert_received {:rpc, SukhiFedi.PullFederation.Stats, :peers, [30]}
    end

    test "an unreachable gateway is a 503" do
      answer(%{})
      assert {503, %{"error" => _}} = get("/api/admin/pull_peers")
    end
  end
end
