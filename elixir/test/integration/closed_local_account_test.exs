# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.ClosedLocalAccountTest do
  @moduledoc """
  A closed account's name stays taken, and what it sends after it is closed (its Deletes) still
  names it: `Resolve.local_or_closed_account_id_from_uri/1` finds it, the plain lookup does not.
  """

  use SukhiFedi.IntegrationCase, async: false

  import Ecto.Query

  @moduletag :integration

  alias SukhiFedi.AP.Instructions.Resolve
  alias SukhiFedi.{AccountRepo, Accounts}
  alias SukhiFedi.Schema.Account

  defp create_account!(username) do
    %Account{username: username, display_name: username, summary: ""}
    |> insert_account!()
  end

  test "a closed local account is found by name, and only by the lookup that asks for it" do
    alice = create_account!("closed_alice")
    uri = "https://#{SukhiFedi.Config.domain!()}/users/closed_alice"

    assert Resolve.local_account_id_from_uri(uri) == alice.id
    assert Resolve.local_or_closed_account_id_from_uri(uri) == alice.id
    assert Accounts.closed_local_id("closed_alice") == nil

    now = DateTime.utc_now() |> DateTime.truncate(:second)
    AccountRepo.update_all(from(a in Account, where: a.id == ^alice.id), set: [deleted_at: now])

    assert Resolve.local_account_id_from_uri(uri) == nil
    assert Resolve.local_or_closed_account_id_from_uri(uri) == alice.id
    assert Accounts.closed_local_id("closed_alice") == alice.id
    assert Resolve.local_or_closed_account_id_from_uri("https://elsewhere.example/users/x") == nil
  end
end
