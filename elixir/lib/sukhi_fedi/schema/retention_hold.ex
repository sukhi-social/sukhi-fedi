# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Schema.RetentionHold do
  @moduledoc """
  A note, or every note of an account, that the server keeps as it is for now: a preservation
  request, a dispute. `SukhiFedi.RemoteRetention` reads these and the nightly care leaves the
  notes alone. Exactly one of `note_id` / `account_id`. `expires_at` nil holds until removed.

      bin/sukhi_fedi rpc 'SukhiFedi.RemoteRetention.hold(note_id: "…", reason: "…", days: 90)'
  """
  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}

  schema "retention_holds" do
    field(:note_id, Ecto.UUID)
    field(:account_id, Ecto.UUID)
    field(:reason, :string)
    field(:placed_by, :string)
    field(:expires_at, :utc_datetime)
    field(:created_at, :utc_datetime, read_after_writes: true)
  end

  def changeset(hold, attrs) do
    hold
    |> cast(attrs, [:note_id, :account_id, :reason, :placed_by, :expires_at])
    |> validate_required([:reason])
    |> validate_one_target()
  end

  defp validate_one_target(changeset) do
    case {get_field(changeset, :note_id), get_field(changeset, :account_id)} do
      {nil, nil} ->
        add_error(changeset, :note_id, "a hold names a note or an account")

      {_note, nil} ->
        changeset

      {nil, _account} ->
        changeset

      {_note, _account} ->
        add_error(changeset, :note_id, "a hold names a note or an account, not both")
    end
  end
end
