# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.MarksTest do
  use SukhiFedi.ViewsCase
  alias SukhiFedi.Views.{AccountNote, Block, Bookmark, Mute, Pin}

  @alice account(2)
  @bob account(3)

  defp mark(view, attrs), do: insert(struct(view), &view.changeset/2, attrs)

  test "a mark on a note is one per pair, and goes with the note" do
    note = note!(@bob)

    for view <- [Bookmark, Pin] do
      assert {:ok, _} = mark(view, %{account_id: @alice, note_id: note.id})
      assert {:error, cs} = mark(view, %{account_id: @alice, note_id: note.id})
      assert cs.errors[:account_id]
    end

    {:ok, _} = Repo.delete(note)
    assert {Repo.all(Bookmark), Repo.all(Pin)} == {[], []}
  end

  test "a mark on an actor is one per pair; the pair rule does not reach other records" do
    for view <- [Block, Mute, AccountNote] do
      assert {:ok, _} = mark(view, %{account_id: @alice, target_id: @bob})
      assert {:error, cs} = mark(view, %{account_id: @alice, target_id: @bob})
      assert cs.errors[:account_id]
    end

    # the same pair as a block is a mute too, and as a note: one rule per type
    assert length(Repo.all(Block)) == 1

    assert {:error, cs} =
             mark(AccountNote, %{
               account_id: @bob,
               target_id: @alice,
               comment: String.duplicate("a", 2_001)
             })

    assert cs.errors[:comment]
  end

  test "a replacement that would not have been accepted replaces nothing" do
    put = fn comment ->
      %AccountNote{}
      |> AccountNote.changeset(%{account_id: @alice, target_id: @bob, comment: comment})
      |> SukhiFedi.Views.Upsert.put([:account_id, :target_id], {:replace, [:comment]})
    end

    assert {:ok, _} = put.("short")
    assert {:error, cs} = put.(String.duplicate("a", 2_001))
    assert cs.errors[:comment]
    assert Repo.one!(AccountNote).comment == "short"

    # clearing the note is still a replacement
    assert {:ok, _} = put.("")
    assert Repo.one!(AccountNote).comment == ""
  end

  test "closing an account erases its marks; marks on it stay, on its tombstone" do
    note = note!(@bob)
    {:ok, _} = mark(Bookmark, %{account_id: @alice, note_id: note.id})
    {:ok, _} = mark(Mute, %{account_id: @alice, target_id: @bob})
    {:ok, theirs} = mark(Block, %{account_id: @bob, target_id: @alice})

    {:ok, _} = Repo.erase_account(@alice)

    assert {Repo.all(Bookmark), Repo.all(Mute)} == {[], []}
    assert [%{id: id, target_id: @alice}] = Repo.all(Block)
    assert id == theirs.id
  end
end
