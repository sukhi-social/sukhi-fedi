# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.PlugTest do
  use ExUnit.Case, async: false

  import Plug.Test

  alias SukhiFedi.Addon.Registry
  alias SukhiFedi.Matrix
  alias SukhiFedi.Web.Router

  setup do
    {:ok, _} = Application.ensure_all_started(:hammer)
    Code.ensure_loaded(SukhiFedi.Addons.Matrix)

    prev =
      for k <- [:enabled_addons, :disabled_addons, :matrix_configured],
          do: {k, Application.get_env(:sukhi_fedi, k)}

    on_exit(fn ->
      for {k, v} <- prev do
        if v == nil,
          do: Application.delete_env(:sukhi_fedi, k),
          else: Application.put_env(:sukhi_fedi, k, v)
      end
    end)

    Application.put_env(:sukhi_fedi, :enabled_addons, :all)
    Application.put_env(:sukhi_fedi, :disabled_addons, [])
    :ok
  end

  test "an endpoint the server does not implement is 404 M_UNRECOGNIZED" do
    conn = Matrix.Plug.call(conn(:get, "/_matrix/client/versions"), [])

    assert conn.status == 404
    assert ["application/json" <> _] = Plug.Conn.get_resp_header(conn, "content-type")
    assert %{"errcode" => "M_UNRECOGNIZED"} = JSON.decode!(conn.resp_body)
  end

  test "ENABLED_ADDONS=all does not turn the addon on; instance.json does" do
    Application.put_env(:sukhi_fedi, :matrix_configured, false)
    refute Registry.enabled?(:matrix)

    Application.put_env(:sukhi_fedi, :matrix_configured, true)
    assert Registry.enabled?(:matrix)

    Application.put_env(:sukhi_fedi, :disabled_addons, [:matrix])
    refute Registry.enabled?(:matrix)
  end

  test "the router keeps /_matrix shut while the addon is off" do
    Application.put_env(:sukhi_fedi, :matrix_configured, false)
    conn = Router.call(conn(:get, "/_matrix/client/versions"), Router.init([]))

    assert conn.status == 404
    assert conn.resp_body == "not found"
  end

  test "the router hands /_matrix to SukhiFedi.Matrix.Plug while the addon is on" do
    Application.put_env(:sukhi_fedi, :matrix_configured, true)
    conn = Router.call(conn(:get, "/_matrix/federation/v1/version"), Router.init([]))

    assert conn.status == 404
    assert %{"errcode" => "M_UNRECOGNIZED"} = JSON.decode!(conn.resp_body)
  end
end
