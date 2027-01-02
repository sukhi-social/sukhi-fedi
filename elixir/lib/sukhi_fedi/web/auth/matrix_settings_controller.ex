# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Web.Auth.MatrixSettingsController do
  @moduledoc """
  The Matrix part of a user's settings (web-next's `/settings/matrix`): the
  account page a Matrix client sends its user to
  (`SukhiFedi.Matrix.AccountManagement`).

      GET  /settings/matrix/state                         {user_id, devices, reset_until}
      POST /settings/matrix/devices/:device_id/sign_out   {password?|reauth_code?}
      POST /settings/matrix/reset                         {password?|reauth_code?} → {reset_until}

  Session-cookie only, as every settings change (`SecurityController`).
  Signing a device out and approving a new set of cross-signing keys could
  lock the user out or let someone else in, so both re-prove the owner
  the one way sukhi has (`SecurityController.reauth_ok/2`). What is behind it,
  the addon or sukhi-matrix, is `SukhiFedi.MatrixAccount`'s to know; with
  neither, the router answers 404 for all of it.
  """

  import Plug.Conn

  alias SukhiFedi.MatrixAccount
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Web.Auth.{SecurityController, SessionCookie}

  def state(conn) do
    with_account(conn, fn account ->
      case MatrixAccount.state(account) do
        {:ok, state} -> json(conn, 200, state)
        {:error, reason} -> refuse(conn, reason)
      end
    end)
  end

  def sign_out(conn) do
    with_account(conn, fn account ->
      with :ok <- SecurityController.reauth_ok(conn, account),
           :ok <- MatrixAccount.sign_out(account, to_string(conn.path_params["device_id"])) do
        json(conn, 200, %{ok: true})
      else
        {:error, reason} -> refuse(conn, reason)
      end
    end)
  end

  def reset(conn) do
    with_account(conn, fn account ->
      with :ok <- SecurityController.reauth_ok(conn, account),
           {:ok, until} <- MatrixAccount.approve_reset(account) do
        json(conn, 200, %{reset_until: until})
      else
        {:error, reason} -> refuse(conn, reason)
      end
    end)
  end

  defp with_account(conn, fun) do
    case SessionCookie.account(conn) do
      %Account{} = account -> fun.(account)
      nil -> json(conn, 401, %{error: "unauthorized"})
    end
  end

  defp refuse(conn, :reauth), do: json(conn, 403, %{error: "reauth"})
  defp refuse(conn, :not_found), do: json(conn, 404, %{error: "not_found"})
  # never signed in to Matrix: there are no keys to replace
  defp refuse(conn, :no_matrix_account), do: json(conn, 409, %{error: "no_matrix_account"})
  # sukhi-matrix did not answer: nothing was approved
  defp refuse(conn, :unavailable), do: json(conn, 503, %{error: "matrix_unavailable"})

  defp json(conn, status, data) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(data))
  end
end
