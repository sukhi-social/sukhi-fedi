# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Plug do
  @moduledoc """
  The one door for the Matrix APIs: the router sends every `/_matrix/*` and
  `/.well-known/matrix/*` request here when the `:matrix` addon is on
  (Transport row of CODE_STYLE §1). The addon check is the router's; nothing
  here checks it again.

  Endpoints arrive one stage at a time (docs/MATRIX_POLYJUICE_PLAN.ja.md §4).
  Stage 1 (being known to other servers):

    * `GET /_matrix/key/v2/server` — our signing keys, signed
      (`SukhiFedi.Matrix.ServerKeys`)
    * `GET /_matrix/federation/v1/version` — what software answers
    * `GET /.well-known/matrix/server` — other servers: reach us on 443
    * `GET /.well-known/matrix/client` — clients: the homeserver's URL

  None of these needs a signature from the caller: they are how a caller
  finds out what to check against.

  Every other path gets what the spec gives for an endpoint a server does not
  implement: 404 `M_UNRECOGNIZED`; a known path with the wrong method gets
  405 `M_UNRECOGNIZED` (Client-Server API, "Common error codes"). A client
  reads that as "this server does not do that", not as "something is broken".
  """

  @behaviour Plug

  import Plug.Conn

  alias SukhiFedi.Matrix
  alias SukhiFedi.Matrix.ServerKeys

  @unrecognized JSON.encode!(%{"errcode" => "M_UNRECOGNIZED", "error" => "Unrecognized request"})

  @impl true
  def init(opts), do: opts

  @impl true
  # HEAD arrives as GET: the router runs Plug.Head first.
  def call(%Plug.Conn{method: method, path_info: path} = conn, _opts) do
    case {route(path), method} do
      {nil, _} -> unrecognized(conn)
      {endpoint, "GET"} -> endpoint(conn, endpoint)
      {_endpoint, _} -> wrong_method(conn)
    end
  end

  # The paths this stage answers. `/_matrix/key/v2/server/{keyId}` is the
  # deprecated form; servers still send it, and the answer is the same.
  defp route(["_matrix", "key", "v2", "server"]), do: :keys
  defp route(["_matrix", "key", "v2", "server", _key_id]), do: :keys
  defp route(["_matrix", "federation", "v1", "version"]), do: :version
  defp route([".well-known", "matrix", "server"]), do: :well_known_server
  defp route([".well-known", "matrix", "client"]), do: :well_known_client
  defp route(_), do: nil

  defp endpoint(conn, :keys), do: json(conn, ServerKeys.document())

  defp endpoint(conn, :version) do
    json(conn, %{
      "server" => %{
        "name" => "sukhi-fedi",
        "version" => SukhiFedi.Web.NodeinfoController.software_version()
      }
    })
  end

  defp endpoint(conn, :well_known_server) do
    conn
    |> put_resp_header("cache-control", "max-age=3600, public")
    |> json(%{"m.server" => Matrix.federation_address()})
  end

  # A web client (Element) reads this from another origin, so it must be
  # allowed to: the spec asks for CORS on it.
  defp endpoint(conn, :well_known_client) do
    conn
    |> put_resp_header("access-control-allow-origin", "*")
    |> put_resp_header("cache-control", "max-age=3600, public")
    |> json(%{"m.homeserver" => %{"base_url" => Matrix.client_base_url()}})
  end

  defp json(conn, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, JSON.encode!(body))
  end

  @doc "404 `M_UNRECOGNIZED`: the endpoint is not one this server implements."
  @spec unrecognized(Plug.Conn.t()) :: Plug.Conn.t()
  def unrecognized(conn) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, @unrecognized)
  end

  defp wrong_method(conn) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(405, @unrecognized)
  end
end
