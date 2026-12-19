# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.MatrixProfileTest do
  @moduledoc """
  A local user's Matrix profile is their sukhi account's
  (`SukhiFedi.Matrix.Client.Profile`).

      make test-pgrust ARGS="test/integration/matrix_profile_test.exs"
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  alias SukhiFedi.Matrix.Client.{Auth, Profile}
  alias SukhiFedi.Schema.Account

  @bob %Auth{user_id: "@bob:sukhi.social", device_id: "BOBLAPTOP1", account: %{}}

  setup do
    prev = Application.get_env(:sukhi_fedi, :domain)
    Application.put_env(:sukhi_fedi, :domain, "sukhi.social")

    on_exit(fn ->
      if prev, do: Application.put_env(:sukhi_fedi, :domain, prev), else: Application.delete_env(:sukhi_fedi, :domain)
    end)
  end

  defp account!(username, extra \\ %{}) do
    %Account{username: username, display_name: username, summary: "test"}
    |> Map.merge(extra)
    |> insert_account!()
  end

  test "the display name is the account's" do
    account!("alice", %{display_name: "ありす"})

    assert {200, %{"displayname" => "ありす"}} == Profile.get(@bob, "@alice:sukhi.social")
    assert {200, %{"displayname" => "ありす"}} == Profile.get(@bob, "@alice:sukhi.social", "displayname")
    assert {404, %{"errcode" => "M_NOT_FOUND"}} = Profile.get(@bob, "@alice:sukhi.social", "avatar_url")
    assert {404, _} = Profile.get(@bob, "@alice:sukhi.social", "status")
  end

  test "no display name: an empty profile, and the field is not set" do
    account!("carol", %{display_name: ""})

    assert {200, %{}} == Profile.get(@bob, "@carol:sukhi.social")
    assert {404, _} = Profile.get(@bob, "@carol:sukhi.social", "displayname")
  end

  test "no account, or a suspended one, has no profile" do
    account!("dave", %{suspended_at: DateTime.utc_now() |> DateTime.truncate(:second)})

    assert {404, _} = Profile.get(@bob, "@nobody:sukhi.social")
    assert {404, _} = Profile.get(@bob, "@dave:sukhi.social")
  end
end
