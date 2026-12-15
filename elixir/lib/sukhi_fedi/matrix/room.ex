# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Room do
  @moduledoc """
  One process per room, holding its current state and its newest event, so
  the events of a room are made one at a time, each on the state the one
  before left (plan §2, `Matrix.Room`). Started on the first event sent to
  the room, stopped after a while with nothing to do; what it holds is in the
  store (`SukhiFedi.Matrix.Store`) and read again when it starts.

  Stage 2: only this server's users send, so a room's events form one line
  and no state needs resolving. Who may send as whom is the client API's
  question, asked before this.
  """
  use GenServer

  alias SukhiFedi.Matrix
  alias SukhiFedi.Matrix.{ServerKeys, Store, Wake}
  alias SukhiFedi.Matrix.Room.Events

  @registry SukhiFedi.Matrix.RoomRegistry
  @supervisor SukhiFedi.Matrix.RoomSupervisor
  @idle_ms 10 * 60 * 1000

  @doc """
  What the addon supervises: the registry of room processes, their
  supervisor, where `/sync` waits for them (`SukhiFedi.Matrix.Wake`), and
  who is typing (`SukhiFedi.Matrix.Typing`).
  """
  @spec children() :: [Supervisor.child_spec() | {module(), term()}]
  def children do
    [
      {Registry, keys: :unique, name: @registry},
      {DynamicSupervisor, name: @supervisor, strategy: :one_for_one},
      Wake,
      SukhiFedi.Matrix.Typing
    ]
  end

  @doc "This server's name and signing key (what signs unless a test gives another)."
  @spec signer() :: {String.t(), Polyjuice.Util.SigningKey.t()}
  def signer, do: {Matrix.server_name(), ServerKeys.signing_key()}

  @doc """
  Make a room. `opts`: `:version` (`Events.default_version/0` unasked),
  `:preset` (`"private_chat"` unasked, or `"public_chat"`), `:name`,
  `:topic`, `:alias` (its canonical alias), `:invite` (user IDs),
  `:creator_profile` (`displayname` and `avatar_url`, what the creator's
  join carries), `:signer`.
  """
  @spec create(String.t(), keyword()) ::
          {:ok, String.t()} | {:error, :unsupported_version | :forbidden | :unsealable | term()}
  def create(creator, opts \\ []) do
    version = Keyword.get(opts, :version, Events.default_version())
    signer = Keyword.get(opts, :signer, &signer/0)
    now = System.system_time(:millisecond)

    with true <- version in Events.versions() || {:error, :unsupported_version},
         {:ok, room_id, create} <-
           Events.create(version, creator, %{}, signer, now, localpart()),
         {:ok, pdus} <- first_events(version, room_id, create, creator, opts, signer, now),
         :ok <- Store.create_room(room_id, version, creator, pdus) do
      Wake.ring([creator | Keyword.get(opts, :invite, [])])
      {:ok, room_id}
    end
  end

  # The state a new room starts with, each event made on the one before.
  defp first_events(version, room_id, create, creator, opts, signer, now) do
    preset = Keyword.get(opts, :preset, "private_chat")

    wanted =
      [
        creator_join(creator, opts[:creator_profile] || %{}),
        fields("m.room.power_levels", creator, power_levels(version, creator)),
        fields("m.room.join_rules", creator, %{
          "join_rule" => if(preset == "public_chat", do: "public", else: "invite")
        }),
        fields("m.room.history_visibility", creator, %{"history_visibility" => "shared"})
      ] ++
        optional("m.room.name", creator, "name", opts[:name]) ++
        optional("m.room.topic", creator, "topic", opts[:topic]) ++
        optional("m.room.canonical_alias", creator, "alias", opts[:alias]) ++
        Enum.map(Keyword.get(opts, :invite, []), &member(creator, &1, "invite"))

    state0 = Events.put_state(%{}, create)

    Enum.reduce_while(wanted, {:ok, [create], state0}, fn f, {:ok, [latest | _] = acc, state} ->
      case Events.next(version, room_id, state, latest, f, signer, now) do
        {:ok, pdu} -> {:cont, {:ok, [pdu | acc], Events.put_state(state, pdu)}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, pdus, _state} -> {:ok, Enum.reverse(pdus)}
      error -> error
    end
  end

  defp creator_join(creator, profile),
    do: fields("m.room.member", creator, Map.put(profile, "membership", "join"), creator)

  defp member(sender, target, membership),
    do: fields("m.room.member", sender, %{"membership" => membership}, target)

  defp fields(type, sender, content, key \\ ""),
    do: %{"type" => type, "sender" => sender, "content" => content, "state_key" => key}

  defp optional(_type, _sender, _field, nil), do: []
  defp optional(type, sender, field, value), do: [fields(type, sender, %{field => value})]

  # From room version 12 the creator's power is above any number, and may not
  # be written in the power levels.
  defp power_levels(version, creator) do
    users = if version == "12", do: %{}, else: %{creator => 100}

    %{
      "users" => users,
      "users_default" => 0,
      "events" => %{
        "m.room.name" => 50,
        "m.room.power_levels" => 100,
        "m.room.history_visibility" => 100,
        "m.room.canonical_alias" => 50,
        "m.room.avatar" => 50,
        "m.room.tombstone" => 100,
        "m.room.server_acl" => 100,
        "m.room.encryption" => 100
      },
      "events_default" => 0,
      "state_default" => 50,
      "ban" => 50,
      "kick" => 50,
      "redact" => 50,
      "invite" => 0
    }
  end

  # 18 letters, as Synapse makes them; only the part before ':' of a room ID
  # before version 12.
  defp localpart do
    alphabet = ~c"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
    for _ <- 1..18, into: "", do: <<Enum.random(alphabet)>>
  end

  @doc """
  Put an event into the room: `fields` has `type`, `sender`, `content`, and
  `state_key` for state. A redaction (`m.room.redaction`, naming the event in
  `content.redacts`) also takes that event's content out, if its sender may.

  `fields["txn"]`, when a local client sent it, is its transaction ID
  (`device/txnId`): sent again, the answer is the event the first send made,
  and nothing new is made. It is checked here, in the room's one process, so
  two retries racing each other make one event.
  """
  @spec submit(String.t(), map(), Events.signer()) ::
          {:ok, String.t()} | {:error, :not_found | :forbidden | :unsealable | term()}
  def submit(room_id, fields, signer \\ &signer/0) do
    call(room_id, {:send, fields, signer, System.system_time(:millisecond)})
  end

  @doc "The room's current state, as its process holds it."
  @spec state(String.t()) :: {:ok, Events.state()} | {:error, :not_found}
  def state(room_id), do: call(room_id, :state)

  # A process that stopped for idleness just as the call reached it handled
  # nothing: ask a new one, once.
  defp call(room_id, message, tries \\ 2) do
    with {:ok, pid} <- process(room_id), do: GenServer.call(pid, message)
  catch
    :exit, {reason, _} when reason in [:noproc, :normal] and tries > 1 ->
      call(room_id, message, tries - 1)
  end

  defp process(room_id) do
    case Registry.lookup(@registry, room_id) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        case DynamicSupervisor.start_child(@supervisor, {__MODULE__, room_id}) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, :not_found} -> {:error, :not_found}
        end
    end
  end

  def child_spec(room_id),
    do: %{id: {__MODULE__, room_id}, start: {__MODULE__, :start_link, [room_id]}, restart: :temporary}

  def start_link(room_id),
    do: GenServer.start_link(__MODULE__, room_id, name: {:via, Registry, {@registry, room_id}})

  @impl true
  def init(room_id) do
    case Store.room(room_id) do
      nil ->
        {:stop, :not_found}

      room ->
        st = %{
          room_id: room_id,
          version: room.version,
          state: Store.state(room_id),
          latest: Store.latest(room_id)
        }

        {:ok, st, @idle_ms}
    end
  end

  @impl true
  def handle_call(:state, _from, st), do: {:reply, {:ok, st.state}, st, @idle_ms}

  def handle_call({:send, fields, signer, now}, _from, st) do
    case sent_before(st.room_id, fields) do
      nil -> make(fields, signer, now, st)
      event_id -> {:reply, {:ok, event_id}, st, @idle_ms}
    end
  end

  defp sent_before(room_id, %{"txn" => txn, "sender" => sender}) when is_binary(txn) do
    case Store.event_by_txn(room_id, sender, txn) do
      nil -> nil
      event -> event.event_id
    end
  end

  defp sent_before(_room_id, _fields), do: nil

  defp make(fields, signer, now, st) do
    with {:ok, pdu} <- Events.next(st.version, st.room_id, st.state, st.latest, fields, signer, now),
         :ok <- Store.append(st.room_id, [pdu], txn_of(fields, pdu)) do
      st = redact(%{st | latest: pdu, state: Events.put_state(st.state, pdu)}, pdu)
      Wake.ring(listeners(st.state, pdu))
      {:reply, {:ok, pdu["event_id"]}, st, @idle_ms}
    else
      error -> {:reply, error, st, @idle_ms}
    end
  end

  defp txn_of(%{"txn" => txn}, pdu) when is_binary(txn), do: %{pdu["event_id"] => txn}
  defp txn_of(_fields, _pdu), do: %{}

  # Who a new event is news to: everyone joined or invited, and whoever a
  # membership event is about (the one who just left, or was let in).
  defp listeners(state, pdu) do
    members =
      for {{"m.room.member", user}, %{"content" => %{"membership" => m}}} <- state,
          m in ["join", "invite"],
          do: user

    case pdu do
      %{"type" => "m.room.member", "state_key" => target} -> [target | members]
      _ -> members
    end
  end

  @impl true
  def handle_info(:timeout, st), do: {:stop, :normal, st}

  # A redaction that names an event of this room which its sender may take
  # out: the kept event loses its content, in the store and, if it holds
  # state now, in the state. Anything else stays as it was (the redaction
  # itself is still in the room, as the spec has it).
  defp redact(st, %{"type" => "m.room.redaction", "sender" => sender} = redaction) do
    with id when is_binary(id) <- Events.redacts(redaction),
         %{room_id: room_id, pdu: target} <- Store.event(id),
         true <- room_id == st.room_id,
         true <- Events.may_redact?(st.version, sender, target, st.state) do
      kept = Events.redacted(st.version, target, redaction)
      :ok = Store.redact(id, kept)
      %{st | state: replace_held(st.state, kept)}
    else
      _ -> st
    end
  end

  defp redact(st, _pdu), do: st

  defp replace_held(state, %{"type" => type, "state_key" => key, "event_id" => id} = kept) do
    case state do
      %{{^type, ^key} => %{"event_id" => ^id}} -> Map.put(state, {type, key}, kept)
      _ -> state
    end
  end

  defp replace_held(state, _kept), do: state
end
