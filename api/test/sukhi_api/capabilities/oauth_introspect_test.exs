# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.OAuthIntrospectTest do
  # The route's part: hand the gateway the credentials and the token, and
  # turn its answer into a status. What is answered is the gateway's.
  use ExUnit.Case, async: false

  alias SukhiApi.Capabilities.OAuth

  defmodule FakeRpc do
    def call(SukhiFedi.OAuth.Introspection, :introspect, ["Basic ok", "t"], _),
      do: {:ok, {:ok, %{"active" => true}}}

    def call(SukhiFedi.OAuth.Introspection, :introspect, ["Basic off", _], _),
      do: {:ok, {:error, :off}}

    def call(SukhiFedi.OAuth.Introspection, :introspect, _, _), do: {:ok, {:error, :unauthorized}}

    def call(SukhiFedi.OAuth.Introspection, :profile, ["Basic ok", "seen"], _),
      do: {:ok, {:ok, %{"username" => "seen"}}}

    def call(SukhiFedi.OAuth.Introspection, :profile, ["Basic ok", _], _), do: {:ok, {:ok, :not_found}}
    def call(SukhiFedi.OAuth.Introspection, :profile, _, _), do: {:ok, {:error, :unauthorized}}

    def call(SukhiFedi.OAuth.Introspection, :devices, ["Basic ok", "seen"], _),
      do: {:ok, {:ok, %{"username" => "seen", "devices" => []}}}

    def call(SukhiFedi.OAuth.Introspection, :devices, ["Basic ok", _], _), do: {:ok, {:ok, :not_found}}
    def call(SukhiFedi.OAuth.Introspection, :devices, _, _), do: {:ok, {:error, :unauthorized}}
  end

  setup do
    previous = Application.get_env(:sukhi_api, :gateway_rpc_impl)
    Application.put_env(:sukhi_api, :gateway_rpc_impl, FakeRpc)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:sukhi_api, :gateway_rpc_impl, previous),
        else: Application.delete_env(:sukhi_api, :gateway_rpc_impl)
    end)
  end

  defp call(authorization) do
    {:ok, response} =
      OAuth.introspect(%{
        headers: [{"Authorization", authorization}],
        body: JSON.encode!(%{"token" => "t"})
      })

    response
  end

  test "the gateway's answer, not to be cached" do
    response = call("Basic ok")
    assert response.status == 200
    assert JSON.decode!(response.body) == %{"active" => true}
    assert {"cache-control", "no-store"} in response.headers
  end

  test "wrong credentials are 401, and no client set is 404" do
    response = call("Basic no")
    assert response.status == 401
    assert {"www-authenticate", "Basic"} in response.headers
    assert call("Basic off").status == 404
  end

  test "a profile, one not found, and a stranger" do
    ask = fn authorization, username ->
      {:ok, response} =
        OAuth.resource_user(%{
          headers: [{"authorization", authorization}],
          path_params: %{"username" => username}
        })

      response
    end

    response = ask.("Basic ok", "seen")
    assert response.status == 200
    assert JSON.decode!(response.body) == %{"username" => "seen"}
    assert {"cache-control", "no-store"} in response.headers

    assert ask.("Basic ok", "nobody").status == 404
    assert ask.("Basic no", "seen").status == 401
  end

  test "an account's devices, one not found, and a stranger" do
    ask = fn authorization, username ->
      {:ok, response} =
        OAuth.resource_devices(%{
          headers: [{"authorization", authorization}],
          path_params: %{"username" => username}
        })

      response
    end

    response = ask.("Basic ok", "seen")
    assert response.status == 200
    assert JSON.decode!(response.body) == %{"username" => "seen", "devices" => []}
    assert {"cache-control", "no-store"} in response.headers

    assert ask.("Basic ok", "nobody").status == 404
    assert ask.("Basic no", "seen").status == 401
  end
end
