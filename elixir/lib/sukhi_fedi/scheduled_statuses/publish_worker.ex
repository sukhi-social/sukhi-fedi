# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.ScheduledStatuses.PublishWorker do
  @moduledoc """
  Publishes one scheduled status when its `publish_at` arrives.

  The job carries only the `scheduled_statuses` row id. At `publish_at`
  Oban runs `perform/1`, which replays the stored params through the
  *real* `Notes.create_status/3` — the same `Ecto.Multi` + transactional
  outbox a live POST takes — so the note's validation, federation and
  zero-loss delivery are not duplicated here, only deferred. The row is
  deleted once the note is created (a published schedule has no further
  use; a cancel before publish deletes both the row and this job).

  A try can stop after the note is made and before the row goes (the node
  stops, the delete raises). Oban then runs the job again, and a second
  `create_status` would post the same thing twice. So the note's id is
  fixed on the row before the first try (`note_id`), and every try first
  looks for that note: if it is there, the post was made, and only the
  row is left to delete.

  When the note's own checks refuse the params (a media row deleted
  between scheduling and publish, a group the author has left), trying
  again cannot help. The job is cancelled at once, and the row stays with
  the reason in `failed`, so the author sees that it did not go up
  instead of seeing it vanish. A raise (the store, a fetch) is retried as
  before.

  A `:not_found` row means the schedule was cancelled (its job delete
  raced the trigger) — that is a no-op success, not an error.
  """

  use Oban.Worker, queue: :publish, max_attempts: 3

  import Ecto.Query, only: [from: 2]

  require Logger

  alias SukhiFedi.Notes.Ids
  alias SukhiFedi.Repo
  alias SukhiFedi.Views.Note
  alias SukhiFedi.Views.Scheduled, as: ScheduledStatus

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"scheduled_status_id" => id}}) do
    case Repo.get(ScheduledStatus, id) do
      nil ->
        :ok

      # Refused before: the row is kept only to show the author.
      %ScheduledStatus{failed: failed} when is_binary(failed) ->
        :ok

      %ScheduledStatus{} = scheduled ->
        scheduled |> with_note_id() |> publish()
    end
  end

  # The id is written before anything is made, so it is the same on every try.
  defp with_note_id(%ScheduledStatus{note_id: nil} = scheduled) do
    scheduled
    |> ScheduledStatus.changeset(%{note_id: Ids.new_id()})
    |> Repo.update!()
  end

  defp with_note_id(scheduled), do: scheduled

  defp publish(%ScheduledStatus{note_id: note_id} = scheduled) do
    if Repo.get(Note, note_id) do
      # An earlier try made the note and stopped before the row went.
      forget(scheduled)
    else
      case SukhiFedi.Notes.create_status(scheduled.account_id, scheduled.params, note_id: note_id) do
        {:ok, _note} ->
          forget(scheduled)

        {:error, reason} ->
          Logger.warning("scheduled publish #{scheduled.id} failed: #{inspect(reason)}")

          scheduled
          |> ScheduledStatus.changeset(%{failed: failure(reason)})
          |> Repo.update!()

          {:cancel, reason}
      end
    end
  end

  # `delete_all` by id: a row a cancel took away meanwhile is not an error.
  defp forget(%ScheduledStatus{id: id}) do
    Repo.delete_all(from(s in ScheduledStatus, where: s.id == ^id))
    :ok
  end

  # A short word for the reason, not the whole term: it is read back to the author.
  defp failure({:validation, _}), do: "validation"
  defp failure(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp failure(_), do: "error"
end
