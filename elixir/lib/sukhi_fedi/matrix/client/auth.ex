# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Client.Auth do
  @moduledoc """
  Who is calling the Matrix Client-Server API: the one check at its boundary
  (`SukhiFedi.Matrix.Plug` runs it before every endpoint that needs a user;
  nothing behind it checks again).

  The caller holds an OAuth access token from our own server
  (`SukhiFedi.OAuth.verify_bearer/1`), sent as `Authorization: Bearer`. It is
  let in when

    * the token is live and bound to an account (an app's own
      client-credentials token is no user),
    * the account is local and not suspended,
    * the token was granted for the Matrix API (`urn:matrix:client:api:*`) and
      names exactly one device (`urn:matrix:client:device:<id>`). A Mastodon
      token of the same person is not enough: they consented to something
      else.

  The answer is the Matrix ID the account goes by (`SukhiFedi.Matrix.user_id/1`)
  and the device. Errors are the Client-Server API's own (`M_MISSING_TOKEN`,
  `M_UNKNOWN_TOKEN` with `soft_logout` for an expired one, so the client
  refreshes instead of signing out).
  """

  alias SukhiFedi.{Matrix, OAuth}

  @api "urn:matrix:client:api:*"
  @device "urn:matrix:client:device:"

  @enforce_keys [:user_id, :device_id, :account]
  defstruct [:user_id, :device_id, :account]

  @type t :: %__MODULE__{user_id: String.t(), device_id: String.t(), account: map()}
  @type error :: {:error, pos_integer(), map()}

  @spec authenticate(Plug.Conn.t()) :: {:ok, t()} | error()
  def authenticate(%Plug.Conn{} = conn) do
    with {:ok, token} <- bearer(conn),
         {:ok, %{account: account, scopes: scopes}} <- verify(token),
         :ok <- usable(account),
         {:ok, device_id} <- device(scopes),
         {:ok, user_id} <- user_id(account) do
      {:ok, %__MODULE__{user_id: user_id, device_id: device_id, account: account}}
    end
  end

  defp bearer(conn) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer " <> token | _] when token != "" -> {:ok, String.trim(token)}
      _ -> error(401, "M_MISSING_TOKEN", "Missing access token")
    end
  end

  defp verify(token) do
    case OAuth.verify_bearer(token) do
      {:ok, %{account: %{}}} = ok -> ok
      {:ok, _no_account} -> error(401, "M_UNKNOWN_TOKEN", "This token is not a user's")
      {:error, :expired} -> error(401, "M_UNKNOWN_TOKEN", "Access token has expired", %{"soft_logout" => true})
      {:error, _} -> error(401, "M_UNKNOWN_TOKEN", "Unknown access token")
    end
  end

  defp usable(%{domain: domain}) when is_binary(domain), do: error(403, "M_FORBIDDEN", "Not a local account")
  defp usable(%{suspended_at: %DateTime{}}), do: error(403, "M_USER_SUSPENDED", "This account is suspended")
  defp usable(_), do: :ok

  defp device(scopes) do
    devices = for @device <> id <- scopes, do: id

    case {@api in scopes, devices} do
      {true, [id]} -> {:ok, id}
      _ -> error(403, "M_FORBIDDEN", "This token was not granted for the Matrix API and one device")
    end
  end

  defp user_id(%{username: username}) do
    case Matrix.user_id(username) do
      nil -> error(403, "M_FORBIDDEN", "This account's name cannot be a Matrix ID")
      id -> {:ok, id}
    end
  end

  defp error(status, errcode, message, extra \\ %{}),
    do: {:error, status, Map.merge(%{"errcode" => errcode, "error" => message}, extra)}
end
