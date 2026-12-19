# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Outbox.CatchUp do
  @moduledoc """
  Queues the `sns.outbox.note.created` event again for a local post left without one.

  A post is written to the store first and its outbox row (PostgreSQL) last, as two writes
  (`SukhiFedi.Outbox`). A node that stops between them leaves a post that is shown here and
  never federated. Every ten minutes (`Outbox.CatchUp.Worker`) this looks at the local posts of
  the last day, leaving out the newest few minutes, whose write may still be going on, and
  queues the event for each one that has none.

  Only a post that carries `federation` is touched (`Views.Note`): its event can be made again
  as the post would have made it (`Notes.Create.created_payload/2`). A post written before that
  field, an imported one among them, has none and never had an event, so it is left alone. A
  local-only post and a direct message are left alone too: the first never federates, the
  second goes out as `sns.outbox.dm.created` and is not written by this path.

  A post deleted meanwhile stays deleted: no Create goes out after its Delete (`queue/1`).
  A second event for the same post is harmless on the far side: delivery keeps one receipt per
  activity and inbox. Two runs at once are kept apart by the worker's uniqueness.
  """

  import Ecto.Query, only: [from: 2]
  require Logger

  alias SukhiFedi.{AccountRepo, Notes, Outbox, Repo}
  alias SukhiFedi.Notes.Create
  alias SukhiFedi.Schema.OutboxEvent
  alias SukhiFedi.Views.Note

  @subject "sns.outbox.note.created"
  @deleted "sns.outbox.note.deleted"
  # How far back a post is looked at, and the newest minutes left to a write still going on.
  @window_seconds 24 * 60 * 60
  @grace_seconds 5 * 60

  @doc """
  Queue the missing events. `now:` sets the clock (tests). Answers how many posts were looked at
  and how many events were queued.
  """
  @spec run(keyword()) :: %{checked: non_neg_integer(), queued: non_neg_integer()}
  def run(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    oldest = DateTime.add(now, -@window_seconds, :second)
    newest = DateTime.add(now, -@grace_seconds, :second)

    notes =
      from(n in Notes.local_notes(Note),
        where: n.registered_at >= ^oldest and n.registered_at <= ^newest
      )
      |> Repo.all()
      |> Enum.filter(&catchable?/1)

    have = with_event(notes)

    queued =
      notes
      |> Enum.reject(&MapSet.member?(have, to_string(&1.id)))
      |> Enum.filter(&queue/1)

    if queued != [] do
      Logger.warning(
        "outbox catch-up: queued #{length(queued)} note.created event(s) left unwritten: " <>
          Enum.map_join(queued, ", ", &to_string(&1.id))
      )
    end

    %{checked: length(notes), queued: length(queued)}
  end

  # The post may have been deleted since it was read: the store and the outbox are two writes,
  # so nothing here can hold the delete back. A post whose Delete row or tombstone is already
  # there gets no Create. A Delete written between that look and the Create's row is caught on
  # the delivery node, which sends no Create for a post whose Delete is in the outbox
  # (`SukhiDelivery.Outbox.Handlers.Notes.created/1`); a later one follows the Create in the
  # relay's order, so the far side forgets the post.
  defp queue(%Note{} = n) do
    if deleted?(n.id) do
      false
    else
      {:ok, _} = Outbox.enqueue(@subject, "note", n.id, Create.created_payload(n))
      true
    end
  end

  defp deleted?(note_id) do
    AccountRepo.exists?(
      from(e in OutboxEvent,
        where:
          e.aggregate_type == "note" and e.aggregate_id == ^to_string(note_id) and
            e.subject == ^@deleted
      )
    ) or not match?(%Note{}, Repo.get(Note, note_id))
  end

  defp catchable?(%Note{} = n) do
    is_map(n.federation) and n.local_only != true and n.visibility != "direct"
  end

  defp with_event([]), do: MapSet.new()

  defp with_event(notes) do
    ids = Enum.map(notes, &to_string(&1.id))

    from(e in OutboxEvent,
      where: e.subject == ^@subject and e.aggregate_id in ^ids,
      select: e.aggregate_id
    )
    |> AccountRepo.all()
    |> MapSet.new()
  end
end
