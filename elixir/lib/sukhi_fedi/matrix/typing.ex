# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Typing do
  @moduledoc """
  Who is typing in which room: kept in memory only (a table this process
  owns), as it is worth nothing a minute later. Local to the node, as the
  room processes and `SukhiFedi.Matrix.Wake` are.

  Each room has a place in the sync stream: a UUIDv7 made when someone
  starts or stops typing there, or the moment a notice ran out, whichever
  is later. `/sync` gives a room's typists when that place is past its
  token, so a client also hears that someone stopped because their time
  ran out. A notice lasts as long as the client asked, at most two minutes.
  """

  use GenServer

  @table __MODULE__
  @max_ms 120_000
  @sweep_ms 60_000

  @doc "The table's owner, for the addon's supervision tree."
  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "`user_id` is typing in `room_id` for `ms` more milliseconds, or (`:stop`) has stopped."
  @spec set(String.t(), String.t(), non_neg_integer() | :stop) :: :ok
  def set(room_id, user_id, :stop) do
    :ets.delete(@table, {:user, room_id, user_id})
    touch(room_id, fresh())
  end

  def set(room_id, user_id, ms) when is_integer(ms) and ms >= 0 do
    :ets.insert(@table, {{:user, room_id, user_id}, now() + min(ms, @max_ms)})
    touch(room_id, fresh())
  end

  @doc """
  The rooms among `room_ids` whose typists changed after the token `since`
  (all with someone typing, `since` nil), each with who is typing now and
  its place in the stream.
  """
  @spec changed([String.t()], String.t() | nil) :: %{String.t() => {[String.t()], String.t()}}
  def changed(room_ids, since) do
    now = now()

    for room_id <- room_ids,
        {typing, at} <- [room(room_id, now)],
        at != nil,
        if(since, do: at > since, else: typing != []),
        into: %{},
        do: {room_id, {typing, at}}
  end

  defp room(room_id, now) do
    entries = :ets.match_object(@table, {{:user, room_id, :_}, :_})
    {live, done} = Enum.split_with(entries, fn {_, until} -> until > now end)

    ran_out = done |> Enum.map(fn {_, until} -> stamp(until) end) |> Enum.max(fn -> nil end)

    touched =
      case :ets.lookup(@table, {:room, room_id}) do
        [{_, at}] -> at
        [] -> nil
      end

    at = [touched, ran_out] |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)
    {Enum.map(live, fn {{:user, _, user}, _} -> user end) |> Enum.sort(), at}
  end

  defp touch(room_id, at) do
    case :ets.lookup(@table, {:room, room_id}) do
      [{_, kept}] when kept >= at -> :ok
      _ -> :ets.insert(@table, {{:room, room_id}, at})
    end

    :ok
  end

  # A UUIDv7 for the millisecond `ms`, the lowest of that millisecond: it
  # sorts among the sync tokens made then.
  defp stamp(ms) do
    {:ok, uuid} = Ecto.UUID.load(<<ms::48, 7::4, 0::12, 2::2, 0::62>>)
    uuid
  end

  # A change is placed as the sync tokens are, after any made before it.
  defp fresh, do: Ecto.UUID.generate(version: 7, precision: :monotonic)

  defp now, do: System.system_time(:millisecond)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true, read_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, nil}
  end

  # Notices that ran out are folded into their room's place in the stream,
  # then forgotten, so the table holds only who is typing.
  @impl true
  def handle_info(:sweep, st) do
    now = now()

    for {{:user, room_id, _}, until} = entry <- :ets.match_object(@table, {{:user, :_, :_}, :_}), until <= now do
      touch(room_id, stamp(until))
      :ets.delete_object(@table, entry)
    end

    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, st}
  end
end
