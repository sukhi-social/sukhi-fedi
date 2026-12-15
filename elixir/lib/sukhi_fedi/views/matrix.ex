# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.MatrixRoom do
  @moduledoc """
  A Matrix room this server takes part in (the `:matrix` addon). Its ID and
  room version never change. It belongs to no one: a room outlives the
  account that made it.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "matrix-room")
  hosi_owner(:nobody)
  hosi_final([:room_id, :version, :creator])
  hosi_unique(:room_id, name: "matrix_rooms_room_id_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "matrix_rooms" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)

    field :room_id, :string, source: :"matrix-room/room-id"
    field :version, :string, source: :"matrix-room/version"
    # the Matrix user ID of whoever sent its create event
    field :creator, :string, source: :"matrix-room/creator"
  end

  def changeset(room, attrs) do
    room
    |> cast(attrs, [:room_id, :version, :creator])
    |> validate_required([:room_id, :version, :creator])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:room_id, name: "matrix_rooms_room_id_index")
  end
end

defmodule SukhiFedi.Views.MatrixEvent do
  @moduledoc """
  One event of a Matrix room, as it was accepted: `pdu` is the whole event
  (with its `event_id`), the other fields are what it is looked up by. The
  record's id sorts by the time it was stored, so it is the room's stream
  order (`/sync`, `/messages`).

  `txn` is the client's transaction ID (`device_id/txnId`) when a local user
  sent the event: a retried send is answered with the event already made,
  and the sender's own client is told which of its sends this was.

  Only `pdu` changes, when the event is redacted; everything else is final.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "matrix-event")
  hosi_owner(:nobody)
  hosi_final([:event_id, :room_id, :event_type, :state_key, :sender, :depth, :txn])
  hosi_unique(:event_id, name: "matrix_events_event_id_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "matrix_events" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)

    field :event_id, :string, source: :"matrix-event/event-id"
    field :room_id, :string, source: :"matrix-event/room-id"
    field :event_type, :string, source: :"matrix-event/type"
    # nil for an event that is not state; "" is a state key like any other
    field :state_key, :string, source: :"matrix-event/state-key"
    field :sender, :string, source: :"matrix-event/sender"
    field :depth, :integer, source: :"matrix-event/depth"
    field :pdu, :map, source: :"matrix-event/pdu"
    field :txn, :string, source: :"matrix-event/txn"
  end

  def changeset(event, attrs) do
    event
    # "" is a state key, not a blank one
    |> cast(attrs, [:event_id, :room_id, :event_type, :state_key, :sender, :depth, :pdu, :txn],
      empty_values: []
    )
    |> validate_required([:event_id, :room_id, :event_type, :sender, :depth, :pdu])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:event_id, name: "matrix_events_event_id_index")
  end

  @doc "A redaction: the event's content as its room version keeps it."
  def redact_changeset(event, pdu), do: change(event, pdu: pdu)
end

defmodule SukhiFedi.Views.MatrixState do
  @moduledoc """
  A room's current state, one record per `{event_type, state_key}`: which
  event holds it now. `membership` is copied out of an `m.room.member` event,
  so "which rooms is this user in" is one lookup.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "matrix-state")
  hosi_owner(:nobody)
  hosi_final([:room_id, :event_type, :state_key])

  hosi_unique([:room_id, :event_type, :state_key],
    name: "matrix_state_room_type_key_index"
  )

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "matrix_state" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)

    field :room_id, :string, source: :"matrix-state/room-id"
    field :event_type, :string, source: :"matrix-state/type"
    field :state_key, :string, source: :"matrix-state/state-key"
    field :event_id, :string, source: :"matrix-state/event-id"
    field :membership, :string, source: :"matrix-state/membership"
  end

  def changeset(state, attrs) do
    state
    # "" is a state key, not a blank one: required means present, not non-empty
    |> cast(attrs, [:room_id, :event_type, :state_key, :event_id, :membership], empty_values: [])
    |> validate_required([:room_id, :event_type, :event_id])
    |> then(&if(get_field(&1, :state_key), do: &1, else: add_error(&1, :state_key, "is missing")))
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:room_id, :event_type, :state_key],
      name: "matrix_state_room_type_key_index"
    )
  end

  @doc "The same state now held by another event."
  def move_changeset(state, event_id, membership),
    do: change(state, event_id: event_id, membership: membership)
end

defmodule SukhiFedi.Views.MatrixAccountData do
  @moduledoc """
  What a local user's clients keep on the server for themselves (Matrix
  "account data"): one record per `{user_id, room_id, data_type}`, `room_id`
  being "" for the account as a whole. `content` is the client's JSON object.

  `stream` is a UUIDv7 made at each write, from the same clock as the
  records' IDs, so it sorts among the room events' IDs: `/sync` gives the
  account data whose `stream` is past its token. The record's own ID cannot
  serve, as it stays the same when the content changes.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "matrix-account-data")
  hosi_owner(:nobody)
  hosi_final([:user_id, :room_id, :data_type])

  hosi_unique([:user_id, :room_id, :data_type],
    name: "matrix_account_data_user_room_type_index"
  )

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "matrix_account_data" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)

    field :user_id, :string, source: :"matrix-account-data/user-id"
    field :room_id, :string, source: :"matrix-account-data/room-id"
    field :data_type, :string, source: :"matrix-account-data/type"
    field :content, :map, source: :"matrix-account-data/content"
    field :stream, :string, source: :"matrix-account-data/stream"
  end

  def changeset(data, attrs) do
    data
    # "" is the account as a whole, not a blank room
    |> cast(attrs, [:user_id, :room_id, :data_type, :content, :stream], empty_values: [])
    |> validate_required([:user_id, :data_type, :content, :stream])
    |> then(&if(get_field(&1, :room_id), do: &1, else: add_error(&1, :room_id, "is missing")))
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:user_id, :room_id, :data_type],
      name: "matrix_account_data_user_room_type_index"
    )
  end

  @doc "New content, at a new place in the stream."
  def content_changeset(data, content, stream), do: change(data, content: content, stream: stream)
end
