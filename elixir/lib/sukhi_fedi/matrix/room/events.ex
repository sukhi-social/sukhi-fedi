# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Room.Events do
  @moduledoc """
  Making the next event of a room this server's users are in: what it
  follows, which events authorise it, its seal, and whether the rules let it
  in. Pure — the state, the newest event, the time and the signer come in.

  Every event made here passes `SukhiFedi.Matrix.Rules.check/2` against the
  state it is added to, or it is not made. `SukhiFedi.Matrix.Room` is what
  calls this, one event at a time per room.

  https://spec.matrix.org/v1.16/server-server-api/#auth-events-selection
  """

  alias Polyjuice.Util.RoomVersion
  alias SukhiFedi.Matrix.{Pdu, Rules}

  @typedoc """
  Gives the server name and the key its events are signed with. A function,
  so the key is fetched where it is used and never travels in a message
  (a crash report shows a process's last message).
  """
  @type signer :: (-> {String.t(), Polyjuice.Util.SigningKey.t()})

  @type state :: Rules.state()

  # The room versions a room made here may have, and the one it gets unasked.
  @versions ~w(10 11 12)
  @default_version "12"

  @doc "The room versions this server makes rooms in."
  @spec versions() :: [String.t()]
  def versions, do: @versions

  @doc "The room version of a room made without asking for one."
  @spec default_version() :: String.t()
  def default_version, do: @default_version

  @doc """
  A new room's create event, sealed and checked, and the room's ID. Before
  room version 12 the ID is made here (`localpart` is its random part);
  from 12 it is the create event's own.
  """
  @spec create(String.t(), String.t(), map(), signer(), integer(), String.t()) ::
          {:ok, String.t(), Pdu.event()} | {:error, :forbidden | :unsealable}
  def create(version, creator, content, signer, now, localpart) do
    {server, _key} = signer.()

    content = Map.put(content, "room_version", version)
    # before room version 11 the create event names its creator in its content
    content = if version in ~w(11 12), do: content, else: Map.put(content, "creator", creator)

    fields =
      %{
        "type" => "m.room.create",
        "state_key" => "",
        "sender" => creator,
        "content" => content,
        "origin_server_ts" => now,
        "depth" => 1,
        "prev_events" => [],
        "auth_events" => []
      }
      |> with_room_id(version, "!" <> localpart <> ":" <> server)

    with {:ok, pdu} <- seal(version, fields, signer),
         :allowed <- check(pdu, %{}) do
      {:ok, Pdu.room_id(version, pdu), pdu}
    end
  end

  defp with_room_id(fields, "12", _room_id), do: fields
  defp with_room_id(fields, _version, room_id), do: Map.put(fields, "room_id", room_id)

  @doc """
  The event that follows `latest` in the room, made from `fields` (`type`,
  `sender`, `content`, and `state_key` for state), sealed, and checked
  against `state`.
  """
  @spec next(String.t(), String.t(), state(), Pdu.event(), map(), signer(), integer()) ::
          {:ok, Pdu.event()} | {:error, :forbidden | :unsealable}
  def next(version, room_id, state, latest, fields, signer, now) do
    fields =
      fields
      |> Map.take(~w(type sender content state_key redacts))
      |> Map.merge(%{
        "room_id" => room_id,
        "origin_server_ts" => now,
        "depth" => latest["depth"] + 1,
        "prev_events" => [latest["event_id"]]
      })

    fields = Map.put(fields, "auth_events", auth_events(version, fields, state))

    with {:ok, pdu} <- seal(version, fields, signer),
         :allowed <- check(pdu, state) do
      {:ok, pdu}
    end
  end

  @doc "`state` with `pdu` in it, if `pdu` is state."
  @spec put_state(state(), Pdu.event()) :: state()
  def put_state(state, %{"type" => type, "state_key" => key} = pdu) when is_binary(key),
    do: Map.put(state, {type, key}, pdu)

  def put_state(state, _pdu), do: state

  @doc """
  The IDs of the events in `state` that authorise `event`: the create event
  (before room version 12), the power levels, the sender's membership; for a
  membership, the target's, and the join rules when joining, inviting or
  knocking, and the member who let a restricted join in.
  """
  @spec auth_events(String.t(), map(), state()) :: [String.t()]
  def auth_events(version, event, state) do
    keys =
      [{"m.room.power_levels", ""}, {"m.room.member", event["sender"]}] ++
        create_key(version) ++ member_keys(event)

    keys
    |> Enum.uniq()
    |> Enum.flat_map(fn key ->
      case state do
        %{^key => %{"event_id" => id}} -> [id]
        _ -> []
      end
    end)
  end

  defp create_key("12"), do: []
  defp create_key(_version), do: [{"m.room.create", ""}]

  defp member_keys(%{"type" => "m.room.member", "state_key" => target, "content" => content}) do
    membership = content["membership"]
    join_rules = if membership in ~w(join invite knock), do: [{"m.room.join_rules", ""}], else: []

    via =
      case content do
        %{"join_authorised_via_users_server" => user} when is_binary(user) -> [{"m.room.member", user}]
        _ -> []
      end

    [{"m.room.member", target}] ++ join_rules ++ via
  end

  defp member_keys(_event), do: []

  @doc """
  May `sender` take `target` out of the room's history? Its own sender may,
  and so may anyone at the room's redact level. The rules let any redaction
  in (room version 3 on); this is the check before it is applied.
  """
  @spec may_redact?(String.t(), String.t(), Pdu.event(), state()) :: boolean()
  def may_redact?(_version, sender, %{"sender" => sender}, _state), do: true

  def may_redact?(version, sender, _target, state) do
    module = RoomVersion.safe_module_for_room_ver(version)
    RoomVersion.Authorization.has_power?(module, sender, "redact", false, state)
  end

  @doc """
  Has `user` the power the room asks for setting state of `type`? Read as
  the room version reads it (from version 12 the creators are above any
  level). The rules decide whether a state event may enter; this is for
  what is kept beside the room and answers to the same levels, such as
  its aliases and its place in the room directory.
  """
  @spec may_set_state?(String.t(), String.t(), String.t(), state()) :: boolean()
  def may_set_state?(version, user, type, state) do
    module = RoomVersion.safe_module_for_room_ver(version)
    RoomVersion.Authorization.has_power?(module, user, type, true, state)
  end

  @doc "What is kept of `pdu` once `redaction` took it out, under the room's version."
  @spec redacted(String.t(), Pdu.event(), Pdu.event()) :: Pdu.event()
  def redacted(version, pdu, redaction) do
    {:ok, kept} = RoomVersion.redact(version, pdu)
    Map.put(kept, "unsigned", %{"redacted_because" => redaction})
  end

  @doc "The event a redaction takes out: in its content from room version 11, beside it before."
  @spec redacts(Pdu.event()) :: String.t() | nil
  def redacts(%{"content" => %{"redacts" => id}}) when is_binary(id), do: id
  def redacts(%{"redacts" => id}) when is_binary(id), do: id
  def redacts(_pdu), do: nil

  defp seal(version, fields, signer) do
    {server, key} = signer.()

    case Pdu.seal(version, fields, server, key) do
      {:ok, pdu} -> {:ok, pdu}
      :error -> {:error, :unsealable}
    end
  end

  defp check(pdu, state) do
    case Rules.check(pdu, state) do
      :allowed -> :allowed
      :rejected -> {:error, :forbidden}
    end
  end
end
