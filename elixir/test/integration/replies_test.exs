# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.RepliesTest do
  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  alias SukhiFedi.Notes.{Ids, Replies}
  alias SukhiFedi.Repo
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.Note

  describe "public_reply_uris/1" do
    test "lists public replies pointing at the parent, skips non-public ones" do
      alice = create_account!("alice_rep")
      parent = insert_note!(alice, "parent", "public", nil)
      parent_uri = Ids.local_note_ap_id(SukhiFedi.Notes.Parts.load(parent, [:account]))

      public_reply = insert_note!(alice, "me too", "public", parent_uri)
      _private_reply = insert_note!(alice, "psst", "direct", parent_uri)
      _unrelated = insert_note!(alice, "elsewhere", "public", "https://other/x")

      uris = Replies.public_reply_uris([parent_uri])

      assert uris == [Ids.local_note_ap_id(SukhiFedi.Notes.Parts.load(public_reply, [:account]))]
    end

    test "empty when nothing replies to the parent" do
      alice = create_account!("alice_rep_empty")
      parent = insert_note!(alice, "lonely", "public", nil)
      parent_uri = Ids.local_note_ap_id(SukhiFedi.Notes.Parts.load(parent, [:account]))

      assert Replies.public_reply_uris([parent_uri]) == []
    end
  end

  defp create_account!(username) do
    %Account{username: username, display_name: username, summary: ""}
    |> insert_account!()
  end

  # a local note has its ap_id from the start, as `Notes.create_status/2` gives it
  defp insert_note!(account, content, visibility, in_reply_to_ap_id) do
    id = Ecto.UUID.generate(version: 7)

    %Note{
      id: id,
      ap_id: "https://#{SukhiFedi.Config.domain!()}/users/#{account.username}/notes/#{id}",
      account_id: account.id,
      content: content,
      visibility: SukhiFedi.Visibility.cast(visibility),
      in_reply_to_ap_id: in_reply_to_ap_id
    }
    |> insert_note!()
  end
end
