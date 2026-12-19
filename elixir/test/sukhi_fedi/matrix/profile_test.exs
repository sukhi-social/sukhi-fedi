# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.ProfileTest do
  # What is answered without reading an account: a user of another server
  # has no profile here, and a profile is never changed here. Local
  # profiles are read from the accounts, in
  # test/integration/matrix_profile_test.exs.
  use ExUnit.Case, async: false

  alias SukhiFedi.Matrix.Client.{Auth, Profile}

  @alice %Auth{user_id: "@alice:sukhi.social", device_id: "ALICEPHONE", account: %{}}

  setup do
    prev = Application.get_env(:sukhi_fedi, :domain)
    Application.put_env(:sukhi_fedi, :domain, "sukhi.social")

    on_exit(fn ->
      if prev, do: Application.put_env(:sukhi_fedi, :domain, prev), else: Application.delete_env(:sukhi_fedi, :domain)
    end)
  end

  test "a user of another server, or no user at all, is not found" do
    assert {404, %{"errcode" => "M_NOT_FOUND"}} = Profile.get(@alice, "@bob:matrix.org")
    assert {404, _} = Profile.get(@alice, "@bob:matrix.org", "displayname")
    assert {404, _} = Profile.get(@alice, "not-a-user")
  end

  test "a profile is changed in sukhi, not here" do
    assert {403, %{"errcode" => "M_FORBIDDEN", "error" => "Change your" <> _}} =
             Profile.put(@alice, @alice.user_id, "displayname")

    assert {403, %{"error" => "Not your profile"}} = Profile.put(@alice, "@bob:sukhi.social", "displayname")
  end
end
