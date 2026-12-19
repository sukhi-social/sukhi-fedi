# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.LegacyNumbersTest do
  @moduledoc """
  What an imported record was called before UUIDv7 still opens it: an old poll or media number,
  an old proxy address, and the old address of a note or a follow that a peer still holds.
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  alias SukhiFedi.AccountRepo
  alias SukhiFedi.AP.Instructions.Follows
  alias SukhiFedi.Notes.Ids, as: NoteIds
  alias SukhiFedi.Repo
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.{Follow, Ids, Note}
  alias SukhiFedi.Web.MediaProxyController

  defp domain, do: SukhiFedi.Config.domain!()

  defp keep!(kind, old, uuid) do
    {:ok, bin} = Ecto.UUID.dump(uuid)
    {1, _} = AccountRepo.insert_all("legacy_ids", [%{kind: kind, old_id: old, id: bin}])
  end

  defp create_account!(username) do
    %Account{username: username, display_name: username, summary: ""} |> insert_account!()
  end

  defp manual(fun), do: Oban.Testing.with_testing_mode(:manual, fun)

  test "an old poll number and an old media number open what they numbered" do
    poll = Ecto.UUID.generate(version: 7)
    media = Ecto.UUID.generate(version: 7)
    keep!("polls", 7, poll)
    keep!("media", 7, media)

    assert Ids.to_uuid("7", :poll) == poll
    assert Ids.to_uuid("7", :media) == media
    # a number says nothing of what it numbered: the poll's 7 is not an account's
    assert Ids.to_uuid("7", :account) == nil
  end

  test "the same number of two kinds is read in one call, each as its own" do
    poll = Ecto.UUID.generate(version: 7)
    media = Ecto.UUID.generate(version: 7)
    note = Ecto.UUID.generate(version: 7)
    keep!("polls", 3, poll)
    keep!("media", 3, media)
    keep!("notes", 3, note)

    assert Ids.to_uuids([{"3", :poll}, {"3", :media}, {"3", :status}, {"3", :account}]) ==
             [poll, media, note, nil]
  end

  test "a proxy address with an old number names the same record as the UUID does" do
    media = Ecto.UUID.generate(version: 7)
    account = Ecto.UUID.generate(version: 7)
    keep!("media", 9, media)
    keep!("accounts", 9, account)

    assert MediaProxyController.parse_id("9.jpg", :media) == {:ok, media, nil}
    assert MediaProxyController.parse_id("9", :media) == {:ok, media, nil}
    assert MediaProxyController.parse_id("9.webp", :account) == {:ok, account, :webp}
    assert MediaProxyController.parse_id("#{media}.webp", :media) == {:ok, media, :webp}
    assert MediaProxyController.parse_id("10.jpg", :media) == :error
    assert MediaProxyController.parse_id("nope", :media) == :error
  end

  test "an imported note's old address still names the note" do
    alice = create_account!("legacy_note_alice")
    old = "https://#{domain()}/users/legacy_note_alice/notes/123"
    note = insert_note!(%Note{account_id: alice.id, content: "old", visibility: "public", ap_id: old})

    assert NoteIds.local_note_id_from_uri(old) == note.id
    assert NoteIds.local_note_id_from_uri(String.replace(old, "123", "124")) == nil
    # the same path on another server is not ours
    assert NoteIds.local_note_id_from_uri("https://elsewhere.test/users/legacy_note_alice/notes/123") ==
             nil
  end

  describe "an Accept that names an imported Follow by its old address" do
    setup do
      alice = create_account!("legacy_follow_alice")

      group =
        insert_account!(%Account{
          username: "legacy_grp",
          display_name: "legacy_grp",
          summary: "",
          domain: "bonfire.test",
          actor_uri: "https://bonfire.test/groups/legacy_grp",
          inbox_url: "https://bonfire.test/inbox",
          actor_type: "Group"
        })

      follow =
        insert_view!(%Follow{
          ap_id: "https://#{domain()}/follows/123",
          follower_id: alice.id,
          follower_uri: "https://#{domain()}/users/legacy_follow_alice",
          followee_id: group.id,
          state: "pending"
        })

      {:ok, group: group, follow: follow}
    end

    defp accept(actor, object) do
      manual(fn ->
        Follows.maybe_handle_follow_accept(%{"type" => "Accept", "actor" => actor, "object" => object})
      end)
    end

    test "the followee's Accept settles it", %{group: group, follow: follow} do
      accept(group.actor_uri, "https://#{domain()}/follows/123")
      assert Repo.get!(Follow, follow.id).state == "accepted"
    end

    test "an Accept for a Follow that was undone and made again settles neither",
         %{follow: follow, group: group} do
      alice = Repo.get!(SukhiFedi.Views.Follow, follow.id)
      {:ok, _} = Repo.delete(alice)

      again =
        insert_view!(%Follow{
          follower_id: follow.follower_id,
          follower_uri: follow.follower_uri,
          followee_id: group.id,
          state: "pending"
        })

      # the reply was checked against the first Follow; by the time it is written the pair is a new one
      manual(fn -> Follows.accept_checked(follow.id, group.actor_uri) end)

      assert Repo.get!(Follow, again.id).state == "pending"
    end

    test "an Accept from anyone else, or for another address, leaves it pending", %{
      group: group,
      follow: follow
    } do
      accept("https://elsewhere.test/users/other", "https://#{domain()}/follows/123")
      accept(group.actor_uri, "https://#{domain()}/follows/124")
      assert Repo.get!(Follow, follow.id).state == "pending"
    end
  end
end
