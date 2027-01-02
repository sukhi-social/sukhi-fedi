# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.OAuthIntrospectionClientTest do
  # Who counts as the introspection client, and that it neither waits in the
  # admission queue nor counts against the rate limit. No DB.
  use ExUnit.Case, async: false

  import Plug.Test

  alias SukhiFedi.OAuth.{Introspection, Metadata}
  alias SukhiFedi.Web.{AdmissionQueue, Router}

  @secret String.duplicate("s", 32)
  @encoded Base.encode64("sukhi-matrix:" <> @secret)

  setup do
    {:ok, _} = Application.ensure_all_started(:hammer)

    previous =
      for key <- [:introspection_client, :domain, :disabled_addons, :matrix_server_url],
          do: {key, Application.get_env(:sukhi_fedi, key)}

    Application.put_env(:sukhi_fedi, :introspection_client, {"sukhi-matrix", @secret})
    Application.put_env(:sukhi_fedi, :domain, "sukhi.social")

    on_exit(fn ->
      for {key, value} <- previous do
        if value == nil,
          do: Application.delete_env(:sukhi_fedi, key),
          else: Application.put_env(:sukhi_fedi, key, value)
      end
    end)
  end

  defp ask(authorization, path \\ "/oauth/introspect", method \\ :post) do
    conn(method, path) |> Plug.Conn.put_req_header("authorization", authorization)
  end

  test "the scheme's name in any case, the credentials exactly" do
    for scheme <- ["Basic ", "basic ", "BASIC "],
        do: assert(Introspection.client?(scheme <> @encoded))

    refute Introspection.client?("Bearer " <> @encoded)
    refute Introspection.client?("Basic " <> Base.encode64("sukhi-matrix:wrong"))
    refute Introspection.client?("Basic")
  end

  test "the client is neither queued nor counted; anyone else is both" do
    for {path, method} <- [
          {"/oauth/introspect", :post},
          {"/oauth/resource/users/seen", :get},
          {"/oauth/resource/users/seen/devices", :get}
        ] do
      client = ask("Basic " <> @encoded, path, method)
      refute AdmissionQueue.heavy?(client)
      assert Router.uncounted?(client)
    end

    for other <- [
          ask("Basic bm8="),
          ask("Basic " <> @encoded, "/oauth/token"),
          ask("Basic " <> @encoded, "/oauth/resource/users/seen", :post),
          ask("Basic " <> @encoded, "/oauth/resource/users/seen/more", :get),
          ask("Basic " <> @encoded, "/oauth/resource/users/seen/devices/more", :get),
          ask("Basic bm8=", "/oauth/resource/users/seen/devices", :get),
          ask("Basic " <> @encoded, "/oauth/resource/other", :get)
        ] do
      assert AdmissionQueue.heavy?(other)
      refute Router.uncounted?(other)
    end
  end

  test "the endpoint is named only where it is served" do
    Application.put_env(:sukhi_fedi, :disabled_addons, [])
    assert Metadata.document(false)["introspection_endpoint"]

    Application.put_env(:sukhi_fedi, :disabled_addons, [:mastodon_api])
    refute Metadata.document(false)["introspection_endpoint"]
  end

  describe "Matrix sign-in with the :matrix addon off, sukhi-matrix connected" do
    # `ENABLED_ADDONS` all does not turn the opt-in :matrix addon on, so here
    # it is off, as on the server.
    defp discovery do
      conn = Router.call(conn(:get, "/.well-known/oauth-authorization-server"), Router.init([]))
      assert conn.status == 200
      JSON.decode!(conn.resp_body)
    end

    defp register(body) do
      conn(:post, "/oauth/register", JSON.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Router.call(Router.init([]))
    end

    test "the addon is off, and sign-in is :remote" do
      refute SukhiFedi.Addon.Registry.enabled?(:matrix)
      assert Metadata.matrix_sign_in() == :remote
    end

    test "discovery names registration and the account page, and no actions" do
      doc = discovery()
      assert doc["registration_endpoint"] == "https://sukhi.social/oauth/register"
      assert doc["account_management_uri"] == "https://sukhi.social/settings/security"
      refute Map.has_key?(doc, "account_management_actions_supported")
      assert doc["introspection_endpoint"]
      assert "none" in doc["token_endpoint_auth_methods_supported"]
      assert doc["code_challenge_methods_supported"] == ["S256"]
    end

    test "with sukhi-matrix to ask, the account page is Matrix's own, with its actions" do
      Application.put_env(:sukhi_fedi, :matrix_server_url, "http://sukhi-matrix:4000")
      doc = discovery()
      assert doc["registration_endpoint"] == "https://sukhi.social/oauth/register"
      assert doc["account_management_uri"] == "https://sukhi.social/settings/matrix"
      assert "org.matrix.device_delete" in doc["account_management_actions_supported"]
      assert "org.matrix.cross_signing_reset" in doc["account_management_actions_supported"]
    end

    test "the account page is served only with a homeserver behind it" do
      state = fn -> Router.call(conn(:get, "/settings/matrix/state"), Router.init([])).status end
      assert state.() == 404

      # there, for who is signed in
      Application.put_env(:sukhi_fedi, :matrix_server_url, "http://sukhi-matrix:4000")
      assert state.() == 401

      # the URL alone, with nothing to show it, is no connection
      Application.delete_env(:sukhi_fedi, :introspection_client)
      assert state.() == 404
    end

    test "without an introspection client there is none of it" do
      Application.delete_env(:sukhi_fedi, :introspection_client)
      assert Metadata.matrix_sign_in() == false
      doc = discovery()

      for key <- ["registration_endpoint", "account_management_uri", "introspection_endpoint"],
          do: refute(Map.has_key?(doc, key))

      assert register(%{}).status == 404
    end

    test "/oauth/register reaches the registration rules" do
      # A bad client is refused by the rules (400), not by the route (404).
      conn = register(%{"client_uri" => "https://sukhi.social", "redirect_uris" => ["https://sukhi.social/x"]})
      assert conn.status == 400
      assert %{"error" => "invalid_client_metadata"} = JSON.decode!(conn.resp_body)
    end
  end
end
