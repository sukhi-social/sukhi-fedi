# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.NotePartsTest do
  use SukhiFedi.ViewsCase
  alias SukhiFedi.Views.{Media, Poll, PollOption, PreviewCard}

  @alice account(2)
  @bob account(3)

  defp media!(account_id, attrs \\ %{}) do
    attrs = Map.merge(%{account_id: account_id, url: "/media/#{System.unique_integer()}"}, attrs)
    insert!(%Media{}, &Media.changeset/2, attrs)
  end

  defp poll!(note, titles) do
    {:ok, poll} = note |> Poll.for_note(%{expires_at: ~U[2030-01-01 00:00:00Z]}) |> Repo.insert()

    for {title, i} <- Enum.with_index(titles),
        do: {:ok, _} = poll |> PollOption.for_poll(%{title: title, position: i}) |> Repo.insert()

    poll
  end

  test "a note names its media, and the media keep their tags" do
    a = media!(@alice, %{kind: "image", tags: ["cat", "sky"]})
    b = media!(@alice)
    note = note!(@alice, media_ids: [a.id, b.id])

    assert Enum.sort(Repo.get(Note, note.id).media_ids) == Enum.sort([a.id, b.id])
    assert Enum.sort(Repo.get(Media, a.id).tags) == ["cat", "sky"]
    assert {:error, cs} = insert(%Media{}, &Media.changeset/2, %{account_id: @alice, kind: "x"})
    assert cs.errors[:kind]
  end

  test "a poll's maker is its note's, whatever the attributes say" do
    note = note!(@alice)
    {:ok, poll} = note |> Poll.for_note(%{account_id: @bob, note_id: nil}) |> Repo.insert()

    assert {poll.account_id, poll.note_id} == {@alice, note.id}
    assert {:error, cs} = note |> Poll.for_note(%{}) |> Repo.insert()
    assert cs.errors[:note_id]
  end

  test "a poll's choices are in order, one per place, and count by inc" do
    poll = poll!(note!(@alice), ["yes", "no"])

    assert {:error, cs} =
             poll |> PollOption.for_poll(%{title: "again", position: 0}) |> Repo.insert()

    assert cs.errors[:poll_id]

    mine = from(o in PollOption, where: o.poll_id == ^poll.id)
    choices = order_by(mine, [o], o.position)
    assert ["yes", "no"] == Repo.all(select(choices, [o], o.title))
    assert %{account_id: @alice} = hd(Repo.all(choices))

    {1, _} = Repo.update_all(where(mine, [o], o.position == 1), inc: [votes_count: 1])
    assert [0, 1] == Repo.all(select(choices, [o], o.votes_count))
  end

  test "a note's card is one, and it goes with the note, as the poll does" do
    note = note!(@alice)
    poll!(note, ["a", "b"])
    {:ok, card} = note |> PreviewCard.for_note(%{url: "https://x.test/"}) |> Repo.insert()
    assert card.account_id == @alice

    assert {:error, cs} = note |> PreviewCard.for_note(%{url: "https://y.test/"}) |> Repo.insert()
    assert cs.errors[:note_id]

    {:ok, _} = Repo.delete(note)
    assert {Repo.all(Poll), Repo.all(PollOption), Repo.all(PreviewCard)} == {[], [], []}
  end

  test "an erased account takes its notes' parts and its files" do
    a = media!(@alice)
    note = note!(@alice, media_ids: [a.id])
    poll!(note, ["a", "b"])
    {:ok, _} = note |> PreviewCard.for_note(%{url: "https://x.test/"}) |> Repo.insert()
    theirs = media!(@bob)

    me = self()
    files = fn urls -> send(me, {:files, urls}) && :ok end
    {:ok, _} = Repo.erase_account(@alice, delete_files: files)

    assert_received {:files, [url]}
    assert url == a.url
    assert {Repo.all(Poll), Repo.all(PollOption), Repo.all(PreviewCard)} == {[], [], []}
    assert [theirs.id] == Repo.all(from m in Media, select: m.id)
  end
end
