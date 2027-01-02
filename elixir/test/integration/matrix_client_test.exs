# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.MatrixClientTest do
  @moduledoc """
  A Matrix client signing in to sukhi: it registers itself
  (`SukhiFedi.Matrix.ClientRegistration`), gets a token from sukhi's own
  OAuth, and is let in, or not, at the one check
  (`SukhiFedi.Matrix.Client.Auth`, through `SukhiFedi.Matrix.Plug`).

      make test-pgrust ARGS="test/integration/matrix_client_test.exs"
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import Plug.Test

  alias SukhiFedi.{LocalAccounts, Matrix, OAuth}
  alias SukhiFedi.Web.Auth.MatrixSettingsController
  alias SukhiFedi.Matrix.ClientRegistration
  alias SukhiFedi.Schema.{Account, OauthApp}

  @api "urn:matrix:client:api:*"
  @device "urn:matrix:client:device:PHONEABCDE"
  @redirect "io.element.app:/callback"
  @verifier String.duplicate("q1W2e3R4t5", 5)

  # The homeserver is the addon's here (`SukhiFedi.MatrixAccount.where/0`).
  setup do
    settings = [domain: "sukhi.social", enabled_addons: :all, disabled_addons: [], matrix_configured: true]
    previous = for {key, _} <- settings, do: {key, Application.get_env(:sukhi_fedi, key)}
    for {key, value} <- settings, do: Application.put_env(:sukhi_fedi, key, value)

    on_exit(fn ->
      for {key, value} <- previous do
        if value == nil,
          do: Application.delete_env(:sukhi_fedi, key),
          else: Application.put_env(:sukhi_fedi, key, value)
      end
    end)
  end

  defp element do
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

    {registered, SukhiFedi.AccountRepo.get_by!(OauthApp, client_id: registered["client_id"])}
  end

  defp account!(username, extra \\ %{}) do
    %Account{username: username, display_name: username, summary: "test"}
    |> Map.merge(extra)
    |> insert_account!()
  end

  defp token!(app, account, scopes) do
    {:ok, %{code: code}} =
      OAuth.create_authorization_code(app, account, %{
        redirect_uri: @redirect,
        scopes: scopes,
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

  defp whoami(token) do
    conn = conn(:get, "/_matrix/client/v3/account/whoami")
    conn = if token, do: Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> token), else: conn
    conn = Matrix.Plug.call(conn, [])
    {conn.status, JSON.decode!(conn.resp_body)}
  end

  test "a client registers itself, public, with the Matrix API as its ceiling" do
    {registered, app} = element()

    assert registered["token_endpoint_auth_method"] == "none"
    assert registered["redirect_uris"] == [@redirect]
    assert registered["client_name"] == "Element"
    assert app.public_client
    assert app.scopes == @api
    assert app.redirect_uri == @redirect
  end

  test "a token for the Matrix API and one device lets its user in" do
    {_, app} = element()
    token = token!(app, account!("mx_alice"), "#{@api} #{@device}")

    assert {200, %{"user_id" => "@mx_alice:sukhi.social", "device_id" => "PHONEABCDE"}} = whoami(token)
  end

  test "no token, an unknown one, or one granted for something else is turned away" do
    {_, app} = element()
    account = account!("mx_bob")

    assert {401, %{"errcode" => "M_MISSING_TOKEN"}} = whoami(nil)
    assert {401, %{"errcode" => "M_UNKNOWN_TOKEN"}} = whoami("not-a-token")

    # the Matrix API, but no device
    assert {403, %{"errcode" => "M_FORBIDDEN"}} = whoami(token!(app, account, @api))

    # a Mastodon token of the same person: they consented to something else
    {:ok, %{app: mastodon, client_secret: secret}} =
      OAuth.register_app(%{"client_name" => "Masto", "redirect_uris" => @redirect, "scopes" => "read write"})

    {:ok, %{code: code}} = OAuth.create_authorization_code(mastodon, account, %{redirect_uri: @redirect, scopes: "read"})

    {:ok, %{access_token: masto_token}} =
      OAuth.exchange_code_for_token(%{
        "client_id" => mastodon.client_id,
        "client_secret" => secret,
        "code" => code,
        "redirect_uri" => @redirect
      })

    assert {403, %{"errcode" => "M_FORBIDDEN"}} = whoami(masto_token)
  end

  test "a revoked token is unknown; a suspended account is told so" do
    {_, app} = element()

    token = token!(app, account!("mx_carol"), "#{@api} #{@device}")
    :ok = OAuth.revoke_token(%{"client_id" => app.client_id, "token" => token})
    assert {401, %{"errcode" => "M_UNKNOWN_TOKEN"}} = whoami(token)

    suspended = account!("mx_dave", %{suspended_at: DateTime.utc_now() |> DateTime.truncate(:second)})
    token = token!(app, suspended, "#{@api} #{@device}")
    assert {403, %{"errcode" => "M_USER_SUSPENDED"}} = whoami(token)
  end

  defp call(method, path, token, params \\ nil) do
    conn = if params, do: conn(method, path, params), else: conn(method, path)
    conn = conn |> Plug.Conn.put_req_header("authorization", "Bearer " <> token) |> Matrix.Plug.call([])
    {conn.status, JSON.decode!(conn.resp_body)}
  end

  test "a user's devices are their sign-ins, named by their app until they name them" do
    {_, app} = element()
    account = account!("mx_erin")
    phone = token!(app, account, "#{@api} #{@device}")
    laptop = token!(app, account, "#{@api} urn:matrix:client:device:LAPTOPABCD")
    # another person's device is not listed
    _ = token!(app, account!("mx_frank"), "#{@api} urn:matrix:client:device:FRANKPHONE")

    assert {200, %{"devices" => devices}} = call(:get, "/_matrix/client/v3/devices", phone)
    assert Enum.map(devices, & &1["device_id"]) |> Enum.sort() == ["LAPTOPABCD", "PHONEABCDE"]
    assert Enum.all?(devices, &(&1["display_name"] == "Element"))
    # the phone's token has just been used
    assert %{"last_seen_ts" => seen} = Enum.find(devices, &(&1["device_id"] == "PHONEABCDE"))
    assert is_integer(seen)

    assert {200, %{}} = call(:put, "/_matrix/client/v3/devices/LAPTOPABCD", phone, %{"display_name" => "Laptop"})
    assert {200, %{"display_name" => "Laptop"}} = call(:get, "/_matrix/client/v3/devices/LAPTOPABCD", laptop)

    assert {404, %{"errcode" => "M_NOT_FOUND"}} = call(:get, "/_matrix/client/v3/devices/FRANKPHONE", phone)
    assert {404, %{"errcode" => "M_NOT_FOUND"}} = call(:put, "/_matrix/client/v3/devices/FRANKPHONE", phone, %{"display_name" => "x"})

    # a token that ran out or was revoked is gone from the list
    :ok = OAuth.revoke_token(%{"client_id" => app.client_id, "token" => laptop})
    assert {200, %{"devices" => [%{"device_id" => "PHONEABCDE"}]}} = call(:get, "/_matrix/client/v3/devices", phone)
  end

  # The account page, as the browser reaches it: the session cookie, and
  # the password again where it is asked for.
  defp settings(action, token, params \\ %{}, path_params \\ %{}) do
    conn =
      conn(:post, "/", params)
      |> Plug.Conn.put_req_header("cookie", "session_token=" <> token)
      |> Map.put(:path_params, path_params)
      |> then(&apply(MatrixSettingsController, action, [&1]))

    {conn.status, JSON.decode!(conn.resp_body)}
  end

  test "a client is sent to settings to sign a device out; there, with the password, it is" do
    # signing out rings those who share a room; the addon's processes, if this run has not started them
    for child <- Matrix.Room.children(), do: start_supervised(child)
    {_, app} = element()
    {:ok, account} = LocalAccounts.create_admin("mx_gina", "long-enough-pass")
    {:ok, cookie} = LocalAccounts.create_session(account)
    phone = token!(app, account, "#{@api} #{@device}")
    laptop = token!(app, account, "#{@api} urn:matrix:client:device:LAPTOPABCD")
    # a device ID that starts like the laptop's is another device
    longer = token!(app, account, "#{@api} urn:matrix:client:device:LAPTOPABCDEF")

    assert {401, %{"flows" => flows, "params" => %{"m.oauth" => %{"url" => url}}}} =
             call(:delete, "/_matrix/client/v3/devices/LAPTOPABCD", phone)

    assert %{"stages" => ["m.oauth"]} in flows
    assert url == "https://sukhi.social/settings/matrix?action=org.matrix.device_delete&device_id=LAPTOPABCD"

    assert {401, _} = call(:post, "/_matrix/client/v3/delete_devices", phone, %{"devices" => ["LAPTOPABCD"]})
    assert {400, _} = call(:post, "/_matrix/client/v3/delete_devices", phone, %{"devices" => "LAPTOPABCD"})

    assert {200, %{"user_id" => "@mx_gina:sukhi.social", "devices" => devices, "reset_until" => nil}} =
             settings(:state, cookie)

    assert Enum.map(devices, & &1["device_id"]) |> Enum.sort() == ["LAPTOPABCD", "LAPTOPABCDEF", "PHONEABCDE"]

    # without the password, or for a device that is not theirs: no
    assert {403, %{"error" => "reauth"}} =
             settings(:sign_out, cookie, %{"password" => "wrong"}, %{"device_id" => "LAPTOPABCD"})

    assert {404, _} =
             settings(:sign_out, cookie, %{"password" => "long-enough-pass"}, %{"device_id" => "NOTMINE123"})

    assert {200, %{"ok" => true}} =
             settings(:sign_out, cookie, %{"password" => "long-enough-pass"}, %{"device_id" => "LAPTOPABCD"})

    # its sign-in is over, the others are not
    assert {401, %{"errcode" => "M_UNKNOWN_TOKEN"}} = whoami(laptop)
    assert {200, _} = whoami(longer)
    assert {200, %{"devices" => after_out}} = call(:get, "/_matrix/client/v3/devices", phone)
    assert Enum.map(after_out, & &1["device_id"]) |> Enum.sort() == ["LAPTOPABCDEF", "PHONEABCDE"]

    # the client asks again, and it is done
    assert {200, %{}} = call(:delete, "/_matrix/client/v3/devices/LAPTOPABCD", phone)
    assert {200, %{}} = call(:post, "/_matrix/client/v3/delete_devices", phone, %{"devices" => ["LAPTOPABCD"]})
  end

  test "replacing cross-signing keys is approved in settings, with the password, for a while" do
    {:ok, account} = LocalAccounts.create_admin("mx_hana", "long-enough-pass")
    {:ok, cookie} = LocalAccounts.create_session(account)

    assert {403, %{"error" => "reauth"}} = settings(:reset, cookie, %{"password" => "nope"})
    assert {200, %{"reset_until" => until}} = settings(:reset, cookie, %{"password" => "long-enough-pass"})
    assert until > System.system_time(:millisecond)
    assert {200, %{"reset_until" => ^until}} = settings(:state, cookie)

    # no cookie: no page
    conn = conn(:post, "/", %{}) |> MatrixSettingsController.reset()
    assert conn.status == 401
  end

  test "auth_metadata names the account page and what it does" do
    assert {200, meta} = Matrix.Client.auth_metadata()
    assert meta["account_management_uri"] == "https://sukhi.social/settings/matrix"
    assert "org.matrix.cross_signing_reset" in meta["account_management_actions_supported"]
    assert "org.matrix.device_delete" in meta["account_management_actions_supported"]
  end
end
