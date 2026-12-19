# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Client.Ephemeral do
  @moduledoc """
  What a room's members tell each other that is not an event of the room:
  who is typing (`SukhiFedi.Matrix.Typing`, in memory) and how far each has
  read (receipts, `SukhiFedi.Matrix.Store.Receipts`), and the read marker,
  which is the user's own room account data `m.fully_read`. Each function
  answers `{status, body}`, as `SukhiFedi.Matrix.Client`'s do.

  Every endpoint here is for the caller's own place in a room they are
  joined to: that is checked here, once, before anything is kept. Whatever
  is kept rings the `/sync`s of whoever will see it
  (`SukhiFedi.Matrix.Wake`): the room's members, or the user alone for a
  private receipt and the read marker.

  `/sync` gives these as the joined rooms' `ephemeral` events: `m.typing`
  when who is typing changed, and `m.receipt` with the receipts that moved,
  a private receipt only to its owner.
  """

  alias SukhiFedi.Matrix.{Room, Store, Typing, Wake}
  alias SukhiFedi.Matrix.Client.Auth
  alias SukhiFedi.Matrix.Store.Receipts

  @type reply :: {pos_integer(), map()}

  @typing_ms 30_000
  @receipts ["m.read", "m.read.private"]
  @fully_read "m.fully_read"

  # ── typing ──────────────────────────────────────────────────────────────

  @doc "`PUT /rooms/{roomId}/typing/{userId}`: `typing`, and for how long (`timeout`, ms)."
  @spec typing(Auth.t(), String.t(), String.t(), map()) :: reply()
  def typing(%Auth{} = who, room_id, user_id, body) do
    with :ok <- own(who, user_id),
         {:ok, how} <- typing_body(body),
         {:ok, members} <- joined(who, room_id) do
      :ok = Typing.set(room_id, who.user_id, how)
      Wake.ring(members)
      {200, %{}}
    end
  end

  defp typing_body(%{"typing" => false}), do: {:ok, :stop}

  defp typing_body(%{"typing" => true} = body) do
    case Map.get(body, "timeout", @typing_ms) do
      ms when is_integer(ms) and ms >= 0 -> {:ok, ms}
      _ -> error(400, "M_INVALID_PARAM", "timeout must be a number of milliseconds")
    end
  end

  defp typing_body(_), do: error(400, "M_BAD_JSON", "typing must be true or false")

  # ── receipts and the read marker ────────────────────────────────────────

  @doc "`POST /rooms/{roomId}/receipt/{receiptType}/{eventId}`, with an optional `thread_id`."
  @spec receipt(Auth.t(), String.t(), String.t(), String.t(), map()) :: reply()
  def receipt(%Auth{} = who, room_id, type, event_id, body) do
    with :ok <- receipt_type(type),
         {:ok, thread_id} <- thread(type, body["thread_id"]),
         {:ok, members} <- joined(who, room_id),
         {:ok, record} <- in_room(event_id, room_id) do
      mark(who, room_id, members, {type, thread_id, record})
      {200, %{}}
    end
  end

  @doc """
  `POST /rooms/{roomId}/read_markers`: the read marker (`m.fully_read`)
  and the receipts (`m.read`, `m.read.private`) at once. Each is checked
  before any is kept.
  """
  @spec read_markers(Auth.t(), String.t(), map()) :: reply()
  def read_markers(%Auth{} = who, room_id, body) do
    with {:ok, members} <- joined(who, room_id),
         {:ok, marks} <- marks(room_id, body) do
      Enum.each(marks, &mark(who, room_id, members, &1))
      {200, %{}}
    end
  end

  defp marks(room_id, body) do
    Enum.reduce_while([@fully_read | @receipts], {:ok, []}, fn type, {:ok, acc} ->
      case body[type] do
        nil ->
          {:cont, {:ok, acc}}

        event_id when is_binary(event_id) ->
          case in_room(event_id, room_id) do
            {:ok, record} -> {:cont, {:ok, [{type, "", record} | acc]}}
            err -> {:halt, err}
          end

        _ ->
          {:halt, error(400, "M_INVALID_PARAM", "#{type} must be an event ID")}
      end
    end)
  end

  defp mark(who, room_id, _members, {@fully_read, _, record}) do
    :ok = Store.put_account_data(who.user_id, room_id, @fully_read, %{"event_id" => record.event_id})
    Wake.ring([who.user_id])
  end

  defp mark(who, room_id, members, {type, thread_id, record}) do
    ts = System.system_time(:millisecond)

    case Receipts.put(room_id, who.user_id, type, thread_id, record.event_id, record.id, ts) do
      :ok when type == "m.read.private" -> Wake.ring([who.user_id])
      :ok -> Wake.ring(members)
      :old -> :ok
    end
  end

  defp receipt_type(type) when type in [@fully_read | @receipts], do: :ok
  defp receipt_type(_), do: error(400, "M_INVALID_PARAM", "Unknown receipt type")

  # A receipt is on the whole room (""), on the room's main timeline
  # ("main"), or in the thread whose root is that event.
  defp thread(_type, nil), do: {:ok, ""}
  defp thread(@fully_read, _), do: error(400, "M_INVALID_PARAM", "The read marker is not in a thread")
  defp thread(_type, "main"), do: {:ok, "main"}
  defp thread(_type, "$" <> _ = root), do: {:ok, root}
  defp thread(_type, _), do: error(400, "M_INVALID_PARAM", "thread_id must be main or an event ID")

  defp in_room(event_id, room_id) do
    case Store.event(event_id) do
      %{room_id: ^room_id} = record -> {:ok, record}
      _ -> error(404, "M_NOT_FOUND", "No such event in this room")
    end
  end

  # ── sync ────────────────────────────────────────────────────────────────

  @doc """
  The `ephemeral` events `/sync` gives, by room: among `room_ids`, the
  rooms whose typists or receipts changed after `since` (all of them,
  `since` nil). Also the newest place in the stream among them, or nil.
  """
  @spec for_sync(Auth.t(), [String.t()], String.t() | nil) :: {%{String.t() => [map()]}, String.t() | nil}
  def for_sync(%Auth{} = who, room_ids, since) do
    typing = Typing.changed(room_ids, since)

    receipts =
      room_ids
      |> Receipts.receipts(since)
      |> Enum.filter(&(&1.receipt_type == "m.read" or &1.user_id == who.user_id))
      |> Enum.group_by(& &1.room_id)

    by_room =
      for room_id <- Enum.uniq(Map.keys(typing) ++ Map.keys(receipts)), into: %{} do
        typing_event =
          case typing[room_id] do
            {users, _at} -> [%{"type" => "m.typing", "content" => %{"user_ids" => users}}]
            nil -> []
          end

        receipt_event =
          case receipts[room_id] do
            nil -> []
            rows -> [%{"type" => "m.receipt", "content" => receipt_content(rows)}]
          end

        {room_id, typing_event ++ receipt_event}
      end

    stamps =
      Enum.map(Map.values(typing), &elem(&1, 1)) ++
        Enum.map(Enum.concat(Map.values(receipts)), & &1.stream)

    {by_room, Enum.max(stamps, fn -> nil end)}
  end

  # {event_id: {type: {user_id: {ts, thread_id?}}}}
  defp receipt_content(rows) do
    Enum.reduce(rows, %{}, fn row, acc ->
      read = if row.thread_id == "", do: %{"ts" => row.ts}, else: %{"ts" => row.ts, "thread_id" => row.thread_id}
      put_in(acc, [Access.key(row.event_id, %{}), Access.key(row.receipt_type, %{}), row.user_id], read)
    end)
  end

  # ── shared ──────────────────────────────────────────────────────────────

  # The room's joined members, when the caller is one of them.
  defp joined(%Auth{user_id: user}, room_id) do
    case Room.state(room_id) do
      {:ok, state} ->
        members = for {{"m.room.member", m}, %{"content" => %{"membership" => "join"}}} <- state, do: m
        if user in members, do: {:ok, members}, else: error(403, "M_FORBIDDEN", "You are not joined to this room")

      {:error, :not_found} ->
        error(404, "M_NOT_FOUND", "Unknown room")
    end
  end

  defp own(%Auth{user_id: user_id}, user_id), do: :ok
  defp own(_who, _user_id), do: error(403, "M_FORBIDDEN", "You can only say that you are typing")

  defp error(status, errcode, message), do: {status, %{"errcode" => errcode, "error" => message}}
end
