# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Client.Devices do
  @moduledoc """
  A user's own devices (`/devices`). Each function answers `{status, body}`,
  as `SukhiFedi.Matrix.Client`'s do.

  A device is a sign-in: an OAuth token of the account granted for that
  device (`urn:matrix:client:device:<id>`, as `SukhiFedi.Matrix.Client.Auth`
  reads it), not revoked, and live or still refreshable
  (`SukhiFedi.OAuth.scoped_sessions/2`). So the list is always what can
  still call in, and nothing else keeps it. It goes by its app's name until
  the user names it (`SukhiFedi.Matrix.Store.Devices`); when it was last
  seen is when its token was last used.

  Only one's own devices are listed or named: the endpoints take no user,
  so there is nothing else to check. Signing a device out is refused for
  now: the spec asks for the user to be confirmed again first, and sukhi
  has no page for that yet (docs/MATRIX_POLYJUICE_PLAN.ja.md §6 Q6).
  """

  alias SukhiFedi.OAuth
  alias SukhiFedi.Matrix.Client.Auth
  alias SukhiFedi.Matrix.Store.Devices, as: DeviceStore

  @type reply :: {pos_integer(), map()}
  @type session :: %{scopes: [String.t()], app_name: String.t() | nil, last_used_at: DateTime.t() | nil}

  @device "urn:matrix:client:device:"
  @max_name 100

  @doc "`GET /devices`."
  @spec list(Auth.t()) :: reply()
  def list(%Auth{} = who), do: {200, %{"devices" => devices(who)}}

  @doc "`GET /devices/{deviceId}`."
  @spec get(Auth.t(), String.t()) :: reply()
  def get(%Auth{} = who, device_id) do
    case Enum.find(devices(who), &(&1["device_id"] == device_id)) do
      nil -> not_found()
      device -> {200, device}
    end
  end

  @doc "`PUT /devices/{deviceId}`: its `display_name`."
  @spec put(Auth.t(), String.t(), map()) :: reply()
  def put(%Auth{} = who, device_id, body) do
    with :ok <- known(who, device_id) do
      case body["display_name"] do
        nil ->
          {200, %{}}

        name when is_binary(name) and name != "" ->
          if String.length(name) <= @max_name do
            :ok = DeviceStore.put_name(who.user_id, device_id, name)
            {200, %{}}
          else
            error(400, "M_INVALID_PARAM", "display_name is longer than #{@max_name} characters")
          end

        _ ->
          error(400, "M_INVALID_PARAM", "display_name must be a string")
      end
    end
  end

  @doc "`DELETE /devices/{deviceId}` and `POST /delete_devices`: not yet."
  @spec delete(Auth.t()) :: reply()
  def delete(%Auth{}),
    do: error(403, "M_FORBIDDEN", "Devices cannot be signed out from a Matrix client yet")

  @doc """
  The devices these sign-ins make, for `user_id`, as `/devices` shows them,
  the newest seen first. A device signed in more than once is one device,
  last seen at its latest use. `names` are the names the user gave
  (`SukhiFedi.Matrix.Store.Devices.names/1`).
  """
  @spec from_sessions([session()], String.t(), %{{String.t(), String.t()} => String.t()}) :: [map()]
  def from_sessions(sessions, user_id, names) do
    sessions
    |> Enum.flat_map(fn s -> for @device <> id <- s.scopes, id != "", do: {id, s} end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {id, sessions} ->
      seen = sessions |> Enum.map(&ms(&1.last_used_at)) |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)
      app = sessions |> Enum.map(& &1.app_name) |> Enum.find(&is_binary/1)
      name = names[{user_id, id}] || app

      %{"device_id" => id, "display_name" => name, "last_seen_ts" => seen}
      |> Enum.reject(fn {_, v} -> v == nil end)
      |> Map.new()
    end)
    |> Enum.sort_by(&{-(&1["last_seen_ts"] || 0), &1["device_id"]})
  end

  defp devices(%Auth{account: %{id: account_id}} = who) do
    account_id
    |> OAuth.scoped_sessions(@device)
    |> from_sessions(who.user_id, DeviceStore.names([who.user_id]))
  end

  defp known(who, device_id) do
    if Enum.any?(devices(who), &(&1["device_id"] == device_id)), do: :ok, else: not_found()
  end

  defp ms(nil), do: nil
  defp ms(%DateTime{} = at), do: DateTime.to_unix(at, :millisecond)

  defp not_found, do: error(404, "M_NOT_FOUND", "No such device")

  defp error(status, errcode, message), do: {status, %{"errcode" => errcode, "error" => message}}
end
