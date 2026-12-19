# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.OAuthIntrospectionTest do
  @moduledoc """
  `SukhiFedi.OAuth.Introspection` against real tokens: what the one client is
  told, and that nobody else is told anything.
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import Plug.Test
  import Ecto.Query

  alias SukhiFedi.OAuth
  alias SukhiFedi.OAuth.Introspection
  alias SukhiFedi.Schema.{Account, OauthAccessToken}

  @secret String.duplicate("s", 32)
  @basic "Basic " <> Base.encode64("sukhi-matrix:" <> @secret)

  setup do
    previous = Application.get_env(:sukhi_fedi, :introspection_client)
    Application.put_env(:sukhi_fedi, :introspection_client, {"sukhi-matrix", @secret})

    on_exit(fn ->
      if previous,
        do: Application.put_env(:sukhi_fedi, :introspection_client, previous),
        else: Application.delete_env(:sukhi_fedi, :introspection_client)
    end)

    {:ok, %{app: app}} =
      OAuth.register_app(%{
        "client_name" => "Introspected",
        "redirect_uris" => "https://example.com/cb",
        "scopes" => "read"
      })

    account = create_account!("seen")
    {:ok, %{access_token: token}} = OAuth.issue_initial_token(app.id, account.id, "read")
    %{app: app, account: account, token: token}
  end

  test "a live token of a local account", %{app: app, account: account, token: token} do
    id = account.id
    client_id = app.client_id

    assert {:ok,
            %{
              "active" => true,
              "sub" => ^id,
              "username" => "seen",
              "scope" => "read",
              "client_id" => ^client_id
            }} = Introspection.introspect(@basic, token)
  end

  test "only a token answered as active is marked as used", %{account: account, token: token} do
    account
    |> Ecto.Changeset.change(suspended_at: DateTime.utc_now() |> DateTime.truncate(:second))
    |> SukhiFedi.AccountRepo.update!()

    assert {:ok, %{"active" => false}} = Introspection.introspect(@basic, token)
    assert [%{last_used_at: nil}] = tokens_of(account)

    SukhiFedi.AccountRepo.get!(Account, account.id)
    |> Ecto.Changeset.change(suspended_at: nil)
    |> SukhiFedi.AccountRepo.update!()

    assert {:ok, %{"active" => true}} = Introspection.introspect(@basic, token)
    assert [%{last_used_at: %DateTime{}}] = tokens_of(account)
  end

  test "unknown, revoked and suspended are only inactive", %{account: account, token: token} do
    assert {:ok, %{"active" => false} = answer} = Introspection.introspect(@basic, "nope")
    assert map_size(answer) == 1
    assert {:ok, %{"active" => false}} = Introspection.introspect(@basic, nil)

    account
    |> Ecto.Changeset.change(suspended_at: DateTime.utc_now() |> DateTime.truncate(:second))
    |> SukhiFedi.AccountRepo.update!()

    assert {:ok, %{"active" => false}} = Introspection.introspect(@basic, token)

    OAuth.revoke_account_tokens(account.id)
    assert {:ok, %{"active" => false}} = Introspection.introspect(@basic, token)
  end

  test "nobody else is answered", %{token: token} do
    wrong = "Basic " <> Base.encode64("sukhi-matrix:" <> String.duplicate("x", 32))

    for authorization <- [nil, "Bearer " <> token, wrong] do
      assert {:error, :unauthorized} = Introspection.introspect(authorization, token)
    end

    Application.delete_env(:sukhi_fedi, :introspection_client)
    assert {:error, :off} = Introspection.introspect(@basic, token)
  end

  test "a local account's profile, for the client alone", %{account: account} do
    assert {:ok, %{"username" => "seen", "display_name" => "seen", "avatar_url" => nil}} =
             Introspection.profile(@basic, "seen")

    assert {:ok, :not_found} = Introspection.profile(@basic, "nobody")
    assert {:error, :unauthorized} = Introspection.profile("Basic bm8=", "seen")

    account
    |> Ecto.Changeset.change(suspended_at: DateTime.utc_now() |> DateTime.truncate(:second))
    |> SukhiFedi.AccountRepo.update!()

    assert {:ok, :not_found} = Introspection.profile(@basic, "seen")
  end

  test "the router serves the metadata document, naming the endpoint" do
    previous = Application.get_env(:sukhi_fedi, :domain)
    Application.put_env(:sukhi_fedi, :domain, "sukhi.social")
    on_exit(fn -> Application.put_env(:sukhi_fedi, :domain, previous) end)

    conn = SukhiFedi.Web.Router.call(conn(:get, "/.well-known/oauth-authorization-server"), [])

    assert conn.status == 200

    assert %{
             "issuer" => "https://sukhi.social/",
             "introspection_endpoint" => "https://sukhi.social/oauth/introspect",
             "token_endpoint_auth_methods_supported" => ["client_secret_post", "none"]
           } = JSON.decode!(conn.resp_body)
  end

  defp tokens_of(account) do
    SukhiFedi.AccountRepo.all(from(t in OauthAccessToken, where: t.account_id == ^account.id))
  end

  defp create_account!(username),
    do: insert_account!(%Account{username: username, display_name: username, summary: "test"})
end
