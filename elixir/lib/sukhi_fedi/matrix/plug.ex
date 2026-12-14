# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Plug do
  @moduledoc """
  The one door for the Matrix APIs: the router sends every `/_matrix/*`
  request here when the `:matrix` addon is on (Transport row of CODE_STYLE §1).

  Endpoints arrive here one stage at a time (docs/MATRIX_POLYJUICE_PLAN.ja.md §4),
  each behind the checks that stage brings. Until then every request gets the
  answer the spec gives for an endpoint a server does not implement: 404 with
  `M_UNRECOGNIZED` (Client-Server API, "Common error codes"). A client reads
  that as "this server does not do that", not as "something is broken".
  """

  @behaviour Plug

  @unrecognized JSON.encode!(%{"errcode" => "M_UNRECOGNIZED", "error" => "Unrecognized request"})

  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts), do: unrecognized(conn)

  @doc "404 `M_UNRECOGNIZED`: the endpoint is not one this server implements."
  @spec unrecognized(Plug.Conn.t()) :: Plug.Conn.t()
  def unrecognized(conn) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, @unrecognized)
  end
end
