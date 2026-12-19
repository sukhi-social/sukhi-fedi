# One-shot: mark the notes that were posted "local only" before the flag was
# kept on the note (`Views.Note.local_only`).
#
# Until then the flag rode only on the `sns.outbox.note.created` event, so the
# Create stayed home but a later Update, Delete or backfill to a new follower
# went out. Two places still know which notes they were:
#
#   - the outbox, whose rows are never deleted: every `note.created` payload
#     carries `local_only`;
#   - `deco_notes.local_only`, for posts written on a board.
#
# A reply on a board has no `deco_notes` row, so the outbox is the only source
# for it. Running this twice is harmless: a note already marked is skipped.
# Returns the ids it marked.
#
#   bin/sukhi_fedi eval 'SukhiFedi.Release.run_script("backfill_note_local_only")'
import Ecto.Query, only: [from: 2]

alias SukhiFedi.{AccountRepo, Repo}
alias SukhiFedi.Schema.OutboxEvent
alias SukhiFedi.Views.{DecoNote, Ids, Note}

from_outbox =
  from(o in OutboxEvent,
    where:
      o.subject == "sns.outbox.note.created" and
        fragment("(?->>'local_only')::boolean", o.payload) == true,
    select: fragment("?->>'note_id'", o.payload)
  )
  |> AccountRepo.all()

from_boards =
  from(d in DecoNote, where: d.local_only == true, select: d.note_id)
  |> Repo.all()

(from_outbox ++ Enum.map(from_boards, &to_string/1))
|> Enum.map(&{&1, :note})
|> Ids.to_uuids()
|> Enum.reject(&is_nil/1)
|> Enum.uniq()
|> Enum.flat_map(fn id ->
  case Repo.get(Note, id) do
    %Note{local_only: true} ->
      []

    %Note{} = note ->
      {:ok, _} = note |> Ecto.Changeset.change(local_only: true) |> Repo.update()
      [id]

    nil ->
      []
  end
end)
