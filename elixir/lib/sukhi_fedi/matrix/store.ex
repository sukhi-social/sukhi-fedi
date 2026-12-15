# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Store do
  @moduledoc """
  The one door to the Matrix rooms in the store (`SukhiFedi.Repo`): the rooms,
  their events and their current state (`SukhiFedi.Views.MatrixRoom`,
  `MatrixEvent`, `MatrixState`), and what local users keep for themselves
  (`MatrixAccountData`).

  It writes only what it is given: whether an event may enter is decided
  before, by `SukhiFedi.Matrix.Rules`, and the events of one room are written
  by one process at a time (`SukhiFedi.Matrix.Room`), so a room's current
  state is read and then written without anyone in between. A batch of events
  and the state it changes is one atomic write.
  """

  import Ecto.Query

  alias SukhiFedi.Repo
  alias SukhiFedi.Views.{MatrixAccountData, MatrixEvent, MatrixRoom, MatrixState}

  @typedoc "An event as a map of its JSON, with its `event_id`."
  @type pdu :: map()

  @doc """
  Record a new room and its first events (the create event first), in one
  write. `{:error, :exists}` if a room with that ID is already here.
  """
  @spec create_room(String.t(), String.t(), String.t(), [pdu()]) :: :ok | {:error, term()}
  def create_room(room_id, version, creator, [_ | _] = pdus) do
    room = MatrixRoom.changeset(%MatrixRoom{}, %{room_id: room_id, version: version, creator: creator})

    case write([{:insert, {:room, room}} | steps(room_id, pdus, %{}, %{})]) do
      {:error, {:room, _}} -> {:error, :exists}
      other -> other
    end
  end

  @doc """
  Record events the room has accepted, in order, and the state they change.
  `txns` gives the client transaction ID of an event a local client sent
  (`event_id => "device/txnId"`).
  """
  @spec append(String.t(), [pdu()], %{optional(String.t()) => String.t()}) :: :ok | {:error, term()}
  def append(room_id, pdus, txns \\ %{}) when is_list(pdus) do
    write(steps(room_id, pdus, state_rows(room_id, pdus), txns))
  end

  defp write(steps) do
    case Repo.write_batch(steps) do
      {:ok, _} -> :ok
      {:error, step, what} -> {:error, {step, what}}
    end
  end

  # One insert per event; per `{type, state_key}`, the state record moved to
  # the last event that holds it (or made, if the room has none yet).
  defp steps(room_id, pdus, rows, txns) do
    events =
      pdus
      |> Enum.with_index()
      |> Enum.map(fn {pdu, i} ->
        {:insert, {{:event, i}, event_changeset(room_id, pdu, txns[pdu["event_id"]])}}
      end)

    state =
      pdus
      |> Enum.filter(&is_binary(&1["state_key"]))
      |> Map.new(&{{&1["type"], &1["state_key"]}, &1})
      |> Enum.map(fn {{type, key} = at, pdu} ->
        membership = membership(pdu)

        case Map.fetch(rows, at) do
          {:ok, row} ->
            {:update, {{:state, at}, MatrixState.move_changeset(row, pdu["event_id"], membership)}}

          :error ->
            attrs = %{
              room_id: room_id,
              event_type: type,
              state_key: key,
              event_id: pdu["event_id"],
              membership: membership
            }

            {:insert, {{:state, at}, MatrixState.changeset(%MatrixState{}, attrs)}}
        end
      end)

    events ++ state
  end

  defp event_changeset(room_id, pdu, txn) do
    MatrixEvent.changeset(%MatrixEvent{}, %{
      txn: txn,
      event_id: pdu["event_id"],
      room_id: room_id,
      event_type: pdu["type"],
      state_key: pdu["state_key"],
      sender: pdu["sender"],
      depth: pdu["depth"],
      pdu: pdu
    })
  end

  defp membership(%{"type" => "m.room.member", "content" => %{"membership" => m}}) when is_binary(m),
    do: m

  defp membership(_pdu), do: nil

  # The state records the given events would move.
  defp state_rows(room_id, pdus) do
    case pdus |> Enum.filter(&is_binary(&1["state_key"])) |> Enum.map(& &1["type"]) |> Enum.uniq() do
      [] ->
        %{}

      types ->
        from(s in MatrixState, where: s.room_id == ^room_id and s.event_type in ^types)
        |> Repo.all()
        |> Map.new(&{{&1.event_type, &1.state_key}, &1})
    end
  end

  @doc "The room, or nil."
  @spec room(String.t()) :: %MatrixRoom{} | nil
  def room(room_id), do: Repo.one(from r in MatrixRoom, where: r.room_id == ^room_id)

  @doc "The room's current state: `{type, state_key}` to its event."
  @spec state(String.t()) :: %{optional({String.t(), String.t()}) => pdu()}
  def state(room_id) do
    ids = Repo.all(from s in MatrixState, where: s.room_id == ^room_id, select: s.event_id)

    from(e in MatrixEvent, where: e.event_id in ^ids)
    |> Repo.all()
    |> Map.new(&{{&1.event_type, &1.state_key}, &1.pdu})
  end

  @doc "The room's newest event, or nil: what the next event follows."
  @spec latest(String.t()) :: pdu() | nil
  def latest(room_id) do
    from(e in MatrixEvent, where: e.room_id == ^room_id, order_by: [desc: e.id], limit: 1)
    |> Repo.one()
    |> case do
      nil -> nil
      event -> event.pdu
    end
  end

  @doc "The event, or nil."
  @spec event(String.t()) :: %MatrixEvent{} | nil
  def event(event_id), do: Repo.one(from e in MatrixEvent, where: e.event_id == ^event_id)

  @doc """
  The event `sender` already sent to `room_id` under this transaction ID, or
  nil.
  """
  @spec event_by_txn(String.t(), String.t(), String.t()) :: %MatrixEvent{} | nil
  def event_by_txn(room_id, sender, txn) do
    Repo.one(
      from e in MatrixEvent,
        where: e.room_id == ^room_id and e.sender == ^sender and e.txn == ^txn,
        limit: 1
    )
  end

  @doc """
  Every room `user_id` has a membership in now, with it (`"join"`,
  `"invite"`, `"leave"`, `"ban"`, `"knock"`) and the event that set it.
  """
  @spec memberships(String.t()) :: [{String.t(), String.t(), String.t()}]
  def memberships(user_id) do
    Repo.all(
      from s in MatrixState,
        where: s.event_type == "m.room.member" and s.state_key == ^user_id,
        select: {s.room_id, s.membership, s.event_id}
    )
  end

  @doc "The events, by ID, in no order."
  @spec events([String.t()]) :: [%MatrixEvent{}]
  def events([]), do: []
  def events(event_ids), do: Repo.all(from e in MatrixEvent, where: e.event_id in ^event_ids)

  @doc "The rooms `user_id` is joined to now."
  @spec joined_rooms(String.t()) :: [String.t()]
  def joined_rooms(user_id) do
    Repo.all(
      from s in MatrixState,
        where:
          s.event_type == "m.room.member" and s.state_key == ^user_id and s.membership == "join",
        select: s.room_id
    )
  end

  @doc """
  The events of `room_ids` stored after the record `after` (nil: from the
  start), oldest first, at most `limit`. The stream `/sync` reads.
  """
  @spec events_after([String.t()], Ecto.UUID.t() | nil, pos_integer()) :: [%MatrixEvent{}]
  def events_after([], _after, _limit), do: []

  def events_after(room_ids, after_id, limit) do
    from(e in MatrixEvent, where: e.room_id in ^room_ids, order_by: [asc: e.id], limit: ^limit)
    |> since(after_id)
    |> Repo.all()
  end

  @doc """
  The events of `room_id` stored before the record `before` (nil: from the
  newest), newest first, at most `limit`. What `/messages` reads backwards.
  """
  @spec events_before(String.t(), Ecto.UUID.t() | nil, pos_integer()) :: [%MatrixEvent{}]
  def events_before(room_id, before_id, limit) do
    q = from(e in MatrixEvent, where: e.room_id == ^room_id, order_by: [desc: e.id], limit: ^limit)
    if before_id, do: Repo.all(where(q, [e], e.id < ^before_id)), else: Repo.all(q)
  end

  defp since(q, nil), do: q
  defp since(q, after_id), do: where(q, [e], e.id > ^after_id)

  @doc "Keep `event_id` only as its redaction leaves it."
  @spec redact(String.t(), pdu()) :: :ok | {:error, :not_found}
  def redact(event_id, redacted_pdu) do
    case event(event_id) do
      nil ->
        {:error, :not_found}

      event ->
        {:ok, _} = Repo.update(MatrixEvent.redact_changeset(event, redacted_pdu))
        :ok
    end
  end

  # ── account data ────────────────────────────────────────────────────────

  @doc """
  A user's account data of this type, for the account (`room_id` "") or for
  one room, or nil.
  """
  @spec account_data(String.t(), String.t(), String.t()) :: %MatrixAccountData{} | nil
  def account_data(user_id, room_id, type) do
    Repo.one(
      from a in MatrixAccountData,
        where: a.user_id == ^user_id and a.room_id == ^room_id and a.data_type == ^type
    )
  end

  @doc """
  All of a user's account data, the account's and the rooms'. A user keeps
  a few dozen kinds at most, so `/sync` reads them all and keeps what is
  past its token.
  """
  @spec account_data(String.t()) :: [%MatrixAccountData{}]
  def account_data(user_id), do: Repo.all(from a in MatrixAccountData, where: a.user_id == ^user_id)

  @doc """
  Keep `content` as the user's account data of this type, in place of what
  was there, at a new place in the stream. Two writes at once: the later
  one stands.
  """
  @spec put_account_data(String.t(), String.t(), String.t(), map(), pos_integer()) :: :ok
  def put_account_data(user_id, room_id, type, content, tries \\ 2) when is_map(content) do
    stream = Ecto.UUID.generate(version: 7, precision: :monotonic)

    case account_data(user_id, room_id, type) do
      nil ->
        attrs = %{user_id: user_id, room_id: room_id, data_type: type, content: content, stream: stream}

        case Repo.insert(MatrixAccountData.changeset(%MatrixAccountData{}, attrs)) do
          {:ok, _} -> :ok
          # someone made it between the read and the insert
          {:error, _} when tries > 1 -> put_account_data(user_id, room_id, type, content, tries - 1)
          {:error, changeset} -> raise "account data not kept: #{inspect(changeset.errors)}"
        end

      row ->
        {:ok, _} = Repo.update(MatrixAccountData.content_changeset(row, content, stream))
        :ok
    end
  end
end
