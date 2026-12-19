# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.MastodonModerationTest do
  @moduledoc """
  `/api/v1/domain_blocks` is the viewer's own list. These tests pin that the user routes only
  reach the per-user functions, never the server-wide instance blocks an admin sets.
  """
  use ExUnit.Case, async: false

  alias SukhiApi.Router

  defmodule FakeRpc do
    def call(mod, fun, args), do: call(mod, fun, args, 5_000)

    def call(SukhiFedi.Addons.Moderation, fun, args, _t) do
      send(self(), {:moderation_rpc, fun, args})
      lookup(:fake_moderation, fun, args)
    end

    def call(SukhiFedi.OAuth, fun, args, _t), do: lookup(:fake_oauth, fun, args)
    def call(_, _, _, _), do: {:error, :not_connected}

    defp lookup(env_key, fun, args) do
      table = Application.get_env(:sukhi_api, env_key, %{})

      case Map.get(table, {fun, args}, :not_configured) do
        :not_configured ->
          case Map.get(table, fun, :not_configured) do
            :not_configured -> {:error, :not_connected}
            v -> {:ok, v}
          end

        v ->
          {:ok, v}
      end
    end
  end

  setup do
    prev = %{
      rpc: Application.get_env(:sukhi_api, :gateway_rpc_impl),
      addons: Application.get_env(:sukhi_api, :enabled_addons),
      moderation: Application.get_env(:sukhi_api, :fake_moderation),
      oauth: Application.get_env(:sukhi_api, :fake_oauth)
    }

    Application.put_env(:sukhi_api, :gateway_rpc_impl, FakeRpc)
    Application.put_env(:sukhi_api, :enabled_addons, :all)
    Application.put_env(:sukhi_api, :fake_moderation, %{})

    on_exit(fn ->
      restore(:gateway_rpc_impl, prev.rpc)
      restore(:enabled_addons, prev.addons)
      restore(:fake_moderation, prev.moderation)
      restore(:fake_oauth, prev.oauth)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:sukhi_api, key)
  defp restore(key, v), do: Application.put_env(:sukhi_api, key, v)

  @me "019a0000-0000-7000-8000-000000000001"

  defp request(method, extra) do
    Application.put_env(:sukhi_api, :fake_oauth, %{
      verify_bearer:
        {:ok,
         %{
           account: %{id: @me, username: "me", is_admin: false},
           app: %{id: 1, name: "x"},
           scopes: ["follow"]
         }}
    })

    Map.merge(
      %{
        method: method,
        path: "/api/v1/domain_blocks",
        headers: [{"authorization", "Bearer t"}, {"content-type", "application/json"}],
        body: ""
      },
      extra
    )
  end

  defp refute_instance_block_calls do
    refute_received {:moderation_rpc, :block_instance, _}
    refute_received {:moderation_rpc, :unblock_instance, _}
    refute_received {:moderation_rpc, :list_instance_blocks, _}
  end

  test "POST blocks the host for this viewer only" do
    Application.put_env(:sukhi_api, :fake_moderation, %{block_domain: {:ok, %{}}})

    {:ok, resp} =
      Router.handle(request("POST", %{body: JSON.encode!(%{"domain" => "evil.example"})}))

    assert resp.status == 200
    assert_received {:moderation_rpc, :block_domain, [@me, "evil.example"]}
    refute_instance_block_calls()
  end

  test "DELETE lifts only this viewer's block, domain from the query" do
    Application.put_env(:sukhi_api, :fake_moderation, %{unblock_domain: {:ok, 1}})

    {:ok, resp} = Router.handle(request("DELETE", %{query: "domain=evil.example"}))

    assert resp.status == 200
    assert_received {:moderation_rpc, :unblock_domain, [@me, "evil.example"]}
    refute_instance_block_calls()
  end

  test "GET lists this viewer's own domains, not the admin's list" do
    Application.put_env(:sukhi_api, :fake_moderation, %{list_domain_blocks: ["evil.example"]})

    {:ok, resp} = Router.handle(request("GET", %{}))

    assert resp.status == 200
    assert JSON.decode!(resp.body) == ["evil.example"]
    assert_received {:moderation_rpc, :list_domain_blocks, [@me]}
    refute_instance_block_calls()
  end

  test "missing domain → 422" do
    {:ok, resp} = Router.handle(request("POST", %{body: "{}"}))
    assert resp.status == 422
    refute_instance_block_calls()
  end
end
