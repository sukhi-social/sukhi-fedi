# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.NoteCreateKeysTest do
  @moduledoc """
  `Notes.create_note/1` takes the fields with atom keys (the status route) or with string keys
  (the nodeinfo watcher); a note written here gets its id and address added in the same kind of key.
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  alias SukhiFedi.Notes

  defp create_account!(username) do
    %SukhiFedi.Schema.Account{username: username, display_name: username, summary: ""}
    |> insert_account!()
  end

  test "a note with string keys gets its local id and address" do
    alice = create_account!("keys_alice")

    assert {:ok, note} =
             Notes.create_note(%{
               "account_id" => alice.id,
               "content" => "hello",
               "visibility" => "public"
             })

    assert note.account_id == alice.id
    assert note.ap_id =~ ~r{/users/keys_alice/notes/}
  end

  test "a note with atom keys keeps working" do
    alice = create_account!("keys_alice")

    assert {:ok, note} =
             Notes.create_note(%{account_id: alice.id, content: "hello", visibility: "public"})

    assert note.ap_id =~ ~r{/users/keys_alice/notes/}
  end
end
