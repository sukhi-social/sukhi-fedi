# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.AdminWritesTest do
  @moduledoc """
  The admin changes gov makes: mint an invite, follow and leave a relay, put
  a server on the map or in the bubble and take it off. Who may call them is
  the router's (`admin_gate_test.exs`); the audit rows are the gateway
  contexts' (their integration tests). This is what each route asks the
  gateway, with whose id, and what it answers.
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
          scopes: ["admin:read", "admin:write"]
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

  defp call(method, path, opts \\ []) do
    {:ok, resp} =
      Router.handle(%{
        method: method,
        path: path,
        query: Keyword.get(opts, :query, ""),
        body: opts |> Keyword.get(:json, %{}) |> JSON.encode!(),
        headers: [{"authorization", "Bearer t"}, {"content-type", "application/json"}]
      })

    {resp.status, JSON.decode!(resp.body)}
  end

  defp asked(mod, fun) do
    receive do
      {:rpc, ^mod, ^fun, args} -> args
    after
      0 -> flunk("the gateway was not asked #{inspect(mod)}.#{fun}")
    end
  end

  defp not_asked(mod, fun), do: refute_received({:rpc, ^mod, ^fun, _})

  @server %{
    domain: "starry.example",
    software: nil,
    version: nil,
    last_polled_at: nil,
    registered_at: ~U[2026-12-01 00:00:00Z]
  }

  describe "POST /api/admin/invite_codes" do
    test "mints a code issued by the admin calling, in someone else's name when asked" do
      answer(%{
        {SukhiFedi.Accounts, :by_local_username} => %{id: "019a0000-0000-7000-8000-0000000000a2", username: "shiro"},
        {SukhiFedi.InviteCodes, :issue} =>
          {:ok, %{id: "019a0000-0000-7000-8000-0000000000c1", code: "NEW-CODE", max_uses: 3, uses_count: 0}}
      })

      assert {200, %{"code" => "NEW-CODE", "state" => "open", "max_uses" => 3}} =
               call("POST", "/api/admin/invite_codes",
                 json: %{"max_uses" => 3, "on_behalf" => " @Shiro ", "note" => "  for the reading group "}
               )

      assert ["shiro"] = asked(SukhiFedi.Accounts, :by_local_username)
      assert [@admin, opts] = asked(SukhiFedi.InviteCodes, :issue)
      assert opts[:max_uses] == 3
      assert opts[:on_behalf_of_id] == "019a0000-0000-7000-8000-0000000000a2"
      assert opts[:note] == "for the reading group"
      assert opts[:expires_at] == nil
      refute Keyword.has_key?(opts, :on_behalf)
    end

    test "an empty body is a single-use code in the admin's own name" do
      answer(%{{SukhiFedi.InviteCodes, :issue} => {:ok, %{id: "019a0000-0000-7000-8000-0000000000c1", code: "C", max_uses: 1}}})

      assert {200, _} = call("POST", "/api/admin/invite_codes")
      not_asked(SukhiFedi.Accounts, :by_local_username)
      assert [@admin, opts] = asked(SukhiFedi.InviteCodes, :issue)
      assert opts[:max_uses] == 1
      refute Keyword.has_key?(opts, :on_behalf_of_id)
    end

    test "a name that is no local account is refused before anything is minted" do
      answer(%{{SukhiFedi.Accounts, :by_local_username} => nil})

      assert {422, %{"error" => "validation_failed", "details" => %{"on_behalf" => [_]}}} =
               call("POST", "/api/admin/invite_codes", json: %{"on_behalf" => "nobody"})

      not_asked(SukhiFedi.InviteCodes, :issue)
    end

    test "max_uses must be a whole number, 1 or more; expires_at a time to come" do
      for bad <- [0, -2, 1.5, "3"] do
        assert {422, %{"details" => %{"max_uses" => [_]}}} =
                 call("POST", "/api/admin/invite_codes", json: %{"max_uses" => bad})
      end

      past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.to_iso8601()

      for bad <- [past, "tomorrow", 12] do
        assert {422, %{"details" => %{"expires_at" => [_]}}} =
                 call("POST", "/api/admin/invite_codes", json: %{"expires_at" => bad})
      end

      not_asked(SukhiFedi.InviteCodes, :issue)
    end

    test "a future expires_at goes through, to the second" do
      answer(%{{SukhiFedi.InviteCodes, :issue} => {:ok, %{id: "019a0000-0000-7000-8000-0000000000c1", code: "C", max_uses: 1}}})
      later = DateTime.utc_now() |> DateTime.add(86_400, :second)

      assert {200, _} = call("POST", "/api/admin/invite_codes", json: %{"expires_at" => DateTime.to_iso8601(later)})
      assert [@admin, opts] = asked(SukhiFedi.InviteCodes, :issue)
      assert opts[:expires_at] == DateTime.truncate(later, :second)
    end
  end

  describe "relays" do
    test "POST follows the relay as the admin calling" do
      answer(%{
        {SukhiFedi.Relays, :subscribe} =>
          {:ok, %{id: "019a0000-0000-7000-8000-0000000000e1", actor_uri: "https://relay.example/actor", state: "pending"}}
      })

      assert {200, %{"actor_uri" => "https://relay.example/actor"}} =
               call("POST", "/api/admin/relays", json: %{"url" => " https://relay.example/actor "})

      assert ["https://relay.example/actor", %{id: @admin}] = asked(SukhiFedi.Relays, :subscribe)
    end

    test "POST says why a relay could not be followed" do
      for {reason, status, code} <- [
            {:unsafe_url, 422, "unsafe_url"},
            {:unreachable, 422, "relay_unreachable"},
            {:no_inbox, 422, "relay_no_inbox"},
            {:already_subscribed, 409, "already_subscribed"}
          ] do
        answer(%{{SukhiFedi.Relays, :subscribe} => {:error, reason}})

        assert {^status, %{"error" => ^code}} =
                 call("POST", "/api/admin/relays", json: %{"url" => "https://relay.example/actor"})
      end
    end

    test "POST without a url asks nothing" do
      assert {422, %{"details" => %{"url" => _}}} = call("POST", "/api/admin/relays", json: %{"url" => "  "})
      not_asked(SukhiFedi.Relays, :subscribe)
    end

    test "DELETE leaves it, as the admin calling; an unknown one is 404" do
      id = "019a0000-0000-7000-8000-0000000000e1"
      answer(%{{SukhiFedi.Relays, :unsubscribe} => {:ok, %{id: id, actor_uri: "https://relay.example/actor"}}})

      assert {200, %{"actor_uri" => "https://relay.example/actor"}} = call("DELETE", "/api/admin/relays/#{id}")
      assert [^id, @admin] = asked(SukhiFedi.Relays, :unsubscribe)

      answer(%{{SukhiFedi.Relays, :unsubscribe} => {:error, :not_found}})
      assert {404, %{"error" => "relay_not_found"}} = call("DELETE", "/api/admin/relays/#{id}")
    end
  end

  describe "the map" do
    test "POST puts a server on it, as the admin calling" do
      answer(%{{SukhiFedi.MapPeers, :add} => {:ok, @server}})

      assert {200, %{"domain" => "starry.example"}} =
               call("POST", "/api/admin/map_peers", json: %{"domain" => " Starry.Example "})

      assert ["starry.example", @admin] = asked(SukhiFedi.MapPeers, :add)
    end

    test "DELETE ?domain= takes it off; one not on the map is 404; no domain asks nothing" do
      answer(%{{SukhiFedi.MapPeers, :remove} => {:ok, @server}})
      assert {200, %{"domain" => "starry.example"}} = call("DELETE", "/api/admin/map_peers", query: "domain=starry.example")
      assert ["starry.example", @admin] = asked(SukhiFedi.MapPeers, :remove)

      answer(%{{SukhiFedi.MapPeers, :remove} => {:error, :not_found}})
      assert {404, %{"error" => "map_peer_not_found"}} = call("DELETE", "/api/admin/map_peers", query: "domain=x.example")
      assert ["x.example", @admin] = asked(SukhiFedi.MapPeers, :remove)

      assert {422, %{"details" => %{"domain" => _}}} = call("DELETE", "/api/admin/map_peers")
      not_asked(SukhiFedi.MapPeers, :remove)
    end
  end

  describe "the bubble" do
    test "POST brings a server in, DELETE takes it out, each as the admin calling" do
      answer(%{
        {SukhiFedi.Addons.Moderation, :add_bubble_instance} => {:ok, @server},
        {SukhiFedi.Addons.Moderation, :remove_bubble_instance} => {:ok, %{domain: "starry.example"}}
      })

      assert {200, %{"domain" => "starry.example"}} =
               call("POST", "/api/admin/bubble_instances", json: %{"domain" => "starry.example"})

      assert ["starry.example", @admin] = asked(SukhiFedi.Addons.Moderation, :add_bubble_instance)

      assert {200, %{"domain" => "starry.example"}} =
               call("DELETE", "/api/admin/bubble_instances", query: "domain=starry.example")

      assert ["starry.example", @admin] = asked(SukhiFedi.Addons.Moderation, :remove_bubble_instance)
    end

    test "DELETE of one not in the bubble is 404" do
      answer(%{{SukhiFedi.Addons.Moderation, :remove_bubble_instance} => {:error, :not_found}})

      assert {404, %{"error" => "bubble_instance_not_found"}} =
               call("DELETE", "/api/admin/bubble_instances", query: "domain=x.example")
    end
  end
end
