# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Client.Directory do
  @moduledoc """
  Names for rooms (room aliases, `#name:server`) and the room directory
  (`/publicRooms`). Each function answers `{status, body}`, as
  `SukhiFedi.Matrix.Client`'s do.

  Who may do what is checked here, once, for every endpoint:

    * naming a room: a member of it, with a name on this server that is
      free;
    * taking a name away: whoever made it, or anyone with the power to set
      the room's `m.room.canonical_alias`;
    * listing a room in the directory or taking it off: anyone with that
      same power (`SukhiFedi.Matrix.Room.Events.may_set_state?/4`);
    * reading a room's names: its members.

  The directory shows what each listed room shows of itself to someone not
  in it (name, topic, canonical alias, avatar, how many have joined, how it
  is joined). Only this server's directory is served until federation.
  """

  alias SukhiFedi.Matrix
  alias SukhiFedi.Matrix.{Room, Store}
  alias SukhiFedi.Matrix.Client.Auth
  alias SukhiFedi.Matrix.Room.Events
  alias SukhiFedi.Matrix.Store.Directory, as: DirStore

  @type reply :: {pos_integer(), map()}

  @canonical "m.room.canonical_alias"
  @max_alias 255
  @page 100

  # ── aliases ─────────────────────────────────────────────────────────────

  @doc "`GET /directory/room/{roomAlias}`."
  @spec resolve(Auth.t(), String.t()) :: reply()
  def resolve(%Auth{}, name) do
    case DirStore.find_alias(name) do
      nil -> error(404, "M_NOT_FOUND", "No room has that alias")
      row -> {200, %{"room_id" => row.room_id, "servers" => [Matrix.server_name()]}}
    end
  end

  @doc "The room an alias names, for joining by alias: `{:ok, room_id}` or a reply."
  @spec room_of(String.t()) :: {:ok, String.t()} | reply()
  def room_of(name) do
    case DirStore.find_alias(name) do
      nil -> error(404, "M_NOT_FOUND", "No room has that alias")
      row -> {:ok, row.room_id}
    end
  end

  @doc "`PUT /directory/room/{roomAlias}`: `room_id`."
  @spec put_alias(Auth.t(), String.t(), map()) :: reply()
  def put_alias(%Auth{} = who, name, body) do
    with :ok <- valid_alias(name),
         {:ok, room_id} <- room_id(body["room_id"]),
         {:ok, _version, _state} <- joined(who, room_id) do
      case DirStore.put_alias(name, room_id, who.user_id) do
        :ok -> {200, %{}}
        {:error, :taken} -> error(409, "M_UNKNOWN", "Room alias #{name} already exists")
      end
    end
  end

  @doc "`DELETE /directory/room/{roomAlias}`."
  @spec delete_alias(Auth.t(), String.t()) :: reply()
  def delete_alias(%Auth{} = who, name) do
    case DirStore.find_alias(name) do
      nil ->
        error(404, "M_NOT_FOUND", "No room has that alias")

      %{creator: creator} when creator == who.user_id ->
        :ok = DirStore.delete_alias(name)
        {200, %{}}

      row ->
        with :ok <- powerful(who, row.room_id) do
          :ok = DirStore.delete_alias(name)
          {200, %{}}
        end
    end
  end

  @doc "`GET /rooms/{roomId}/aliases`."
  @spec aliases(Auth.t(), String.t()) :: reply()
  def aliases(%Auth{} = who, room_id) do
    with {:ok, _version, _state} <- joined(who, room_id),
         do: {200, %{"aliases" => DirStore.aliases(room_id)}}
  end

  @doc """
  The name `room_alias_name` makes on this server, for `createRoom`, if it
  is a good one and free: `{:ok, alias}`, `{:ok, nil}` with none asked, or
  a reply. The room is named once it is made (`name_new_room/3`).
  """
  @spec new_alias(term()) :: {:ok, String.t() | nil} | reply()
  def new_alias(nil), do: {:ok, nil}

  def new_alias(localpart) when is_binary(localpart) do
    name = "#" <> localpart <> ":" <> Matrix.server_name()

    with :ok <- valid_alias(name) do
      if DirStore.find_alias(name),
        do: error(400, "M_ROOM_IN_USE", "Room alias #{name} already exists"),
        else: {:ok, name}
    end
  end

  def new_alias(_), do: error(400, "M_INVALID_PARAM", "room_alias_name must be a string")

  @doc "Name the room just made, for `createRoom`. One taken in the meantime is left."
  @spec name_new_room(String.t() | nil, String.t(), String.t()) :: :ok | {:error, :taken}
  def name_new_room(nil, _room_id, _creator), do: :ok
  def name_new_room(name, room_id, creator), do: DirStore.put_alias(name, room_id, creator)

  # ── the directory ───────────────────────────────────────────────────────

  @doc "`GET /directory/list/room/{roomId}`."
  @spec visibility(Auth.t(), String.t()) :: reply()
  def visibility(%Auth{}, room_id) do
    case Store.room(room_id) do
      nil -> error(404, "M_NOT_FOUND", "Unknown room")
      _ -> {200, %{"visibility" => if(DirStore.public?(room_id), do: "public", else: "private")}}
    end
  end

  @doc "`PUT /directory/list/room/{roomId}`: `visibility`, `public` or `private`."
  @spec set_visibility(Auth.t(), String.t(), map()) :: reply()
  def set_visibility(%Auth{} = who, room_id, body) do
    with {:ok, public?} <- visibility_body(body),
         :ok <- powerful(who, room_id) do
      :ok = DirStore.set_public(room_id, public?)
      {200, %{}}
    end
  end

  @doc "List a room just made, for `createRoom` with `visibility: public`."
  @spec list_new_room(String.t(), boolean()) :: :ok
  def list_new_room(room_id, public?), do: if(public?, do: DirStore.set_public(room_id, true), else: :ok)

  defp visibility_body(%{"visibility" => "public"}), do: {:ok, true}
  defp visibility_body(%{"visibility" => "private"}), do: {:ok, false}
  defp visibility_body(_), do: error(400, "M_INVALID_PARAM", "visibility must be public or private")

  @doc """
  `GET` and `POST /publicRooms`: this server's directory, the rooms with
  most members first, a page at a time (`limit`, `since`), and for `POST`
  only those whose name, topic or alias holds `filter.generic_search_term`.
  """
  @spec public_rooms(Auth.t(), map()) :: reply()
  def public_rooms(%Auth{}, params) do
    with :ok <- this_server(params["server"]),
         {:ok, limit} <- page_limit(params["limit"]),
         {:ok, offset} <- since(params["since"]),
         {:ok, term} <- search_term(params["filter"]) do
      rooms =
        DirStore.public_rooms()
        |> Enum.flat_map(&chunk_entry/1)
        |> Enum.filter(&matches?(&1, term))
        |> Enum.sort_by(&{-&1["num_joined_members"], &1["room_id"]})

      page = rooms |> Enum.drop(offset) |> Enum.take(limit)
      body = %{"chunk" => page, "total_room_count_estimate" => length(rooms)}
      body = if offset + limit < length(rooms), do: Map.put(body, "next_batch", "o#{offset + limit}"), else: body
      body = if offset > 0, do: Map.put(body, "prev_batch", "o#{max(offset - limit, 0)}"), else: body
      {200, body}
    end
  end

  # What the room shows of itself to someone not in it.
  defp chunk_entry(room_id) do
    case Room.state(room_id) do
      {:ok, state} ->
        content = fn type, field -> get_in(state, [{type, ""}, "content", field]) end
        joined = Enum.count(state, &match?({{"m.room.member", _}, %{"content" => %{"membership" => "join"}}}, &1))

        entry =
          %{
            "room_id" => room_id,
            "num_joined_members" => joined,
            "world_readable" => content.("m.room.history_visibility", "history_visibility") == "world_readable",
            "guest_can_join" => content.("m.room.guest_access", "guest_access") == "can_join",
            "join_rule" => content.("m.room.join_rules", "join_rule") || "invite",
            "name" => content.("m.room.name", "name"),
            "topic" => content.("m.room.topic", "topic"),
            "canonical_alias" => content.(@canonical, "alias"),
            "avatar_url" => content.("m.room.avatar", "url"),
            "room_type" => content.("m.room.create", "type")
          }
          |> Enum.reject(fn {_, v} -> v == nil end)
          |> Map.new()

        [entry]

      _ ->
        []
    end
  end

  defp matches?(_entry, nil), do: true

  defp matches?(entry, term) do
    needle = String.downcase(term)
    Enum.any?(~w(name topic canonical_alias), &String.contains?(String.downcase(entry[&1] || ""), needle))
  end

  defp this_server(nil), do: :ok

  defp this_server(server) do
    if server == Matrix.server_name(),
      do: :ok,
      else: error(404, "M_NOT_FOUND", "Other servers' directories are not reached yet")
  end

  defp page_limit(nil), do: {:ok, @page}
  defp page_limit(n) when is_integer(n) and n > 0, do: {:ok, min(n, @page)}

  defp page_limit(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} when n > 0 -> {:ok, min(n, @page)}
      _ -> error(400, "M_INVALID_PARAM", "limit must be a positive number")
    end
  end

  defp page_limit(_), do: error(400, "M_INVALID_PARAM", "limit must be a positive number")

  defp since(nil), do: {:ok, 0}
  defp since(""), do: {:ok, 0}

  defp since("o" <> n) do
    case Integer.parse(n) do
      {offset, ""} when offset >= 0 -> {:ok, offset}
      _ -> error(400, "M_INVALID_PARAM", "Unknown since token")
    end
  end

  defp since(_), do: error(400, "M_INVALID_PARAM", "Unknown since token")

  defp search_term(%{"generic_search_term" => t}) when is_binary(t) and t != "", do: {:ok, t}
  defp search_term(_), do: {:ok, nil}

  # ── shared ──────────────────────────────────────────────────────────────

  # A name on this server: `#`, a localpart with no `:` or white space, our
  # server name; 255 bytes at most.
  defp valid_alias("#" <> rest = name) do
    suffix = ":" <> Matrix.server_name()

    with true <- byte_size(name) <= @max_alias,
         true <- String.ends_with?(rest, suffix),
         localpart = String.replace_suffix(rest, suffix, ""),
         true <- localpart != "" and String.valid?(localpart),
         false <- String.contains?(localpart, [":", "#"]) or String.match?(localpart, ~r/[\s\x00]/u) do
      :ok
    else
      _ -> error(400, "M_INVALID_PARAM", "Not a room alias on this server")
    end
  end

  defp valid_alias(_), do: error(400, "M_INVALID_PARAM", "Not a room alias on this server")

  defp room_id("!" <> _ = room_id), do: {:ok, room_id}
  defp room_id(_), do: error(400, "M_INVALID_PARAM", "room_id must be a room ID")

  defp joined(%Auth{user_id: user}, room_id) do
    with %{version: version} <- Store.room(room_id),
         {:ok, state} <- Room.state(room_id) do
      case state[{"m.room.member", user}] do
        %{"content" => %{"membership" => "join"}} -> {:ok, version, state}
        _ -> error(403, "M_FORBIDDEN", "You are not joined to this room")
      end
    else
      _ -> error(404, "M_NOT_FOUND", "Unknown room")
    end
  end

  # A member with the power to set the room's canonical alias.
  defp powerful(who, room_id) do
    with {:ok, version, state} <- joined(who, room_id) do
      if Events.may_set_state?(version, who.user_id, @canonical, state),
        do: :ok,
        else: error(403, "M_FORBIDDEN", "You may not change this room's aliases or listing")
    end
  end

  defp error(status, errcode, message), do: {status, %{"errcode" => errcode, "error" => message}}
end
