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
    conn = Matrix.Plug.call(conn(:get, "/_matrix/client/v3/voip/turnServer"), [])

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

    assert conn.status == 200
    assert %{"versions" => [_ | _]} = JSON.decode!(conn.resp_body)

    conn = Router.call(conn(:get, "/_matrix/client/v3/voip/turnServer"), Router.init([]))
    assert conn.status == 404
    assert %{"errcode" => "M_UNRECOGNIZED"} = JSON.decode!(conn.resp_body)
  end

  test "the router passes a JSON body through to client registration" do
    Application.put_env(:sukhi_fedi, :matrix_configured, true)

    conn =
      conn(:post, "/_matrix/client/unstable/social.sukhi/oauth/register", JSON.encode!(%{"client_uri" => "http://x"}))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Router.call(Router.init([]))

    assert conn.status == 400
    assert %{"error" => "invalid_client_metadata"} = JSON.decode!(conn.resp_body)
  end

  test "the router leaves a Matrix upload's body unread, whatever its type" do
    Application.put_env(:sukhi_fedi, :matrix_configured, true)

    conn =
      conn(:post, "/_matrix/media/v3/upload?filename=cat.png", <<137, 80, 78, 71>>)
      |> Plug.Conn.put_req_header("content-type", "image/png")
      |> Router.call(Router.init([]))

    # past the body parser (which would have said 415), to the sign-in check
    assert conn.status == 401
    assert %{"errcode" => "M_MISSING_TOKEN"} = JSON.decode!(conn.resp_body)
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

  test "versions are served to anyone" do
    conn = get("/_matrix/client/versions")

    assert conn.status == 200
    assert %{"versions" => versions} = json!(conn)
    assert "v1.15" in versions
  end

  test "auth_metadata tells a client where to sign in and register" do
    conn = get("/_matrix/client/v1/auth_metadata")

    assert conn.status == 200
    meta = json!(conn)
    assert meta["issuer"] == "https://sukhi.social/"
    assert meta["registration_endpoint"] ==
             "https://sukhi.social/oauth/register"
  end

  test "the old login says there is no flow to use" do
    assert json!(get("/_matrix/client/v3/login")) == %{"flows" => []}
  end

  test "registration takes POST only, and refuses bad metadata with 400" do
    assert Matrix.Plug.call(conn(:get, "/_matrix/client/unstable/social.sukhi/oauth/register"), []).status == 405
    assert Matrix.Plug.call(conn(:get, "/oauth/register"), []).status == 405

    conn =
      conn(:post, "/_matrix/client/unstable/social.sukhi/oauth/register", "")
      |> Map.put(:body_params, %{"client_uri" => "https://sukhi.social/x"})
      |> Matrix.Plug.call([])

    assert conn.status == 400

    assert json!(conn) == %{
             "error" => "invalid_client_metadata",
             "error_description" => "client_uri may not be on this server"
           }
  end

  test "an endpoint that needs a user is 401 M_MISSING_TOKEN without one" do
    for {method, path} <- [
          {:get, "/_matrix/client/v3/account/whoami"},
          {:get, "/_matrix/client/v3/sync"},
          {:post, "/_matrix/client/v3/createRoom"},
          {:put, "/_matrix/client/v3/rooms/%21abc%3Asukhi.social/send/m.room.message/t1"},
          {:get, "/_matrix/client/v3/rooms/%21abc%3Asukhi.social/state/m.room.name"},
          {:put, "/_matrix/client/v3/rooms/%21abc%3Asukhi.social/state/m.room.name/"},
          {:get, "/_matrix/client/v3/user/%40alice%3Asukhi.social/account_data/m.direct"},
          {:put, "/_matrix/client/v3/user/%40alice%3Asukhi.social/rooms/%21abc%3Asukhi.social/account_data/m.tag"},
          {:get, "/_matrix/client/v3/pushrules/"},
          {:get, "/_matrix/client/v3/pushrules/global/"},
          {:put, "/_matrix/client/v3/pushrules/global/content/cake"},
          {:delete, "/_matrix/client/v3/pushrules/global/content/cake"},
          {:put, "/_matrix/client/v3/pushrules/global/override/.m.rule.master/enabled"},
          {:get, "/_matrix/client/v3/profile/%40alice%3Asukhi.social"},
          {:get, "/_matrix/client/v3/profile/%40alice%3Asukhi.social/displayname"},
          {:put, "/_matrix/client/v3/profile/%40alice%3Asukhi.social/displayname"},
          {:post, "/_matrix/media/v3/upload"},
          {:get, "/_matrix/client/v1/media/config"},
          {:get, "/_matrix/client/v1/media/download/sukhi.social/abc"},
          {:get, "/_matrix/client/v1/media/download/sukhi.social/abc/cat.png"},
          {:get, "/_matrix/client/v1/media/thumbnail/sukhi.social/abc"},
          {:post, "/_matrix/client/v3/keys/upload"},
          {:post, "/_matrix/client/v3/keys/query"},
          {:post, "/_matrix/client/v3/keys/claim"},
          {:get, "/_matrix/client/v3/keys/changes"},
          {:post, "/_matrix/client/v3/keys/device_signing/upload"},
          {:post, "/_matrix/client/v3/keys/signatures/upload"},
          {:put, "/_matrix/client/v3/sendToDevice/m.room_key_request/t1"},
          {:put, "/_matrix/client/v3/rooms/!r:sukhi.social/typing/@a:sukhi.social"},
          {:post, "/_matrix/client/v3/rooms/!r:sukhi.social/receipt/m.read/$e"},
          {:post, "/_matrix/client/v3/rooms/!r:sukhi.social/read_markers"},
          {:get, "/_matrix/client/v3/devices"},
          {:put, "/_matrix/client/v3/devices/PHONE"},
          {:delete, "/_matrix/client/v3/devices/PHONE"},
          {:post, "/_matrix/client/v3/delete_devices"},
          {:get, "/_matrix/client/v3/directory/room/%23tea:sukhi.social"},
          {:put, "/_matrix/client/v3/directory/list/room/!r:sukhi.social"},
          {:get, "/_matrix/client/v3/publicRooms"},
          {:get, "/_matrix/client/v3/rooms/!r:sukhi.social/aliases"}
        ] do
      conn = Matrix.Plug.call(conn(method, path), [])
      assert conn.status == 401, "#{method} #{path}"
      assert %{"errcode" => "M_MISSING_TOKEN"} = json!(conn)
    end
  end

  test "a known client path with the wrong method is 405, before any token is asked for" do
    conn = Matrix.Plug.call(conn(:post, "/_matrix/client/v3/sync"), [])
    assert conn.status == 405

    conn = Matrix.Plug.call(conn(:delete, "/_matrix/client/v3/rooms/%21abc%3Asukhi.social/state/m.room.name"), [])
    assert conn.status == 405
  end
end
