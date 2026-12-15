# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Web.Auth.MatrixSettingsController do
  @moduledoc """
  The Matrix part of a user's settings (`/settings/matrix` page in the
  SPA): the account page a Matrix client sends its user to
  (`SukhiFedi.Matrix.AccountManagement`).

      GET  /settings/matrix/state                         {user_id, devices, reset_until}
      POST /settings/matrix/devices/:device_id/sign_out   {password?|reauth_code?}
      POST /settings/matrix/reset                         {password?|reauth_code?} → {reset_until}

  Session-cookie only, as every settings change (`SecurityController`).
  Signing a device out and approving a new set of cross-signing keys could
  lock the user out or let someone else in, so both re-prove the owner
  the one way sukhi has (`SecurityController.reauth_ok/2`). The router
  answers 404 for all of it when the Matrix addon is off.
  """

  import Plug.Conn

  alias SukhiFedi.Matrix
  alias SukhiFedi.Matrix.AccountManagement
  alias SukhiFedi.Matrix.Client.Devices
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Web.Auth.{SecurityController, SessionCookie}

  def state(conn) do
    with_user(conn, fn account, user_id ->
      json(conn, 200, %{
        user_id: user_id,
        devices: Devices.of(account.id, user_id),
        reset_until: AccountManagement.reset_until(user_id)
      })
    end)
  end

  def sign_out(conn) do
    with_user(conn, fn account, user_id ->
      with :ok <- SecurityController.reauth_ok(conn, account),
           :ok <- Devices.sign_out(account.id, user_id, to_string(conn.path_params["device_id"])) do
        json(conn, 200, %{ok: true})
      else
        {:error, :reauth} -> json(conn, 403, %{error: "reauth"})
        {:error, :not_found} -> json(conn, 404, %{error: "not_found"})
      end
    end)
  end

  def reset(conn) do
    with_user(conn, fn account, user_id ->
      case SecurityController.reauth_ok(conn, account) do
        :ok -> json(conn, 200, %{reset_until: AccountManagement.approve_reset(user_id)})
        {:error, :reauth} -> json(conn, 403, %{error: "reauth"})
      end
    end)
  end

  # The signed-in account, as the Matrix user it goes by; one whose name
  # cannot be a Matrix ID has nothing here.
  defp with_user(conn, fun) do
    case SessionCookie.account(conn) do
      %Account{} = account ->
        case Matrix.user_id(account.username) do
          nil -> json(conn, 404, %{error: "not_found"})
          user_id -> fun.(account, user_id)
        end

      nil ->
        json(conn, 401, %{error: "unauthorized"})
    end
  end

  defp json(conn, status, data) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(data))
  end
end
