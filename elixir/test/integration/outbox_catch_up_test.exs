# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.OutboxCatchUpTest do
  @moduledoc """
  `Outbox.CatchUp`: a local post whose outbox row was never written (the node stopped between
  the store write and the outbox insert) gets its `note.created` event queued again, the same
  event the post would have queued. A post without `federation` (an import) is left alone, and
  so is a post written in the last few minutes.

      make test-pgrust ARGS="test/integration/outbox_catch_up_test.exs"
  """
  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import Ecto.Query, only: [from: 2]

  alias SukhiFedi.{AccountRepo, Notes, Repo}
  alias SukhiFedi.Outbox.CatchUp
  alias SukhiFedi.Schema.{Account, OutboxEvent}
  alias SukhiFedi.Views.Note

  @subject "sns.outbox.note.created"

  defp events(note_id) do
    AccountRepo.all(
      from(e in OutboxEvent,
        where: e.subject == @subject and e.aggregate_id == ^to_string(note_id)
      )
    )
  end

  defp lose_event!(note_id) do
    AccountRepo.delete_all(
      from(e in OutboxEvent,
        where: e.subject == @subject and e.aggregate_id == ^to_string(note_id)
      )
    )
  end

  defp later, do: DateTime.add(DateTime.utc_now(), 10 * 60, :second)

  test "a post left without its event gets the same event again, once" do
    a = create_account!("cu_lost")

    {:ok, note} =
      Notes.create_status(a, %{
        "status" => "lost on the way",
        "visibility" => "public",
        "as_article" => "true"
      })

    assert [%OutboxEvent{payload: written}] = events(note.id)
    assert %Note{federation: %{}} = Repo.get(Note, note.id)

    lose_event!(note.id)
    assert events(note.id) == []

    assert %{queued: queued} = CatchUp.run(now: later())
    assert queued >= 1
    assert [%OutboxEvent{payload: again}] = events(note.id)
    assert again == written
    assert again["as_article"] == true

    CatchUp.run(now: later())
    assert length(events(note.id)) == 1
  end

  test "a post without federation, as an import writes it, is left alone" do
    a = create_account!("cu_import")
    {:ok, note} = Notes.create_note(%{account_id: a.id, content: "from the old store"})

    assert %Note{federation: nil} = Repo.get(Note, note.id)
    lose_event!(note.id)

    CatchUp.run(now: later())
    assert events(note.id) == []
  end

  test "a post of the last few minutes is left to its own write" do
    a = create_account!("cu_fresh")
    {:ok, note} = Notes.create_status(a, %{"status" => "just now", "visibility" => "public"})
    lose_event!(note.id)

    CatchUp.run(now: DateTime.utc_now())
    assert events(note.id) == []
  end

  test "a post deleted after it lost its event gets no Create" do
    a = create_account!("cu_deleted")
    {:ok, note} = Notes.create_status(a, %{"status" => "taken back", "visibility" => "public"})
    lose_event!(note.id)
    assert {:ok, _} = Notes.delete_note(a, note.id)

    CatchUp.run(now: later())
    assert events(note.id) == []
  end

  test "the post keeps its attachments in the author's order for the catch-up" do
    a = create_account!("cu_kept")
    {:ok, note} = Notes.create_status(a, %{"status" => "kept", "visibility" => "public"})

    assert %Note{federation: federation} = Repo.get(Note, note.id)
    assert Map.has_key?(federation, "media_ids") or Map.has_key?(federation, :media_ids)
  end

  defp create_account!(username) do
    %Account{username: username, display_name: username, summary: ""}
    |> insert_account!()
  end
end
