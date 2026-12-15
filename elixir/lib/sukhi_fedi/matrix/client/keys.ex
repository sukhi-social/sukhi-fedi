# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Client.Keys do
  @moduledoc """
  End-to-end encryption, the server's part (Client-Server API, "End-to-End
  Encryption"): it keeps the public keys clients upload and hands them to
  other clients, and it carries the messages devices send each other
  outside rooms. It never sees a message's text. Each function answers
  `{status, body}`, as `SukhiFedi.Matrix.Client`'s do.

    * `POST /keys/upload`: a device's own keys, one-time keys and
      fallback keys
    * `POST /keys/query`, `POST /keys/claim`: another user's keys, and one
      of a device's one-time keys to start a session with it
    * `GET /keys/changes`: whose devices changed between two sync tokens
    * `POST /keys/device_signing/upload`, `POST /keys/signatures/upload`:
      cross-signing keys and the signatures made with them
    * `PUT /sendToDevice/{eventType}/{txnId}`: to-device messages

  What a key must be is `SukhiFedi.Matrix.Keys`'s to say; here is who may
  do what. A client uploads keys only for its own user and its own device,
  and a signature counts only when it is made by a key allowed to make it:
  the user's self-signing key on their devices, one of their devices on
  their master key, their user-signing key on another user's master key.
  A signature on someone else's key is shown only to the user who made it.

  A device is known here once it has uploaded its keys: to-device
  messages go only to known devices, and `*` means all of them.

  A user's cross-signing keys are set once. Replacing them needs a second
  proof that it is the user (the spec's user-interactive authentication,
  which with OAuth is an approval at the account's own page): the user
  says yes in sukhi's settings, and the yes is used by one replacement, in
  its time (`SukhiFedi.Matrix.AccountManagement`). Without it the client
  is told where to go. The same keys sent again need nothing. A new master
  key takes the old self-signing and user-signing keys with it, since the
  old master signed them; the client sends new ones with it.

  A device signed out (`SukhiFedi.Matrix.Client.Devices`) is forgotten
  here by `device_gone/2`.

  `/sync` gets its part from `for_sync/2`: the to-device messages, whose
  devices changed, and how many one-time keys the device has left.

  Until federation, only users of this server have keys here; another
  server's users are listed under `failures`.
  """

  alias SukhiFedi.Matrix
  alias SukhiFedi.Matrix.{AccountManagement, Keys, Store, Wake}
  alias SukhiFedi.Matrix.Client.Auth
  alias SukhiFedi.Matrix.Store.Keys, as: KeyStore
  alias SukhiFedi.Matrix.Store.Devices, as: DeviceStore

  @type reply :: {pos_integer(), map()}

  @max_one_time_keys 200
  @max_to_device 1000
  @to_device_per_sync 100
  @default_counts %{"signed_curve25519" => 0}

  # ── upload ──────────────────────────────────────────────────────────────

  @doc "`POST /keys/upload`."
  @spec upload(Auth.t(), map()) :: reply()
  def upload(%Auth{} = who, body) do
    with {:ok, device_keys} <- device_keys(who, body["device_keys"]),
         {:ok, one_time} <- one_time_keys(who, body["one_time_keys"]),
         {:ok, fallback} <- fallback_keys(body["fallback_keys"]) do
      changed? = keep_device_keys(who, device_keys)

      case KeyStore.add_one_time_keys(who.user_id, who.device_id, one_time) do
        :ok -> :ok
        {:error, _} -> raise "one-time keys not kept"
      end

      for {algorithm, key_id, key} <- fallback,
          do: :ok = KeyStore.put_fallback_key(who.user_id, who.device_id, algorithm, key_id, key)

      if changed?, do: Wake.ring(sharing(who.user_id))
      {200, %{"one_time_key_counts" => counts(who)}}
    end
  end

  defp device_keys(_who, nil), do: {:ok, nil}

  defp device_keys(who, keys) do
    case Keys.device_keys(keys, who.user_id, who.device_id) do
      :ok -> {:ok, keys}
      {:error, message} -> error(400, "M_INVALID_PARAM", message)
    end
  end

  # The same keys again keep what was kept, signatures and all; new keys
  # take their place, and the signatures made on the old ones go with them.
  defp keep_device_keys(_who, nil), do: false

  defp keep_device_keys(who, keys) do
    case KeyStore.device_keys(who.user_id, who.device_id) do
      %{keys: kept} ->
        if Keys.same?(kept, keys), do: false, else: put_device_keys(who, keys)

      nil ->
        put_device_keys(who, keys)
    end
  end

  defp put_device_keys(who, keys) do
    :ok = KeyStore.put_device_keys(who.user_id, who.device_id, Map.delete(keys, "unsigned"))
    true
  end

  # A key ID the device has already keeps its key: the same key again is
  # nothing new; another key under it is a mistake the client must hear of.
  defp one_time_keys(_who, nil), do: {:ok, []}

  defp one_time_keys(_who, %{} = keys) when map_size(keys) > @max_one_time_keys,
    do: error(400, "M_INVALID_PARAM", "At most #{@max_one_time_keys} one-time keys at once")

  defp one_time_keys(who, %{} = keys) do
    with {:ok, parsed} <- parse_keys(keys, "one_time_keys") do
      kept = KeyStore.one_time_keys(who.user_id, who.device_id, Enum.map(parsed, &elem(&1, 1)))

      Enum.reduce_while(parsed, {:ok, []}, fn {algorithm, key_id, key}, {:ok, acc} ->
        case Map.fetch(kept, key_id) do
          :error -> {:cont, {:ok, [{key_id, algorithm, key} | acc]}}
          {:ok, ^key} -> {:cont, {:ok, acc}}
          {:ok, _other} -> {:halt, error(400, "M_INVALID_PARAM", "One-time key #{key_id} is already another key")}
        end
      end)
    end
  end

  defp one_time_keys(_who, _), do: error(400, "M_BAD_JSON", "one_time_keys must be an object")

  # One fallback key per algorithm: the newest replaces the one before.
  defp fallback_keys(nil), do: {:ok, []}

  defp fallback_keys(%{} = keys) do
    with {:ok, parsed} <- parse_keys(keys, "fallback_keys") do
      {:ok, parsed |> Enum.group_by(&elem(&1, 0)) |> Enum.map(fn {_, keys} -> List.last(keys) end)}
    end
  end

  defp fallback_keys(_), do: error(400, "M_BAD_JSON", "fallback_keys must be an object")

  defp parse_keys(keys, field) do
    Enum.reduce_while(keys, {:ok, []}, fn {key_id, key}, {:ok, acc} ->
      case {Keys.algorithm(key_id), key} do
        {{:ok, algorithm}, key} when is_binary(key) or is_map(key) ->
          {:cont, {:ok, acc ++ [{algorithm, key_id, key}]}}

        _ ->
          {:halt, error(400, "M_INVALID_PARAM", "#{field} must map algorithm:id to a key")}
      end
    end)
  end

  defp counts(who), do: Map.merge(@default_counts, KeyStore.one_time_key_counts(who.user_id, who.device_id))

  # ── query and claim ─────────────────────────────────────────────────────

  @doc "`POST /keys/query`."
  @spec query(Auth.t(), map()) :: reply()
  def query(%Auth{} = who, body) do
    with {:ok, wanted} <- wanted(body["device_keys"]) do
      {local, remote} = Enum.split_with(Map.keys(wanted), &Matrix.local_user?/1)

      devices = Enum.group_by(KeyStore.device_keys(local), & &1.user_id)
      names = DeviceStore.names(local)

      device_keys =
        Map.new(local, fn user_id ->
          only = wanted[user_id]

          shown =
            for row <- Map.get(devices, user_id, []),
                only == [] or row.device_id in only,
                into: %{},
                do: {row.device_id, named(row, names)}

          {user_id, shown}
        end)

      cross = KeyStore.cross_signing_keys(local)
      mine = KeyStore.key_signatures(who.user_id, local)

      {200,
       %{
         "device_keys" => device_keys,
         "master_keys" => cross_signing(cross, "master", &with_my_signatures(&1, &2, mine)),
         "self_signing_keys" => cross_signing(cross, "self_signing", fn _user, key -> key end),
         "user_signing_keys" =>
           cross |> Enum.filter(&(&1.user_id == who.user_id)) |> cross_signing("user_signing", fn _, k -> k end),
         "failures" => failures(remote)
       }}
    end
  end

  # the name the user gave the device, as the spec carries it
  defp named(row, names) do
    case names[{row.user_id, row.device_id}] do
      nil -> row.keys
      name -> Map.update(row.keys, "unsigned", %{"device_display_name" => name}, &Map.put(&1, "device_display_name", name))
    end
  end

  defp wanted(%{} = users) do
    if Enum.all?(users, fn {u, devices} -> is_binary(u) and is_list(devices) and Enum.all?(devices, &is_binary/1) end),
      do: {:ok, users},
      else: error(400, "M_BAD_JSON", "device_keys must map user IDs to lists of device IDs")
  end

  defp wanted(_), do: error(400, "M_BAD_JSON", "device_keys must be an object")

  defp cross_signing(rows, usage, shown) do
    for %{usage: ^usage} = row <- rows, into: %{}, do: {row.user_id, shown.(row.user_id, row.key)}
  end

  # The signatures the asking user made on this master key with their
  # user-signing key: theirs to see.
  defp with_my_signatures(user_id, key, mine) do
    pub = Keys.public_key(key)

    Enum.reduce(mine, key, fn sig, key ->
      if sig.user_id == user_id and sig.key_id == pub do
        Enum.reduce(sig.signatures, key, fn {signer, by_key}, key ->
          Enum.reduce(by_key, key, fn {"ed25519:" <> name, s}, key -> Keys.add_signature(key, signer, name, s) end)
        end)
      else
        key
      end
    end)
  end

  @doc "`POST /keys/claim`."
  @spec claim(Auth.t(), map()) :: reply()
  def claim(%Auth{}, body) do
    case body["one_time_keys"] do
      %{} = users ->
        if Enum.all?(users, fn {u, devices} -> is_binary(u) and device_algorithms?(devices) end) do
          {local, remote} = Enum.split_with(Map.keys(users), &Matrix.local_user?/1)

          claimed =
            for user_id <- local, into: %{} do
              keys =
                for {device_id, algorithm} <- users[user_id],
                    {key_id, key} <- [KeyStore.claim(user_id, device_id, algorithm)],
                    into: %{},
                    do: {device_id, %{key_id => key}}

              {user_id, keys}
            end

          Wake.ring(for {user_id, devices} <- claimed, devices != %{}, do: user_id)
          {200, %{"one_time_keys" => claimed, "failures" => failures(remote)}}
        else
          error(400, "M_BAD_JSON", "one_time_keys must map user IDs to devices and algorithms")
        end

      _ ->
        error(400, "M_BAD_JSON", "one_time_keys must be an object")
    end
  end

  defp device_algorithms?(%{} = devices),
    do: Enum.all?(devices, fn {d, a} -> is_binary(d) and is_binary(a) end)

  defp device_algorithms?(_), do: false

  # Another server's users, by server: not reachable until federation.
  defp failures(remote_users) do
    for user_id <- remote_users, into: %{} do
      server = user_id |> String.split(":", parts: 2) |> Enum.at(1, user_id)
      {server, %{"errcode" => "M_UNRECOGNIZED", "error" => "This server does not reach other servers yet"}}
    end
  end

  # ── device list changes ─────────────────────────────────────────────────

  @doc "`GET /keys/changes?from=&to=`: whose devices changed since `from`."
  @spec changes(Auth.t(), map()) :: reply()
  def changes(%Auth{} = who, query) do
    case Ecto.UUID.cast(query["from"] || "") do
      {:ok, from} ->
        {changed, left, _} = device_lists(who.user_id, from)
        {200, %{"changed" => changed, "left" => left}}

      :error ->
        error(400, "M_INVALID_PARAM", "from must be a sync token")
    end
  end

  @doc """
  Whose devices `user_id` should look at again since the token `since`,
  and who they no longer share a room with; also the newest place in the
  stream this came from, or nil.

  Changed: anyone they share a room with (themselves included) whose
  device or cross-signing keys changed, whose master key they signed, or
  who came to share a room with them. Left: anyone who shared a room with
  them and shares none now.
  """
  @spec device_lists(String.t(), String.t()) :: {[String.t()], [String.t()], String.t() | nil}
  def device_lists(user_id, since) do
    memberships = Store.memberships(user_id)
    joined = for {room_id, "join", _} <- memberships, do: room_id
    rooms = for {room_id, m, _} <- memberships, m in ["join", "leave", "ban"], do: room_id
    sharing = MapSet.new([user_id | for({_, u} <- KeyStore.joined_members(joined), do: u)])
    users = MapSet.to_list(sharing)

    keys = for row <- KeyStore.device_key_changes(users) ++ KeyStore.cross_signing_keys(users), row.stream > since, do: row
    signed = for row <- KeyStore.key_signatures(user_id, nil), row.stream > since, do: row
    moves = KeyStore.member_changes(rooms, since)

    # a room they joined: everyone in it; anyone else who joined: them
    came = for {room_id, ^user_id, "join", _} <- moves, do: room_id
    joined_since = for({_, u, "join", _} <- moves, do: u) ++ for({_, u} <- KeyStore.joined_members(came), do: u)

    # a room they left: everyone still in it; anyone else who left: them
    went = for {room_id, ^user_id, m, _} <- moves, m in ["leave", "ban"], do: room_id

    gone =
      for({_, u, m, _} <- moves, m in ["leave", "ban"], do: u) ++
        for({_, u} <- KeyStore.joined_members(went), do: u)

    changed =
      (Enum.map(keys, & &1.user_id) ++ Enum.map(signed, & &1.user_id) ++ joined_since)
      |> Enum.filter(&(&1 == user_id or MapSet.member?(sharing, &1)))
      |> Enum.uniq()

    left = gone |> Enum.reject(&(&1 == user_id or MapSet.member?(sharing, &1))) |> Enum.uniq()

    newest =
      (Enum.map(keys ++ signed, & &1.stream) ++ Enum.map(moves, &elem(&1, 3)))
      |> Enum.max(fn -> nil end)

    {changed, left, newest}
  end

  @doc """
  Forget a device that was signed out (its keys, and what waits for it),
  and let those who share a room with its user know.
  """
  @spec device_gone(String.t(), String.t()) :: :ok
  def device_gone(user_id, device_id) do
    :ok = KeyStore.forget_device(user_id, device_id)
    Wake.ring(sharing(user_id))
    :ok
  end

  # Who to ring when a user's keys change: whoever shares a room with them,
  # and their own other devices.
  defp sharing(user_id) do
    rooms = Store.joined_rooms(user_id)
    Enum.uniq([user_id | for({_, u} <- KeyStore.joined_members(rooms), do: u)])
  end

  # ── cross-signing ───────────────────────────────────────────────────────

  @doc "`POST /keys/device_signing/upload`."
  @spec upload_cross_signing(Auth.t(), map()) :: reply()
  def upload_cross_signing(%Auth{user_id: user_id}, body) do
    kept = KeyStore.cross_signing_keys_of(user_id)

    given =
      for usage <- Keys.usages(), key <- [body[usage <> "_key"]], key != nil, do: {usage, key}

    with {:ok, given} <- check_cross_signing(given, user_id),
         {:ok, master} <- master(given, kept),
         :ok <- subkeys_signed(given, user_id, master),
         :ok <- approved_if_replacing(given, kept, user_id) do
      new = for {usage, {key, _pub}} <- given, not same_as_kept?(kept, usage, key), do: {usage, key}

      # a new master: the subkeys it did not sign go with the old one
      if List.keymember?(new, "master", 0) and kept["master"] != nil do
        for usage <- Map.keys(kept), usage != "master", not List.keymember?(given, usage, 0),
            do: :ok = KeyStore.forget_cross_signing_key(user_id, usage)
      end

      for {usage, key} <- new,
          do: :ok = KeyStore.put_cross_signing_key(user_id, usage, Map.delete(key, "unsigned"))

      if new != [], do: Wake.ring(sharing(user_id))
      {200, %{}}
    end
  end

  defp check_cross_signing(given, user_id) do
    Enum.reduce_while(given, {:ok, []}, fn {usage, key}, {:ok, acc} ->
      case Keys.cross_signing_key(key, user_id, usage) do
        {:ok, pub} -> {:cont, {:ok, acc ++ [{usage, {key, pub}}]}}
        {:error, message} -> {:halt, error(400, "M_INVALID_PARAM", message)}
      end
    end)
  end

  defp master(given, kept) do
    case {List.keyfind(given, "master", 0), kept["master"]} do
      {{"master", {_key, pub}}, _} -> {:ok, pub}
      {nil, %{key: key}} -> {:ok, Keys.public_key(key)}
      {nil, nil} -> error(400, "M_MISSING_PARAM", "A master key comes first")
    end
  end

  defp subkeys_signed(given, user_id, master) do
    unsigned = for {usage, {key, _}} <- given, usage != "master", not Keys.signed?(key, user_id, master, master), do: usage

    case unsigned do
      [] -> :ok
      [usage | _] -> error(400, "M_INVALID_SIGNATURE", "#{usage}_key is not signed by the master key")
    end
  end

  # Checked last, so a request that is wrong anyway does not use the yes.
  defp approved_if_replacing(given, kept, user_id) do
    replacing? = Enum.any?(given, fn {usage, {key, _}} -> kept[usage] != nil and not same_as_kept?(kept, usage, key) end)

    cond do
      not replacing? -> :ok
      AccountManagement.take_reset(user_id) == :ok -> :ok
      true -> AccountManagement.reset_needed()
    end
  end

  defp same_as_kept?(kept, usage, key) do
    case kept[usage] do
      %{key: k} -> Keys.same?(k, key)
      nil -> false
    end
  end

  @doc "`POST /keys/signatures/upload`."
  @spec upload_signatures(Auth.t(), map()) :: reply()
  def upload_signatures(%Auth{user_id: me}, body) when is_map(body) do
    mine = KeyStore.cross_signing_keys_of(me)

    failures =
      for {user_id, objects} <- body,
          {key_id, object} <- (if is_map(objects), do: objects, else: [{"", nil}]),
          result <- [sign(me, mine, user_id, key_id, object)],
          result != :ok,
          reduce: %{} do
        acc ->
          {errcode, message} = result
          Map.update(acc, user_id, %{key_id => failure(errcode, message)}, &Map.put(&1, key_id, failure(errcode, message)))
      end

    Wake.ring(sharing(me))
    {200, %{"failures" => failures}}
  end

  defp failure(errcode, message), do: %{"errcode" => errcode, "error" => message}

  defp sign(_me, _mine, _user_id, _key_id, object) when not is_map(object),
    do: {"M_BAD_JSON", "Not a signed object"}

  # My own master key, signed by one of my devices.
  # One of my devices, signed by my self-signing key.
  defp sign(me, mine, me, key_id, object) do
    master_pub = mine["master"] && Keys.public_key(mine["master"].key)
    self_pub = mine["self_signing"] && Keys.public_key(mine["self_signing"].key)

    cond do
      key_id == master_pub ->
        devices =
          for row <- KeyStore.device_keys([me]),
              pub <- [Keys.device_ed25519(row.keys, row.device_id)],
              pub != nil,
              into: %{},
              do: {row.device_id, pub}

        with {:ok, key} <- add_signatures(object, mine["master"].key, me, devices) do
          :ok = KeyStore.put_cross_signing_key(me, "master", key)
        end

      device = KeyStore.device_keys(me, key_id) ->
        allowed = if self_pub, do: %{self_pub => self_pub}, else: %{}

        with {:ok, keys} <- add_signatures(object, device.keys, me, allowed) do
          :ok = KeyStore.put_device_keys(me, key_id, keys)
        end

      true ->
        {"M_NOT_FOUND", "No such key of yours"}
    end
  end

  # Another user's master key, signed by my user-signing key: kept apart,
  # for me alone.
  defp sign(me, mine, user_id, key_id, object) do
    theirs = if Matrix.local_user?(user_id), do: KeyStore.cross_signing_keys_of(user_id)["master"]
    user_pub = mine["user_signing"] && Keys.public_key(mine["user_signing"].key)

    cond do
      theirs == nil or Keys.public_key(theirs.key) != key_id ->
        {"M_NOT_FOUND", "No such master key"}

      user_pub == nil ->
        {"M_INVALID_SIGNATURE", "You have no user-signing key"}

      true ->
        kept = KeyStore.key_signatures(me, [user_id]) |> Enum.find(&(&1.key_id == key_id))
        before = if kept, do: kept.signatures, else: %{}

        with {:ok, key} <- add_signatures(object, Map.put(theirs.key, "signatures", before), me, %{user_pub => user_pub}) do
          :ok = KeyStore.put_key_signatures(me, user_id, key_id, %{me => key["signatures"][me]})
        end
    end
  end

  # The signatures `object` carries by keys in `allowed` (key name to
  # public key), each checked, added to the kept object: only if `object`
  # is the kept object, and at least one of them is new and good.
  defp add_signatures(object, kept, signer, allowed) do
    have = Keys.signatures_by(kept, signer)

    new =
      for {name, sig} <- Keys.signatures_by(object, signer),
          Map.has_key?(allowed, name),
          have[name] != sig,
          do: {name, sig}

    cond do
      not Keys.same?(object, kept) ->
        {"M_INVALID_SIGNATURE", "This is not the key kept here"}

      new == [] ->
        {"M_INVALID_SIGNATURE", "No new signature by a key that may sign this"}

      not Enum.all?(new, fn {name, _} -> Keys.signed?(object, signer, allowed[name], name) end) ->
        {"M_INVALID_SIGNATURE", "A signature does not check"}

      true ->
        {:ok, Enum.reduce(new, kept, fn {name, sig}, acc -> Keys.add_signature(acc, signer, name, sig) end)}
    end
  end

  # ── to-device ───────────────────────────────────────────────────────────

  @doc "`PUT /sendToDevice/{eventType}/{txnId}`."
  @spec send_to_device(Auth.t(), String.t(), String.t(), map()) :: reply()
  def send_to_device(%Auth{} = who, type, txn_id, body) do
    txn = who.device_id <> "/" <> txn_id

    with {:ok, messages} <- messages(body["messages"]) do
      if KeyStore.to_device_sent?(who.user_id, txn) do
        {200, %{}}
      else
        local = for {user_id, devices} <- messages, Matrix.local_user?(user_id), do: {user_id, devices}
        known = KeyStore.device_keys(Enum.map(local, &elem(&1, 0))) |> Enum.group_by(& &1.user_id, & &1.device_id)

        rows =
          for {user_id, devices} <- local,
              {device_id, content} <- devices,
              target <- targets(known[user_id] || [], device_id),
              do: %{user_id: user_id, device_id: target, event_type: type, content: content}

        cond do
          length(rows) > @max_to_device ->
            error(400, "M_LIMIT_EXCEEDED", "At most #{@max_to_device} messages at once")

          true ->
            case KeyStore.put_to_device(who.user_id, txn, rows) do
              :ok -> :ok
              {:error, _} -> raise "to-device messages not kept"
            end

            Wake.ring(rows |> Enum.map(& &1.user_id) |> Enum.uniq())
            {200, %{}}
        end
      end
    end
  end

  defp messages(%{} = messages) do
    if Enum.all?(messages, fn {u, devices} -> is_binary(u) and device_contents?(devices) end),
      do: {:ok, messages},
      else: error(400, "M_BAD_JSON", "messages must map users to devices to content objects")
  end

  defp messages(_), do: error(400, "M_BAD_JSON", "messages must be an object")

  defp device_contents?(%{} = devices), do: Enum.all?(devices, fn {d, c} -> is_binary(d) and is_map(c) end)
  defp device_contents?(_), do: false

  defp targets(known, "*"), do: known
  defp targets(known, device_id), do: if(device_id in known, do: [device_id], else: [])

  # ── sync ────────────────────────────────────────────────────────────────

  @doc """
  The part of `/sync` that is about encryption, for the calling device,
  since the token `since` (nil: a first sync):

    * `to_device`: the messages waiting for it. Those it was given under a
      token at or before `since` it has had, and are deleted; the rest are
      given, at most #{@to_device_per_sync}, and marked with a new token,
      which the sync's next token is then at least.
    * `device_lists`: `device_lists/2`, not on a first sync.
    * `counts` and `fallback`: its one-time keys left, and the algorithms
      whose fallback key it has not given out.
    * `token`: the newest place in the stream any of this came from, or nil.
  """
  @spec for_sync(Auth.t(), String.t() | nil) :: %{
          to_device: [map()],
          changed: [String.t()],
          left: [String.t()],
          counts: map(),
          fallback: [String.t()],
          token: String.t() | nil
        }
  def for_sync(%Auth{} = who, since) do
    {had, waiting} =
      who.user_id
      |> KeyStore.to_device(who.device_id)
      |> Enum.split_with(&(since != nil and &1.delivered != nil and &1.delivered <= since))

    :ok = KeyStore.forget_to_device(had)
    give = Enum.take(waiting, @to_device_per_sync)
    given_at = if give != [], do: KeyStore.stream()
    :ok = KeyStore.delivered(give, given_at)

    {changed, left, lists_at} = if since, do: device_lists(who.user_id, since), else: {[], [], nil}

    %{
      to_device: Enum.map(give, &%{"type" => &1.event_type, "sender" => &1.sender, "content" => &1.content}),
      changed: changed,
      left: left,
      counts: counts(who),
      fallback: KeyStore.unused_fallback_types(who.user_id, who.device_id),
      token: [given_at, lists_at] |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)
    }
  end

  defp error(status, errcode, message), do: {status, %{"errcode" => errcode, "error" => message}}
end
