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
      for k <- [:enabled_addons, :disabled_addons, :matrix_configured, :domain],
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
    Application.put_env(:sukhi_fedi, :domain, "sukhi.social")
    :ok
  end

  defp get(path), do: Matrix.Plug.call(conn(:get, path), [])

  defp json!(conn) do
    assert ["application/json" <> _] = Plug.Conn.get_resp_header(conn, "content-type")
    JSON.decode!(conn.resp_body)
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
    conn = Router.call(conn(:get, "/_matrix/client/versions"), Router.init([]))

    assert conn.status == 404
    assert %{"errcode" => "M_UNRECOGNIZED"} = JSON.decode!(conn.resp_body)
  end

  test "the router keeps /.well-known/matrix shut while the addon is off, and opens it when on" do
    Application.put_env(:sukhi_fedi, :matrix_configured, false)
    conn = Router.call(conn(:get, "/.well-known/matrix/server"), Router.init([]))
    assert conn.status == 404
    assert conn.resp_body == "not found"

    Application.put_env(:sukhi_fedi, :matrix_configured, true)
    conn = Router.call(conn(:get, "/.well-known/matrix/server"), Router.init([]))
    assert conn.status == 200
    assert %{"m.server" => "sukhi.social:443"} = JSON.decode!(conn.resp_body)
  end

  test "federation version names the software and its version" do
    conn = get("/_matrix/federation/v1/version")

    assert conn.status == 200
    assert %{"server" => %{"name" => "sukhi-fedi", "version" => version}} = json!(conn)
    assert version == SukhiFedi.Web.NodeinfoController.software_version()
  end

  test "well-known server sends other servers to the server name on 443" do
    conn = get("/.well-known/matrix/server")

    assert conn.status == 200
    assert json!(conn) == %{"m.server" => "sukhi.social:443"}
  end

  test "a server name with a port is sent as it is" do
    Application.put_env(:sukhi_fedi, :domain, "localhost:4000")

    assert json!(get("/.well-known/matrix/server")) == %{"m.server" => "localhost:4000"}
  end

  test "well-known client gives the homeserver URL, readable from another origin" do
    conn = get("/.well-known/matrix/client")

    assert conn.status == 200
    assert json!(conn) == %{"m.homeserver" => %{"base_url" => "https://sukhi.social"}}
    assert Plug.Conn.get_resp_header(conn, "access-control-allow-origin") == ["*"]
  end

  test "a known path with another method is 405 M_UNRECOGNIZED" do
    conn = Matrix.Plug.call(conn(:post, "/_matrix/federation/v1/version"), [])

    assert conn.status == 405
    assert %{"errcode" => "M_UNRECOGNIZED"} = json!(conn)
  end

  test "an unknown well-known file is 404 M_UNRECOGNIZED" do
    assert get("/.well-known/matrix/support").status == 404
  end
end
