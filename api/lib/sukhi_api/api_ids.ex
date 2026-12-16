# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.ApiIds do
  @moduledoc """
  The IDs a request names, made UUIDs once, right after its route is found (`SukhiApi.Router`):
  the handlers and the gateway see a UUID only.

  A client may send an ID in three forms: the UUID, its `s1k` form (the official web shows it in
  URLs), or the number the server gave before UUIDv7, which a client may still hold. A number says
  nothing of what it numbered (every table counted from 1), so the route says it: `:id` in
  `/api/v1/statuses/:id` is a status, in `/api/v1/accounts/:id` an account, in
  `/api/v1/notifications/:id` a notification, in `/api/v1/polls/:id` a poll; the cursors of a
  timeline (or of a conversation's statuses) name statuses, those of `/api/v1/notifications`
  notifications. Other IDs pass as they came.

  An ID that is a UUID already costs nothing. The others go to the gateway in one call
  (`SukhiFedi.Views.Ids.to_uuids/1`); one it cannot turn into a UUID stays as it came, so the
  handler answers it as before (not found, or no cursor). With the gateway down, the request
  stays as it came too: its handler meets the same outage and says so.
  """

  alias SukhiApi.GatewayRpc

  @path_kinds %{
    "statuses" => :status,
    "accounts" => :account,
    "notifications" => :notification,
    "polls" => :poll,
    "media" => :media
  }

  @cursors ~w(max_id since_id min_id)

  @doc "`req` with the IDs its route `pattern` names made UUIDs where they can be."
  @spec to_uuids(map(), String.t()) :: map()
  def to_uuids(req, pattern) do
    params = req[:path_params] || %{}
    query = URI.query_decoder(req[:query] || "") |> Enum.to_list()

    in_path =
      for {key, kind} <- path_kind(pattern), w <- want({:path, key}, params[key], kind), do: w

    in_query =
      for kind <- cursor_kind(pattern),
          {{key, v}, i} <- Enum.with_index(query),
          key in @cursors,
          w <- want({:query, i}, v, kind),
          do: w

    wanted = in_path ++ in_query

    case wanted do
      [] -> req
      _ -> apply_ids(req, params, query, wanted)
    end
  end

  # `:id` right after a segment that says what it is
  defp path_kind(pattern) do
    case String.split(pattern, "/", trim: true) do
      ["api", "v1", kind, ":id" | _] -> for k <- List.wrap(@path_kinds[kind]), do: {"id", k}
      ["api", "v1-bonfire", "groups", ":id" | _] -> [{"id", :account}]
      _ -> []
    end
  end

  defp cursor_kind("/api/v1/timelines/" <> _), do: [:status]
  defp cursor_kind("/api/v1/accounts/:id/statuses"), do: [:status]
  defp cursor_kind("/api/v1/conversations/:id/statuses"), do: [:status]
  defp cursor_kind("/api/v1/notifications"), do: [:notification]
  defp cursor_kind(_), do: []

  defp want(_place, v, _kind) when not is_binary(v) or v == "", do: []

  defp want(place, v, kind) do
    case SukhiShared.Uuid.cast(v) do
      {:ok, _} -> []
      :error -> [{place, v, kind}]
    end
  end

  defp apply_ids(req, params, query, wanted) do
    pairs = Enum.map(wanted, fn {_, v, kind} -> {v, kind} end)

    case GatewayRpc.run(SukhiFedi.Views.Ids, :to_uuids, [pairs]) do
      {:ok, uuids} when length(uuids) == length(wanted) ->
        found = for {{place, _, _}, uuid} <- Enum.zip(wanted, uuids), uuid, do: {place, uuid}
        put_ids(req, params, query, found)

      _ ->
        req
    end
  end

  defp put_ids(req, _params, _query, []), do: req

  defp put_ids(req, params, query, found) do
    params =
      Enum.reduce(found, params, fn
        {{:path, key}, uuid}, acc -> Map.put(acc, key, uuid)
        _, acc -> acc
      end)

    by_index = for {{:query, i}, uuid} <- found, into: %{}, do: {i, uuid}

    query =
      query
      |> Enum.with_index()
      |> Enum.map(fn {{k, v}, i} -> {k, Map.get(by_index, i, v)} end)

    req = Map.put(req, :path_params, params)
    if by_index == %{}, do: req, else: Map.put(req, :query, URI.encode_query(query))
  end
end
