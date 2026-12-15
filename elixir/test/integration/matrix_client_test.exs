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

  alias SukhiFedi.{Matrix, OAuth}
  alias SukhiFedi.Matrix.ClientRegistration
  alias SukhiFedi.Schema.{Account, OauthApp}

  @api "urn:matrix:client:api:*"
  @device "urn:matrix:client:device:PHONEABCDE"
  @redirect "io.element.app:/callback"
  @verifier String.duplicate("q1W2e3R4t5", 5)

  setup do
    prev = Application.get_env(:sukhi_fedi, :domain)
    Application.put_env(:sukhi_fedi, :domain, "sukhi.social")

    on_exit(fn ->
      if prev, do: Application.put_env(:sukhi_fedi, :domain, prev), else: Application.delete_env(:sukhi_fedi, :domain)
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
    assert {403, %{"errcode" => "M_FORBIDDEN"}} = call(:delete, "/_matrix/client/v3/devices/LAPTOPABCD", phone)

    # a signed-out device is gone from the list
    :ok = OAuth.revoke_token(%{"client_id" => app.client_id, "token" => laptop})
    assert {200, %{"devices" => [%{"device_id" => "PHONEABCDE"}]}} = call(:get, "/_matrix/client/v3/devices", phone)
  end
end
