# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.LocalOnlyTest do
  @moduledoc """
  A note posted "local only" stays on this server. The flag used to ride only
  on the `note.created` event: the Create stayed home, but an Update, a
  Delete, a backfill to a new follower and a peer reading the note's URL all
  let it out. It is kept on the note now, and each of those asks
  `Visibility.local_only?/1`.
  """
  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import Ecto.Query, only: [from: 2]

  alias SukhiFedi.{AccountRepo, Notes, Release, Repo, Visibility}
  alias SukhiFedi.Schema.{Account, OutboxEvent}
  alias SukhiFedi.Views.Note

  defp events(subject, note_id) do
    AccountRepo.all(
      from(e in OutboxEvent,
        where: e.subject == ^subject and e.aggregate_id == ^to_string(note_id)
      )
    )
  end

  defp post!(account, local_only?) do
    {:ok, note} =
      Notes.create_status(account, %{
        "status" => "here only",
        "visibility" => "public",
        "local_only" => local_only?
      })

    note
  end

  test "the flag is kept on the note" do
    a = create_account!("lo_keep")
    note = post!(a, true)

    assert %Note{local_only: true} = Repo.get(Note, note.id)
    assert %Note{local_only: false} = Repo.get(Note, post!(a, false).id)
  end

  test "a form's \"false\" is not read as local only" do
    a = create_account!("lo_form")

    assert %Note{local_only: false} = Repo.get(Note, post!(a, "false").id)
    assert %Note{local_only: true} = Repo.get(Note, post!(a, "true").id)
  end

  test "an Update is not queued for a local-only note" do
    a = create_account!("lo_update")
    note = post!(a, true)

    assert :ok = Notes.enqueue_update(note.id)
    assert events("sns.outbox.note.updated", note.id) == []
  end

  test "a Delete is not queued for a local-only note, and is for any other" do
    a = create_account!("lo_delete")
    kept = post!(a, true)
    shared = post!(a, false)

    {:ok, _} = Notes.delete_note(a.id, kept.id)
    {:ok, _} = Notes.delete_note(a.id, shared.id)

    assert events("sns.outbox.note.deleted", kept.id) == []
    assert [_] = events("sns.outbox.note.deleted", shared.id)
  end

  test "a peer is not shown a local-only note" do
    a = create_account!("lo_peer")

    refute Visibility.shown_to_peers?(Repo.get(Note, post!(a, true).id))
    assert Visibility.shown_to_peers?(Repo.get(Note, post!(a, false).id))
  end

  test "the one-shot script marks old notes from their Create event" do
    a = create_account!("lo_script")
    note = post!(a, true)

    # as a note written before the flag was kept
    {:ok, _} = note |> Ecto.Changeset.change(local_only: false) |> Repo.update()

    run = fn ->
      ExUnit.CaptureIO.with_io(fn -> Release.run_script("backfill_note_local_only") end)
      |> elem(0)
    end

    {:ok, marked} = run.()

    assert note.id in marked
    assert %Note{local_only: true} = Repo.get(Note, note.id)

    # a second run marks nothing more
    assert {:ok, []} = run.()
  end

  defp create_account!(username) do
    %Account{username: username, display_name: username, summary: ""}
    |> insert_account!()
  end
end
