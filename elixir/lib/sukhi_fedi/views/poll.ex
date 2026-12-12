# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Poll do
  @moduledoc """
  A note's poll. Its maker is the note's: it is made only through `for_note/2`, so an erased
  account takes its polls with it. It goes when the note goes.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "poll")
  hosi_owner(:account_id)
  hosi_ref(:note_id, on_delete: :cascade)
  hosi_final(:note_id)
  hosi_unique(:note_id)

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "polls" do
    hosi_attributes(SukhiFedi.Views.ActivityPub,
      type: :type,
      account_id: {:attributed_to, type: Ecto.Hosi.UUIDv7},
      registered_at: :registered_at
    )

    field :note_id, Ecto.Hosi.UUIDv7, source: :"poll/note"
    field :expires_at, :utc_datetime, source: :"poll/expires-at"
    field :multiple, :boolean, default: false, source: :"poll/multiple"
    field :voters_count, :integer, default: 0, source: :"poll/voters-count"
    # put on by `SukhiFedi.Polls` when it reads: the note the poll belongs to
    field :note, :any, virtual: true
  end

  @doc "A new poll of `note`."
  def for_note(note, attrs) do
    changeset(%__MODULE__{account_id: note.account_id, note_id: note.id}, attrs)
  end

  def changeset(poll, attrs) do
    poll
    |> cast(attrs, [:id, :expires_at, :multiple, :voters_count])
    |> validate_required([:account_id, :note_id])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:note_id, name: "polls_poll/note_index")
  end
end

defmodule SukhiFedi.Views.PollOption do
  @moduledoc "One choice of a poll. Made only through `for_poll/2`; it goes when the poll goes."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "poll-option")
  hosi_owner(:account_id)
  hosi_ref(:poll_id, on_delete: :cascade)
  hosi_final(:poll_id)
  hosi_unique([:poll_id, :position])

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "poll_options" do
    hosi_attributes(SukhiFedi.Views.ActivityPub,
      type: :type,
      account_id: {:attributed_to, type: Ecto.Hosi.UUIDv7},
      registered_at: :registered_at
    )

    field :poll_id, Ecto.Hosi.UUIDv7, source: :"poll-option/poll"
    field :title, :string, source: :"poll-option/title"
    field :position, :integer, source: :"poll-option/position"
    field :votes_count, :integer, default: 0, source: :"poll-option/votes-count"
  end

  @doc "A new choice of `poll`."
  def for_poll(poll, attrs) do
    changeset(%__MODULE__{account_id: poll.account_id, poll_id: poll.id}, attrs)
  end

  def changeset(option, attrs) do
    option
    |> cast(attrs, [:id, :title, :position, :votes_count])
    |> validate_required([:account_id, :poll_id, :title, :position])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:poll_id, :position],
      name: "poll_options_poll-option/poll_poll-option/position_index"
    )
  end
end
