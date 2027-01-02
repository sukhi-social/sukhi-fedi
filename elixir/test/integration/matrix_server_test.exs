# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.MatrixServerTest do
  @moduledoc """
  A user's Matrix devices and keys with sukhi-matrix connected
  (`SukhiFedi.MatrixServer`): what it is told of a user's devices, what the
  user's settings show and do, and that it hears of every device signed out,
  however that came about. sukhi-matrix itself is a stub here.

      make test-pgrust ARGS="test/integration/matrix_server_test.exs"
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import ExUnit.CaptureLog
  import Plug.Test

  alias SukhiFedi.{LocalAccounts, OAuth}
  alias SukhiFedi.Matrix.ClientRegistration
  alias SukhiFedi.OAuth.Introspection
  alias SukhiFedi.Schema.OauthApp
  alias SukhiFedi.Web.Auth.MatrixSettingsController

  @api "urn:matrix:client:api:*"
  @device "urn:matrix:client:device:"
  @redirect "io.element.app:/callback"
  @verifier String.duplicate("q1W2e3R4t5", 5)
  @password "long-enough-pass"
  @secret String.duplicate("s", 32)
  @basic "Basic " <> Base.encode64("sukhi-matrix:" <> @secret)

  setup do
    settings = [
      domain: "sukhi.social",
      disabled_addons: [:matrix],
      introspection_client: {"sukhi-matrix", @secret},
      matrix_server_url: "http://sukhi-matrix:4000",
      matrix_server_req_options: [plug: {Req.Test, __MODULE__}]
    ]

    previous = for {key, _} <- settings, do: {key, Application.get_env(:sukhi_fedi, key)}
    for {key, value} <- settings, do: Application.put_env(:sukhi_fedi, key, value)

    on_exit(fn ->
      for {key, value} <- previous do
        if value == nil,
          do: Application.delete_env(:sukhi_fedi, key),
          else: Application.put_env(:sukhi_fedi, key, value)
      end
    end)

    {:ok, registered} =
      ClientRegistration.register(%{
        "client_name" => "Element",
        "client_uri" => "https://element.io",
        "application_type" => "native",
        "redirect_uris" => [@redirect],
        "token_endpoint_auth_method" => "none",
        "grant_types" => ["authorization_code", "refresh_token"],
        "response_types" => ["code"]
      })

    {:ok, account} = LocalAccounts.create_admin("mx_mio", @password)
    {:ok, cookie} = LocalAccounts.create_session(account)
    homeserver(200)

    %{
      app: SukhiFedi.AccountRepo.get_by!(OauthApp, client_id: registered["client_id"]),
      account: account,
      cookie: cookie
    }
  end

  # sukhi-matrix, as its docs/SUKHI_OIDC.md has it; the test hears what it was asked.
  defp homeserver(status, names \\ %{}) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      send(test, {:asked, conn.method, conn.request_path, conn.query_params})

      body =
        case {status, conn.method} do
          {200, "GET"} -> %{"user_id" => "@mx_mio:sukhi.social", "device_names" => names, "reset_until" => nil}
          {200, "POST"} -> %{"reset_until" => 1_800_000_000_000}
          {404, _} -> %{"errcode" => "M_NOT_FOUND"}
          _ -> %{}
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, JSON.encode!(body))
    end)
  end

  defp sign_in!(app, account, device_id) do
    {:ok, %{code: code}} =
      OAuth.create_authorization_code(app, account, %{
        redirect_uri: @redirect,
        scopes: "#{@api} #{@device}#{device_id}",
        code_challenge: :crypto.hash(:sha256, @verifier) |> Base.url_encode64(padding: false),
        code_challenge_method: "S256"
      })

    {:ok, %{access_token: token}} =
      OAuth.exchange_code_for_token(%{
        "client_id" => app.client_id,
        "code" => code,
        "redirect_uri" => @redirect,
        "code_verifier" => @verifier
      })

    token
  end

  defp settings(action, cookie, params \\ %{}, path_params \\ %{}) do
    conn =
      conn(:post, "/", params)
      |> Plug.Conn.put_req_header("cookie", "session_token=" <> cookie)
      |> Map.put(:path_params, path_params)
      |> then(&apply(MatrixSettingsController, action, [&1]))

    {conn.status, JSON.decode!(conn.resp_body)}
  end

  defp gone(device_id), do: "/_sukhi/v1/users/mx_mio/devices/" <> device_id

  defp ids(devices), do: devices |> Enum.map(& &1["device_id"]) |> Enum.sort()

  test "sukhi-matrix is told the devices a user is signed in on, and nobody else is", ctx do
    sign_in!(ctx.app, ctx.account, "PHONEABCDE")
    sign_in!(ctx.app, ctx.account, "LAPTOPABCD")

    # another app's token is no device
    {:ok, %{app: other}} =
      OAuth.register_app(%{"client_name" => "Masto", "redirect_uris" => "https://example.com/cb", "scopes" => "read"})

    {:ok, _} = OAuth.issue_initial_token(other.id, ctx.account.id, "read")

    assert {:ok, %{"username" => "mx_mio", "devices" => devices}} = Introspection.devices(@basic, "mx_mio")
    assert ids(devices) == ["LAPTOPABCD", "PHONEABCDE"]
    assert Enum.all?(devices, &(&1["display_name"] == "Element"))

    assert {:ok, :not_found} = Introspection.devices(@basic, "nobody")
    assert {:error, :unauthorized} = Introspection.devices("Basic bm8=", "mx_mio")
  end

  test "settings show the devices by the names sukhi-matrix keeps", ctx do
    sign_in!(ctx.app, ctx.account, "PHONEABCDE")
    sign_in!(ctx.app, ctx.account, "LAPTOPABCD")
    homeserver(200, %{"LAPTOPABCD" => "Desk", "LONGGONE12" => "Old"})

    assert {200, %{"user_id" => "@mx_mio:sukhi.social", "devices" => devices, "reset_until" => nil}} =
             settings(:state, ctx.cookie)

    sub = ctx.account.id
    assert_received {:asked, "GET", "/_sukhi/v1/users/mx_mio", %{"sub" => ^sub}}

    assert Map.new(devices, &{&1["device_id"], &1["display_name"]}) ==
             %{"PHONEABCDE" => "Element", "LAPTOPABCD" => "Desk"}
  end

  test "a homeserver that does not answer takes away the names, not the list; another's name shows nothing", ctx do
    sign_in!(ctx.app, ctx.account, "PHONEABCDE")

    homeserver(500)

    capture_log(fn ->
      assert {200, %{"devices" => [%{"device_id" => "PHONEABCDE", "display_name" => "Element"}]}} =
               settings(:state, ctx.cookie)
    end)

    homeserver(404)
    assert {404, _} = settings(:state, ctx.cookie)
  end

  test "signing a device out in settings needs the password, and sukhi-matrix hears of that device", ctx do
    laptop = sign_in!(ctx.app, ctx.account, "LAPTOPABCD")
    longer = sign_in!(ctx.app, ctx.account, "LAPTOPABCDEF")
    sign_out = &settings(:sign_out, ctx.cookie, %{"password" => &1}, %{"device_id" => &2})

    assert {403, %{"error" => "reauth"}} = sign_out.("wrong", "LAPTOPABCD")
    assert {404, _} = sign_out.(@password, "NOTMINE123")
    refute_received {:asked, "DELETE", _, _}

    assert {200, %{"ok" => true}} = sign_out.(@password, "LAPTOPABCD")
    path = gone("LAPTOPABCD")
    assert_received {:asked, "DELETE", ^path, _}
    refute_received {:asked, "DELETE", _, _}

    assert {:ok, %{"active" => false}} = Introspection.introspect(@basic, laptop)
    assert {:ok, %{"active" => true}} = Introspection.introspect(@basic, longer)
  end

  test "a homeserver that is down does not keep a device signed in", ctx do
    token = sign_in!(ctx.app, ctx.account, "LAPTOPABCD")
    homeserver(500)

    capture_log(fn ->
      assert {200, _} =
               settings(:sign_out, ctx.cookie, %{"password" => @password}, %{"device_id" => "LAPTOPABCD"})
    end)

    assert {:ok, %{"active" => false}} = Introspection.introspect(@basic, token)
  end

  test "new keys are approved with the password, there", ctx do
    assert {403, %{"error" => "reauth"}} = settings(:reset, ctx.cookie, %{"password" => "nope"})
    refute_received {:asked, "POST", _, _}

    assert {200, %{"reset_until" => 1_800_000_000_000}} = settings(:reset, ctx.cookie, %{"password" => @password})
    assert_received {:asked, "POST", "/_sukhi/v1/users/mx_mio/cross_signing_reset", _}

    homeserver(404)
    assert {409, %{"error" => "no_matrix_account"}} = settings(:reset, ctx.cookie, %{"password" => @password})

    homeserver(500)

    capture_log(fn ->
      assert {503, %{"error" => "matrix_unavailable"}} = settings(:reset, ctx.cookie, %{"password" => @password})
    end)
  end

  test "a client that signs itself out (/oauth/revoke)", ctx do
    token = sign_in!(ctx.app, ctx.account, "PHONEABCDE")
    :ok = OAuth.revoke_token(%{"client_id" => ctx.app.client_id, "token" => token})

    path = gone("PHONEABCDE")
    assert_received {:asked, "DELETE", ^path, _}
  end

  test "a device with another live sign-in is not gone", ctx do
    first = sign_in!(ctx.app, ctx.account, "PHONEABCDE")
    second = sign_in!(ctx.app, ctx.account, "PHONEABCDE")

    :ok = OAuth.revoke_token(%{"client_id" => ctx.app.client_id, "token" => first})
    assert {:ok, %{"active" => false}} = Introspection.introspect(@basic, first)
    assert {:ok, %{"active" => true}} = Introspection.introspect(@basic, second)
    refute_received {:asked, "DELETE", _, _}
  end

  test "a changed password signs every device out", ctx do
    sign_in!(ctx.app, ctx.account, "PHONEABCDE")
    sign_in!(ctx.app, ctx.account, "LAPTOPABCD")

    assert {:ok, _} = LocalAccounts.change_password(ctx.account, @password, "another-long-pass")

    for path <- [gone("PHONEABCDE"), gone("LAPTOPABCD")], do: assert_received({:asked, "DELETE", ^path, _})
    assert {:ok, %{"devices" => []}} = Introspection.devices(@basic, "mx_mio")
  end

  test "with no homeserver connected, a revoked token is only revoked", ctx do
    token = sign_in!(ctx.app, ctx.account, "PHONEABCDE")
    Application.delete_env(:sukhi_fedi, :matrix_server_url)

    :ok = OAuth.revoke_token(%{"client_id" => ctx.app.client_id, "token" => token})
    refute_received {:asked, _, _, _}
    assert {:ok, %{"active" => false}} = Introspection.introspect(@basic, token)
  end
end
