# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Client.Profile do
  @moduledoc """
  Profiles (Client-Server API, "Profiles"): a user of this server's Matrix
  name is their sukhi account's display name, and their picture its avatar,
  when it was uploaded here (`SukhiFedi.Matrix.Client.Media.mxc_of_url/1`;
  a picture taken from elsewhere has no `mxc://` URI yet). There is one profile, the
  sukhi one, so it is changed in sukhi and not here: the capabilities say
  so (`m.set_displayname` off), and a `PUT` is refused.

  Until federation, only users of this server have a profile here; anyone
  else is not found. A suspended or deleted account has none either.
  """

  alias SukhiFedi.{Accounts, Matrix}
  alias SukhiFedi.Matrix.Client.{Auth, Media}

  @type reply :: {pos_integer(), map()}

  @fields ["displayname", "avatar_url"]

  @doc "`GET /profile/{userId}`, or one field of it (`displayname`, `avatar_url`)."
  @spec get(Auth.t(), String.t(), String.t() | nil) :: reply()
  def get(%Auth{}, user_id, which \\ nil) do
    case {profile(user_id), which} do
      {nil, _} -> error(404, "M_NOT_FOUND", "No such user here")
      {profile, nil} -> {200, profile}
      {profile, f} when f in @fields -> one(profile, f)
      _ -> error(404, "M_NOT_FOUND", "No such profile field")
    end
  end

  @doc "`PUT /profile/{userId}/{field}`: the name is changed in sukhi, not here."
  @spec put(Auth.t(), String.t(), String.t()) :: reply()
  def put(%Auth{user_id: user_id}, user_id, _field),
    do: error(403, "M_FORBIDDEN", "Change your name and picture in sukhi's own settings")

  def put(%Auth{}, _user_id, _field), do: error(403, "M_FORBIDDEN", "Not your profile")

  @doc """
  What a local user's profile holds, or nil if the ID names no live local
  account. Only what has a value is in it.
  """
  @spec profile(String.t()) :: map() | nil
  def profile(user_id) do
    with true <- Matrix.local_user?(user_id),
         "@" <> rest <- user_id,
         [username, _server] <- String.split(rest, ":", parts: 2),
         %{suspended_at: nil} = account <- Accounts.by_local_username(username),
         ^user_id <- Matrix.user_id(account.username) do
      of(account)
    else
      _ -> nil
    end
  end

  @doc "What a user's own join carries: their profile, from the account they signed in with."
  @spec own(Auth.t()) :: map()
  def own(%Auth{account: account}), do: of(account)

  defp of(account) do
    for {k, v} <- [
          {"displayname", Map.get(account, :display_name)},
          {"avatar_url", Media.mxc_of_url(Map.get(account, :avatar_url))}
        ],
        is_binary(v) and v != "",
        into: %{},
        do: {k, v}
  end

  # A field the user has not set is not found (the spec).
  defp one(profile, f) do
    case Map.fetch(profile, f) do
      {:ok, value} -> {200, %{f => value}}
      :error -> error(404, "M_NOT_FOUND", "#{f} is not set")
    end
  end

  defp error(status, errcode, message), do: {status, %{"errcode" => errcode, "error" => message}}
end
