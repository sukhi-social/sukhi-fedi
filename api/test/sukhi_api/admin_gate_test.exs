# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.AdminGateTest do
  @moduledoc """
  The router is the one place that asks "is this an admin?"
  (`SukhiApi.AdminAuth`). These tests walk every registered route, so a
  new admin route is covered the day it is written, and a handler can
  no longer forget the check.
  """

  use ExUnit.Case, async: false

  alias SukhiApi.{AdminAuth, Registry, Router, TokenCache}

  @every_scope ~w(read write push follow admin:read admin:write)
  @param "019a0000-0000-7000-8000-0000000000aa"

  defmodule FakeRpc do
    # Every call is reported to the test process (the router runs in it),
    # so a test can say "the gateway was never asked anything else".
    def call(mod, fun, args), do: call(mod, fun, args, 5_000)

    def call(SukhiFedi.OAuth, :verify_bearer, [token], _timeout) do
      send(self(), {:rpc, SukhiFedi.OAuth, :verify_bearer})

      case Map.fetch(Application.get_env(:sukhi_api, :fake_rpc, %{}), token) do
        {:ok, canned} -> {:ok, canned}
        :error -> {:error, :not_connected}
      end
    end

    def call(SukhiFedi.Accounts, :get_account_by_session_token, [token], _timeout) do
      send(self(), {:rpc, SukhiFedi.Accounts, :get_account_by_session_token})

      case Map.fetch(Application.get_env(:sukhi_api, :fake_sessions, %{}), token) do
        {:ok, account} -> {:ok, account}
        :error -> {:error, :not_connected}
      end
    end

    def call(mod, fun, _args, _timeout) do
      send(self(), {:rpc, mod, fun})
      {:error, :not_connected}
    end
  end

  setup do
    keys = [:gateway_rpc_impl, :enabled_addons, :fake_rpc, :fake_sessions, :token_cache]
    prev = Map.new(keys, &{&1, Application.get_env(:sukhi_api, &1)})

    Application.put_env(:sukhi_api, :gateway_rpc_impl, FakeRpc)
    Application.put_env(:sukhi_api, :enabled_addons, :all)

    Application.put_env(:sukhi_api, :fake_rpc, %{
      "member" => {:ok, ctx(false)},
      "admin" => {:ok, ctx(true)}
    })

    Application.put_env(:sukhi_api, :fake_sessions, %{
      "member-cookie" => account(false),
      "admin-cookie" => account(true)
    })

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> Application.delete_env(:sukhi_api, k)
        {k, v} -> Application.put_env(:sukhi_api, k, v)
      end)
    end)

    :ok
  end

  defp account(admin?), do: %{id: 9, username: "kuro", is_admin: admin?}
  defp ctx(admin?), do: %{account: account(admin?), app: %{id: 1, name: "gov"}, scopes: @every_scope}

  defp admin_routes do
    Registry.routes()
    |> Enum.map(&normalize/1)
    |> Enum.filter(fn {_m, _p, _h, opts} -> AdminAuth.admin_only?(opts) end)
  end

  defp concrete(path) do
    path
    |> String.split("/")
    |> Enum.map_join("/", fn
      ":" <> _ -> @param
      seg -> seg
    end)
  end

  defp call(method, path, headers) do
    {:ok, resp} =
      Router.handle(%{
        method: method |> to_string() |> String.upcase(),
        path: path,
        headers: headers,
        body: "{}"
      })

    {resp.status, JSON.decode!(resp.body)}
  end

  defp gateway_asked do
    receive do
      {:rpc, mod, fun} -> [{mod, fun} | gateway_asked()]
    after
      0 -> []
    end
  end

  describe "which routes are admin-only" do
    test "an admin scope makes a route admin-only, an ordinary one does not" do
      assert AdminAuth.admin_only?(scope: "admin:read")
      assert AdminAuth.admin_only?(scope: "admin:write")
      assert AdminAuth.admin_only?(scope: "admin")
      assert AdminAuth.admin_only?(scope: "read admin:read")
      assert AdminAuth.admin_only?(scope: "write:statuses", admin: true)

      refute AdminAuth.admin_only?(scope: "read")
      refute AdminAuth.admin_only?(scope: "write:statuses")
      refute AdminAuth.admin_only?(scope: "administrator")
      refute AdminAuth.admin_only?([])
    end

    test "every /api/admin and /api/v1/admin route is admin-only" do
      loose =
        for {m, p, _h, opts} <- Enum.map(Registry.routes(), &normalize/1),
            String.starts_with?(p, "/api/admin/") or String.starts_with?(p, "/api/v1/admin/"),
            not AdminAuth.admin_only?(opts),
            do: {m, p}

      assert loose == []
    end

    test "the admin routes we know of are all there" do
      paths = MapSet.new(admin_routes(), fn {m, p, _, _} -> {m, p} end)

      for known <- [
            {:get, "/api/admin/accounts"},
            {:post, "/api/admin/domain_blocks"},
            {:get, "/api/admin/join_applications"},
            {:get, "/api/admin/delivery_suspensions"},
            {:post, "/api/admin/emojis"},
            {:get, "/api/v1/admin/feedback"},
            {:get, "/api/admin/feedback"},
            {:post, "/api/v1/deco"},
            {:post, "/api/v1/sukhi/bots"}
          ] do
        assert known in paths, "#{inspect(known)} is not admin-only"
      end
    end
  end

  describe "the gate, on every admin-only route" do
    test "an account that is not an admin, holding every scope → 403 admin_required, nothing else asked" do
      routes = admin_routes()
      assert routes != []

      for {m, p, _h, _opts} <- routes do
        path = concrete(p)
        result = call(m, path, [{"authorization", "Bearer member"}])

        assert result == {403, %{"error" => "admin_required"}},
               "#{m} #{path} answered #{inspect(result)}"

        assert gateway_asked() == [{SukhiFedi.OAuth, :verify_bearer}],
               "#{m} #{path} asked the gateway for more than the token"
      end
    end

    test "an admin gets past the gate on every one" do
      for {m, p, _h, _opts} <- admin_routes() do
        path = concrete(p)
        {_status, body} = call(m, path, [{"authorization", "Bearer admin"}])
        _ = gateway_asked()

        refute match?(%{"error" => "admin_required"}, body),
               "#{m} #{path} refused an admin"
      end
    end

    test "the scope check still comes first: no admin scope → insufficient_scope" do
      Application.put_env(:sukhi_api, :fake_rpc, %{
        "plain" => {:ok, %{ctx(true) | scopes: ~w(read write)}}
      })

      assert {403, %{"error" => "insufficient_scope"}} =
               call(:get, "/api/admin/accounts", [{"authorization", "Bearer plain"}])
    end
  end

  describe "admin: true routes on the site's cookie" do
    @same_site {"x-requested-with", "natadeco"}

    test "a member making a board → 403 admin_required, nothing else asked" do
      headers = [{"cookie", "session_token=member-cookie"}, @same_site]

      assert {403, %{"error" => "admin_required"}} = call(:post, "/api/v1/deco", headers)
      assert gateway_asked() == [{SukhiFedi.Accounts, :get_account_by_session_token}]
    end

    test "an admin making a board gets through to the gateway" do
      headers = [{"cookie", "session_token=admin-cookie"}, @same_site]

      {_status, body} = call(:post, "/api/v1/deco", headers)
      refute match?(%{"error" => "admin_required"}, body)
      assert {SukhiFedi.Addons.Deco, :create_deco} in gateway_asked()
    end
  end

  describe "an admin demoted while their token is cached" do
    # The cache is on here (it is off in other tests), so the second
    # request would be answered from it if the gate trusted it. Tests
    # run with --no-start, so the table's owner is started here.
    setup do
      start_supervised!(TokenCache)
      Application.put_env(:sukhi_api, :token_cache, true)
      :ok
    end

    test "a bearer: the very next admin request is refused" do
      token = "warm-#{System.unique_integer([:positive])}"
      Application.put_env(:sukhi_api, :fake_rpc, %{token => {:ok, ctx(true)}})

      {_status, body} = call(:get, "/api/admin/accounts", [{"authorization", "Bearer #{token}"}])
      refute match?(%{"error" => "admin_required"}, body)
      _ = gateway_asked()

      Application.put_env(:sukhi_api, :fake_rpc, %{token => {:ok, ctx(false)}})

      # The cache still says admin, without asking the gateway …
      assert {:ok, %{account: %{is_admin: true}}} = TokenCache.verify(token)
      assert gateway_asked() == []

      # … but the gate asks afresh.
      assert {403, %{"error" => "admin_required"}} =
               call(:get, "/api/admin/accounts", [{"authorization", "Bearer #{token}"}])

      assert gateway_asked() == [{SukhiFedi.OAuth, :verify_bearer}]
    end

    test "the site's cookie: the very next admin-only request is refused" do
      cookie = "warm-cookie-#{System.unique_integer([:positive])}"
      headers = [{"cookie", "session_token=#{cookie}"}, {"x-requested-with", "natadeco"}]
      Application.put_env(:sukhi_api, :fake_sessions, %{cookie => account(true)})

      {_status, body} = call(:post, "/api/v1/deco", headers)
      refute match?(%{"error" => "admin_required"}, body)
      _ = gateway_asked()

      Application.put_env(:sukhi_api, :fake_sessions, %{cookie => account(false)})
      assert {:ok, %{is_admin: true}} = TokenCache.session(cookie)

      assert {403, %{"error" => "admin_required"}} = call(:post, "/api/v1/deco", headers)
      assert gateway_asked() == [{SukhiFedi.Accounts, :get_account_by_session_token}]
    end
  end

  defp normalize({m, p, h}), do: {m, p, h, []}
  defp normalize({_, _, _, _} = route), do: route
end
