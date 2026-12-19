# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Web.Auth.BrowserSessionsController do
  @moduledoc """
  The browser's own multi-account layout (`SessionCookie`), for a web
  front that lets a person switch between the accounts they signed into
  (web-next's account menu):

      POST /auth/sessions/primary  {username}     make that account's session primary
      POST /auth/sessions/remove   {usernames}    sign this browser out of those accounts

  Cookie only, like the rest of the login surface: the browser's
  `session_token` / `session_tokens` are what name the accounts, and a
  name this browser holds no live session for is simply not there
  (`primary` answers 404, `remove` skips it). Names, not ids: the front
  knows its accounts by the Mastodon API's id, which is an encoding of
  the row's id, while a local username is unique as it is.

  Why the front needs `primary`: the cookie-gated settings (login
  factors, devices) follow the primary session, so the person who just
  switched to another account in the front should find that account's
  settings there, not the previous one's.
  """

  import Plug.Conn

  alias SukhiFedi.Web.Auth.SessionCookie

  def primary(conn) do
    username = to_string(conn.body_params["username"] || "")

    case Enum.find(SessionCookie.all_sessions(conn), &(&1.account.username == username)) do
      nil -> json(conn, 404, %{error: "not_signed_in"})
      target -> conn |> SessionCookie.promote(target.account.id) |> json(200, %{ok: true})
    end
  end

  def remove(conn) do
    usernames =
      case conn.body_params["usernames"] do
        list when is_list(list) -> Enum.map(list, &to_string/1)
        _ -> []
      end

    ids =
      for %{account: account} <- SessionCookie.all_sessions(conn),
          account.username in usernames,
          do: account.id

    conn |> SessionCookie.remove_many(ids) |> json(200, %{ok: true})
  end

  defp json(conn, status, data) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(data))
  end
end
