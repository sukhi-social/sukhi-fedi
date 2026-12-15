# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Client do
  @moduledoc """
  The Client-Server API endpoints (stage 2e): what a Matrix client needs to
  make rooms, join them, talk in them and follow them. `SukhiFedi.Matrix.Plug`
  routes here after `SukhiFedi.Matrix.Client.Auth` has said who is calling;
  each function answers `{status, body}`.

  Whether an event may enter a room is never decided here: the room's process
  decides (`SukhiFedi.Matrix.Room`, through `SukhiFedi.Matrix.Rules`). What
  is decided here is what the API itself asks: that a user acts as
  themselves, reads only rooms they are joined to, and (until federation)
  invites only users of this server.

  Stream tokens (`since`, `next_batch`, `from`, `prev_batch`) are the stored
  events' record IDs, which sort by the time they were stored
  (`SukhiFedi.Views.MatrixEvent`).
  """

  alias SukhiFedi.Matrix
  alias SukhiFedi.Matrix.{AccountManagement, Room, Store, Wake}
  alias SukhiFedi.Matrix.Client.{AccountData, Auth, Directory, Ephemeral, Keys, Profile}
  alias SukhiFedi.Matrix.Room.Events

  @type reply :: {pos_integer(), map()}

  # The spec versions a client may hold us to. Clients check for the old ones
  # by name (matrix-js-sdk wants v1.1), so all are listed; v1.15 is the one
  # that brought the OAuth 2.0 API, which is how a client signs in here.
  @versions for n <- 1..15, do: "v1.#{n}"

  @sync_timeline 20
  @sync_batch 200
  @max_wait_ms 30_000
  @max_messages 100

  # Kept for an invited user: enough to show the invite (spec, "Stripped state").
  @invite_state ~w(m.room.create m.room.join_rules m.room.name m.room.avatar m.room.canonical_alias m.room.encryption)

  # ── no user needed ──────────────────────────────────────────────────────

  @spec versions() :: reply()
  def versions, do: {200, %{"versions" => @versions, "unstable_features" => %{}}}

  @doc "Where to sign in (Client-Server API, `GET /_matrix/client/v1/auth_metadata`)."
  @spec auth_metadata() :: reply()
  def auth_metadata do
    base = Matrix.client_base_url()

    {200,
     %{
       "issuer" => base <> "/",
       "authorization_endpoint" => base <> "/oauth/authorize",
       "token_endpoint" => base <> "/oauth/token",
       "revocation_endpoint" => base <> "/oauth/revoke",
       "registration_endpoint" => base <> registration_path(),
       "response_types_supported" => ["code"],
       "response_modes_supported" => ["query", "fragment"],
       "grant_types_supported" => ["authorization_code", "refresh_token"],
       "code_challenge_methods_supported" => ["S256"],
       "account_management_uri" => AccountManagement.page(),
       "account_management_actions_supported" => AccountManagement.actions()
     }}
  end

  @doc "Where `auth_metadata/0` says clients register (`SukhiFedi.Matrix.Plug` serves it)."
  @spec registration_path() :: String.t()
  def registration_path, do: "/_matrix/client/unstable/social.sukhi/oauth/register"

  # Signing in is OAuth's (`auth_metadata/0`); a client that asks the old
  # way is told there is nothing to sign in with here.
  @spec login_flows() :: reply()
  def login_flows, do: {200, %{"flows" => []}}

  # ── who, and what this server does ──────────────────────────────────────

  @spec whoami(Auth.t()) :: reply()
  def whoami(%Auth{} = who),
    do: {200, %{"user_id" => who.user_id, "device_id" => who.device_id, "is_guest" => false}}

  @spec capabilities(Auth.t()) :: reply()
  def capabilities(%Auth{}) do
    {200,
     %{
       "capabilities" => %{
         "m.room_versions" => %{
           "default" => Events.default_version(),
           "available" => Map.new(Events.versions(), &{&1, "stable"})
         },
         "m.change_password" => %{"enabled" => false},
         "m.set_displayname" => %{"enabled" => false},
         "m.set_avatar_url" => %{"enabled" => false},
         "m.3pid_changes" => %{"enabled" => false}
       }
     }}
  end

  # Filters are taken and not applied yet: every /sync answers in full.
  @spec put_filter(Auth.t(), String.t()) :: reply()
  def put_filter(%Auth{} = who, user_id) do
    if user_id == who.user_id, do: {200, %{"filter_id" => "0"}}, else: forbidden("Not your filter")
  end

  @spec get_filter(Auth.t(), String.t()) :: reply()
  def get_filter(%Auth{} = who, user_id) do
    if user_id == who.user_id, do: {200, %{}}, else: forbidden("Not your filter")
  end

  # ── rooms: making, joining, leaving ─────────────────────────────────────

  @spec create_room(Auth.t(), map()) :: reply()
  def create_room(%Auth{} = who, body) do
    with {:ok, invite} <- local_users(body["invite"] || []),
         :ok <- string_or_nil(body["name"], "name"),
         :ok <- string_or_nil(body["topic"], "topic"),
         :ok <- string_or_nil(body["room_version"], "room_version"),
         {:ok, room_alias} <- Directory.new_alias(body["room_alias_name"]) do
      opts = [
        version: body["room_version"] || Events.default_version(),
        preset: preset(body),
        name: body["name"],
        topic: body["topic"],
        invite: invite,
        alias: room_alias,
        creator_profile: Profile.own(who)
      ]

      case Room.create(who.user_id, opts) do
        {:ok, room_id} ->
          _ = Directory.name_new_room(room_alias, room_id, who.user_id)
          :ok = Directory.list_new_room(room_id, body["visibility"] == "public")
          {200, %{"room_id" => room_id}}

        {:error, :unsupported_version} -> error(400, "M_UNSUPPORTED_ROOM_VERSION", "Unsupported room version")
        {:error, _} -> error(500, "M_UNKNOWN", "The room could not be made")
      end
    end
  end

  # private_chat unless asked otherwise; a public room may be joined by anyone.
  defp preset(%{"preset" => "public_chat"}), do: "public_chat"
  defp preset(%{"preset" => p}) when is_binary(p), do: "private_chat"
  defp preset(%{"visibility" => "public"}), do: "public_chat"
  defp preset(_), do: "private_chat"

  @spec join(Auth.t(), String.t()) :: reply()
  def join(%Auth{} = who, "!" <> _ = room_id) do
    with {:ok, _} <- submit(room_id, member(who, who.user_id, "join")),
         do: {200, %{"room_id" => room_id}}
  end

  def join(%Auth{} = who, "#" <> _ = room_alias) do
    with {:ok, room_id} <- Directory.room_of(room_alias), do: join(who, room_id)
  end

  def join(%Auth{}, _), do: error(400, "M_INVALID_PARAM", "Not a room ID or alias")

  @spec leave(Auth.t(), String.t()) :: reply()
  def leave(%Auth{} = who, room_id) do
    with {:ok, _} <- submit(room_id, member(who, who.user_id, "leave")), do: {200, %{}}
  end

  @spec invite(Auth.t(), String.t(), map()) :: reply()
  def invite(%Auth{} = who, room_id, body) do
    with {:ok, [target]} <- local_users([body["user_id"]]),
         {:ok, _} <- submit(room_id, member(who, target, "invite")),
         do: {200, %{}}
  end

  @spec joined_rooms(Auth.t()) :: reply()
  def joined_rooms(%Auth{} = who), do: {200, %{"joined_rooms" => Store.joined_rooms(who.user_id)}}

  # ── sending ─────────────────────────────────────────────────────────────

  @spec send_event(Auth.t(), String.t(), String.t(), String.t(), map()) :: reply()
  def send_event(%Auth{} = who, room_id, type, txn_id, content) do
    fields = %{"type" => type, "sender" => who.user_id, "content" => content, "txn" => txn(who, txn_id)}
    with {:ok, event_id} <- submit(room_id, fields), do: {200, %{"event_id" => event_id}}
  end

  @spec put_state(Auth.t(), String.t(), String.t(), String.t(), map()) :: reply()
  def put_state(%Auth{} = who, room_id, type, state_key, content) do
    fields = %{"type" => type, "sender" => who.user_id, "content" => content, "state_key" => state_key}
    with {:ok, event_id} <- submit(room_id, fields), do: {200, %{"event_id" => event_id}}
  end

  # The event to take out goes in `content.redacts` (room version 11 on) and,
  # for version 10, at the top as well, where that version reads it.
  @spec redact(Auth.t(), String.t(), String.t(), String.t(), map()) :: reply()
  def redact(%Auth{} = who, room_id, event_id, txn_id, body) do
    content =
      case body["reason"] do
        reason when is_binary(reason) -> %{"redacts" => event_id, "reason" => reason}
        _ -> %{"redacts" => event_id}
      end

    fields = %{
      "type" => "m.room.redaction",
      "sender" => who.user_id,
      "content" => content,
      "txn" => txn(who, txn_id)
    }

    fields =
      case Store.room(room_id) do
        %{version: "10"} -> Map.put(fields, "redacts", event_id)
        _ -> fields
      end

    with {:ok, id} <- submit(room_id, fields), do: {200, %{"event_id" => id}}
  end

  defp txn(%Auth{device_id: device}, txn_id), do: device <> "/" <> txn_id

  defp member(%Auth{} = who, target, membership) do
    content =
      if target == who.user_id and membership == "join",
        do: Map.put(Profile.own(who), "membership", membership),
        else: %{"membership" => membership}

    %{"type" => "m.room.member", "sender" => who.user_id, "state_key" => target, "content" => content}
  end

  defp submit(room_id, fields) do
    case Room.submit(room_id, fields) do
      {:ok, event_id} -> {:ok, event_id}
      {:error, :not_found} -> error(404, "M_NOT_FOUND", "Unknown room")
      {:error, :forbidden} -> forbidden("The room's rules do not allow this event")
      {:error, _} -> error(500, "M_UNKNOWN", "The event could not be made")
    end
  end

  # ── reading a room ──────────────────────────────────────────────────────

  @spec state(Auth.t(), String.t()) :: reply()
  def state(%Auth{} = who, room_id) do
    with {:ok, state} <- joined_state(who, room_id),
         do: {200, state |> Map.values() |> Enum.map(&client_event/1)}
  end

  @spec state_event(Auth.t(), String.t(), String.t(), String.t()) :: reply()
  def state_event(%Auth{} = who, room_id, type, state_key) do
    with {:ok, state} <- joined_state(who, room_id) do
      case state[{type, state_key}] do
        %{"content" => content} -> {200, content}
        nil -> error(404, "M_NOT_FOUND", "No such state")
      end
    end
  end

  @spec members(Auth.t(), String.t()) :: reply()
  def members(%Auth{} = who, room_id) do
    with {:ok, state} <- joined_state(who, room_id) do
      {200, %{"chunk" => for({{"m.room.member", _}, pdu} <- state, do: client_event(pdu))}}
    end
  end

  @spec joined_members(Auth.t(), String.t()) :: reply()
  def joined_members(%Auth{} = who, room_id) do
    with {:ok, state} <- joined_state(who, room_id) do
      joined =
        for {{"m.room.member", user}, %{"content" => %{"membership" => "join"} = c}} <- state,
            into: %{},
            do: {user, %{"display_name" => c["displayname"], "avatar_url" => c["avatar_url"]}}

      {200, %{"joined" => joined}}
    end
  end

  @doc """
  `GET /rooms/{roomId}/messages`: the room's events from `from`, backwards
  (`dir=b`, the default) or forwards.
  """
  @spec messages(Auth.t(), String.t(), map()) :: reply()
  def messages(%Auth{} = who, room_id, query) do
    with {:ok, _state} <- joined_state(who, room_id),
         {:ok, from} <- token(query["from"]),
         {:ok, limit} <- limit(query["limit"]),
         {:ok, dir} <- dir(query["dir"]) do
      chunk =
        case dir do
          "b" -> Store.events_before(room_id, from, limit)
          "f" -> Store.events_after([room_id], from, limit)
        end

      body = %{"chunk" => Enum.map(chunk, &client_event(&1, who)), "start" => from || start_of(chunk)}
      body = if length(chunk) == limit, do: Map.put(body, "end", List.last(chunk).id), else: body
      {200, body}
    end
  end

  # A first page has no `from`: its start is where the page begins, so
  # reading forwards from it gives what came after.
  defp start_of([first | _]), do: first.id
  defp start_of([]), do: ""

  defp joined_state(%Auth{user_id: user}, room_id) do
    case Room.state(room_id) do
      {:ok, state} ->
        case state[{"m.room.member", user}] do
          %{"content" => %{"membership" => "join"}} -> {:ok, state}
          _ -> forbidden("You are not joined to this room")
        end

      {:error, :not_found} ->
        error(404, "M_NOT_FOUND", "Unknown room")
    end
  end

  defp dir(nil), do: {:ok, "b"}
  defp dir(d) when d in ["b", "f"], do: {:ok, d}
  defp dir(_), do: error(400, "M_INVALID_PARAM", "dir must be b or f")

  defp limit(nil), do: {:ok, 10}

  defp limit(n) do
    case Integer.parse(n) do
      {n, ""} when n > 0 -> {:ok, min(n, @max_messages)}
      _ -> error(400, "M_INVALID_PARAM", "limit must be a positive number")
    end
  end

  # ── /sync ───────────────────────────────────────────────────────────────

  @doc """
  `GET /sync`. With no `since`: every room the user is joined to (its state,
  and its newest events) and every invite. With `since`: what came after it.
  If nothing has, it waits up to `timeout` milliseconds (at most 30 s) for a
  room to ring (`SukhiFedi.Matrix.Wake`), then looks once more.

  Account data comes with it, the account's and each joined room's
  (`SukhiFedi.Matrix.Client.AccountData`), and what end-to-end encryption
  needs: to-device messages, whose devices changed, and the device's
  one-time keys left (`SukhiFedi.Matrix.Client.Keys.for_sync/2`), and each
  joined room's typing and receipts as its `ephemeral` events
  (`SukhiFedi.Matrix.Client.Ephemeral.for_sync/3`). Filters are not applied
  yet, nor presence: that part comes back empty.
  """
  @spec sync(Auth.t(), map()) :: reply()
  def sync(%Auth{} = who, query) do
    with {:ok, since} <- token(query["since"]),
         {:ok, timeout} <- timeout(query["timeout"]) do
      if since == nil do
        {200, initial_sync(who)}
      else
        Wake.listen(who.user_id)

        try do
          case incremental_sync(who, since) do
            {:empty, _body} when timeout > 0 ->
              Wake.wait(timeout)
              {_, body} = incremental_sync(who, since)
              {200, body}

            {_, body} ->
              {200, body}
          end
        after
          Wake.stop(who.user_id)
        end
      end
    end
  end

  defp timeout(nil), do: {:ok, 0}

  defp timeout(t) do
    case Integer.parse(t) do
      {n, ""} when n >= 0 -> {:ok, min(n, @max_wait_ms)}
      _ -> error(400, "M_INVALID_PARAM", "timeout must be a number of milliseconds")
    end
  end

  # The next token is the newest record anything in the answer came from, so
  # nothing here comes back on the next sync; and at least the moment the
  # sync began, so a user with nothing yet still gets a token to wait on.
  defp initial_sync(who) do
    began = Ecto.UUID.generate(version: 7, precision: :monotonic)
    memberships = Store.memberships(who.user_id)

    timelines =
      for {room_id, "join", _} <- memberships do
        events = room_id |> Store.events_before(nil, @sync_timeline + 1) |> Enum.reverse()
        {room_id, trim(events)}
      end

    {global, room_data, data_at} = AccountData.for_sync(who, nil)
    {ephemeral, ephemeral_at} = Ephemeral.for_sync(who, Enum.map(timelines, &elem(&1, 0)), nil)

    joined =
      Map.new(timelines, fn {room_id, {limited, timeline}} ->
        extra = {room_data[room_id] || [], ephemeral[room_id] || []}
        {room_id, joined_room(who, room_id, timeline, limited, :full, extra)}
      end)

    invites = invites(memberships, nil)
    records = Enum.flat_map(timelines, fn {_, {_, timeline}} -> timeline end) ++ Enum.map(invites, &elem(&1, 1))
    keys = Keys.for_sync(who, nil)

    next =
      newest_token(records, nil)
      |> newer(data_at)
      |> newer(ephemeral_at)
      |> newer(keys.token)
      |> newer(began)
    body(next, joined, invited_rooms(invites), %{}, global, keys)
  end

  # Rooms the user has been in throughout come with their new events; a room
  # they joined since `since` comes with its whole state, as on a first sync.
  # Stored IDs are taken out of the events before they go to the client, and
  # the newest of them is the next token.
  defp incremental_sync(who, since) do
    memberships = Store.memberships(who.user_id)
    joined_ids = for {room_id, "join", _} <- memberships, do: room_id
    events = Store.events_after(joined_ids, since, @sync_batch)
    by_room = Enum.group_by(events, & &1.room_id)

    {global, room_data, data_at} = AccountData.for_sync(who, since)

    # a room joined since `since` comes whole: who is typing and every receipt
    new_rooms = for {room_id, events} <- by_room, Enum.any?(events, &own_join?(&1, who.user_id)), do: room_id
    {old_ephemeral, old_at} = Ephemeral.for_sync(who, joined_ids -- new_rooms, since)
    {new_ephemeral, new_at} = Ephemeral.for_sync(who, new_rooms, nil)
    ephemeral = Map.merge(old_ephemeral, new_ephemeral)

    # a room whose account data or ephemeral events changed comes too, though
    # nothing was said in it
    room_ids =
      Enum.uniq(Map.keys(by_room) ++ Enum.filter(Map.keys(room_data), &(&1 in joined_ids)) ++ Map.keys(ephemeral))

    joined =
      for room_id <- room_ids, into: %{} do
        room_events = by_room[room_id] || []
        kind = if room_id in new_rooms, do: :full, else: :none
        extra = {room_data[room_id] || [], ephemeral[room_id] || []}
        {room_id, joined_room(who, room_id, room_events, false, kind, extra)}
      end

    invites = invites(memberships, since)
    left = leaves(memberships, since)
    keys = Keys.for_sync(who, since)

    next =
      newest_token(events ++ Enum.map(invites ++ left, &elem(&1, 1)), since)
      |> newer(data_at)
      |> newer(old_at)
      |> newer(new_at)
      |> newer(keys.token)

    body = body(next, joined, invited_rooms(invites), left_rooms(left, who), global, keys)
    quiet? = keys.to_device == [] and keys.changed == [] and keys.left == []

    if joined == %{} and invites == [] and left == [] and global == [] and quiet?,
      do: {:empty, body},
      else: {:news, body}
  end

  defp own_join?(%{event_type: "m.room.member", state_key: user, pdu: %{"content" => %{"membership" => "join"}}}, user),
    do: true

  defp own_join?(_, _), do: false

  defp trim(events) when length(events) > @sync_timeline, do: {true, Enum.drop(events, 1)}
  defp trim(events), do: {false, events}

  # `:full`: the state as it stands, less what the timeline itself carries.
  defp joined_room(who, room_id, timeline, limited, kind, {account_data, ephemeral}) do
    in_timeline = MapSet.new(timeline, & &1.event_id)

    state =
      case {kind, Room.state(room_id)} do
        {:full, {:ok, state}} ->
          for {_, pdu} <- state, not MapSet.member?(in_timeline, pdu["event_id"]), do: client_event(pdu)

        _ ->
          []
      end

    timeline_body = %{"events" => Enum.map(timeline, &client_event(&1, who)), "limited" => limited}

    timeline_body =
      case timeline do
        [first | _] -> Map.put(timeline_body, "prev_batch", first.id)
        [] -> timeline_body
      end

    %{
      "timeline" => timeline_body,
      "state" => %{"events" => state},
      "ephemeral" => %{"events" => ephemeral},
      "account_data" => %{"events" => account_data},
      "unread_notifications" => %{}
    }
  end

  # The membership events that changed since `since` (all of them, on a
  # first sync), each with its room: invites, and leaves or bans.
  defp invites(memberships, since), do: changed(memberships, ["invite"], since)
  defp leaves(memberships, since), do: changed(memberships, ["leave", "ban"], since)

  defp changed(memberships, kinds, since) do
    for {room_id, m, event_id} <- memberships,
        m in kinds,
        record <- [Store.event(event_id)],
        record != nil and after?(record.id, since),
        do: {room_id, record}
  end

  # An invite, with what the room shows of itself to someone not yet in it.
  defp invited_rooms(invites) do
    Map.new(invites, fn {room_id, record} ->
      stripped =
        case Room.state(room_id) do
          {:ok, state} -> for {{type, ""}, pdu} <- state, type in @invite_state, do: stripped(pdu)
          _ -> []
        end

      {room_id, %{"invite_state" => %{"events" => stripped ++ [stripped(record.pdu)]}}}
    end)
  end

  defp stripped(pdu), do: Map.take(pdu, ~w(type state_key sender content))

  defp left_rooms(left, who) do
    Map.new(left, fn {room_id, record} ->
      {room_id,
       %{
         "timeline" => %{"events" => [client_event(record, who)], "limited" => false},
         "state" => %{"events" => []},
         "account_data" => %{"events" => []}
       }}
    end)
  end

  defp after?(_id, nil), do: true
  defp after?(id, since), do: id > since

  # Record IDs are UUIDv7 in one case, so as strings they sort by time.
  defp newest_token(records, since) do
    Enum.reduce(records, since, fn %{id: id}, acc -> if acc == nil or id > acc, do: id, else: acc end) || ""
  end

  # The account data's place in the stream, if it is newer.
  defp newer(token, nil), do: token
  defp newer(token, at) when token == "" or at > token, do: at
  defp newer(token, _at), do: token

  defp body(next, joined, invited, left, account_data, keys) do
    %{
      "next_batch" => next,
      "rooms" => %{"join" => joined, "invite" => invited, "leave" => left, "knock" => %{}},
      "account_data" => %{"events" => account_data},
      "presence" => %{"events" => []},
      "to_device" => %{"events" => keys.to_device},
      "device_lists" => %{"changed" => keys.changed, "left" => keys.left},
      "device_one_time_keys_count" => keys.counts,
      "device_unused_fallback_key_types" => keys.fallback
    }
  end

  # ── shapes ──────────────────────────────────────────────────────────────

  # A token the client got from us: a stored record's ID. "" (our token when
  # there was nothing) is read as none.
  defp token(nil), do: {:ok, nil}
  defp token(""), do: {:ok, nil}

  defp token(t) do
    case Ecto.UUID.cast(t) do
      {:ok, id} -> {:ok, id}
      :error -> error(400, "M_INVALID_PARAM", "Unknown token")
    end
  end

  @doc """
  An event as clients see it (Client-Server API, "ClientEvent"): no hashes,
  signatures or graph. Given the stored record and who is reading, the
  sender's own client also learns which of its sends this was
  (`unsigned.transaction_id`).
  """
  @spec client_event(map() | struct(), Auth.t() | nil) :: map()
  def client_event(pdu_or_record, who \\ nil)

  def client_event(%{pdu: pdu, txn: txn}, %Auth{device_id: device, user_id: user}) do
    event = client_event(pdu)
    prefix = device <> "/"

    if pdu["sender"] == user and is_binary(txn) and String.starts_with?(txn, prefix),
      do: put_in(event, ["unsigned", "transaction_id"], String.replace_prefix(txn, prefix, "")),
      else: event
  end

  def client_event(%{pdu: pdu}, _who), do: client_event(pdu)

  def client_event(pdu, _who) when is_map(pdu) do
    pdu
    |> Map.take(~w(event_id type sender content state_key origin_server_ts room_id redacts))
    |> Map.put("unsigned", Map.get(pdu, "unsigned", %{}))
  end

  defp local_users(ids) when is_list(ids) do
    if Enum.all?(ids, &(is_binary(&1) and Matrix.local_user?(&1))),
      do: {:ok, ids},
      else: forbidden("Only users of this server can be invited for now")
  end

  defp local_users(_), do: error(400, "M_INVALID_PARAM", "invite must be a list of user IDs")

  defp string_or_nil(nil, _), do: :ok
  defp string_or_nil(s, _) when is_binary(s), do: :ok
  defp string_or_nil(_, field), do: error(400, "M_INVALID_PARAM", "#{field} must be a string")

  defp forbidden(message), do: error(403, "M_FORBIDDEN", message)

  defp error(status, errcode, message), do: {status, %{"errcode" => errcode, "error" => message}}
end
