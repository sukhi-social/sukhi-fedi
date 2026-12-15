# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Client.Media do
  @moduledoc """
  The Matrix content repository (Client-Server API, "Content repository"),
  on sukhi's own uploads: a file a Matrix client sends is stored as any
  upload is (`SukhiFedi.Addons.Media.create_from_upload/3`: the object
  store, the size cap, Exif taken out of images), and read back from there
  (`SukhiFedi.Web.Uploads`, which also locks the answer down).

  A file's `mxc://` URI names its upload key, so any upload of this server
  has one, a profile picture too (`mxc_of_url/1`). The key is random and
  the file is readable at `/uploads/<key>` already, so the URI gives away
  nothing the key does not.

  Served: `POST /_matrix/media/v3/upload` and, signed in as the spec now
  asks, `GET /_matrix/client/v1/media/config`, `download` and `thumbnail`.
  A thumbnail is the file itself: nothing is resized yet. The old
  unauthenticated `/_matrix/media/v3/download` is not served (the spec froze
  it in v1.11).
  """

  import Plug.Conn

  alias SukhiFedi.{Addons, Matrix}
  alias SukhiFedi.Matrix.Client.Auth
  alias SukhiFedi.Web.Uploads

  # What create_from_upload/3 takes in one piece.
  @max_bytes 8 * 1024 * 1024

  @doc "`GET /_matrix/client/v1/media/config`."
  @spec config(Auth.t()) :: {200, map()}
  def config(%Auth{}), do: {200, %{"m.upload.size" => @max_bytes}}

  @doc """
  `POST /_matrix/media/v3/upload`: the body is the file, `filename` in the
  query its name, `Content-Type` its type. Answers `{status, body}`, or
  `{:error, status, body}` once the connection has been read from.
  """
  @spec upload(Plug.Conn.t(), Auth.t()) :: {Plug.Conn.t(), {pos_integer(), map()}}
  def upload(conn, %Auth{account: %{id: account_id}}) do
    case read_body(conn, length: @max_bytes, read_length: 1_000_000) do
      {:ok, "", conn} ->
        {conn, error(400, "M_BAD_JSON", "The file is empty")}

      {:ok, bytes, conn} ->
        type = content_type(conn)
        attrs = %{"filename" => filename(fetch_query_params(conn).query_params["filename"], type), "content_type" => type}
        {conn, store(account_id, bytes, attrs)}

      {:more, _partial, conn} ->
        {conn, error(413, "M_TOO_LARGE", "The file is larger than #{@max_bytes} bytes")}

      {:error, _} ->
        {conn, error(400, "M_UNKNOWN", "The file could not be read")}
    end
  end

  defp store(account_id, bytes, attrs) do
    case Addons.Media.create_from_upload(account_id, bytes, attrs) do
      {:ok, media} ->
        case mxc_of_url(media.url) do
          nil -> error(500, "M_UNKNOWN", "The file was stored where it cannot be named")
          mxc -> {200, %{"content_uri" => mxc}}
        end

      {:error, :file_too_large} ->
        error(413, "M_TOO_LARGE", "The file is too large")

      {:error, :s3_not_configured} ->
        error(503, "M_UNKNOWN", "This server has no place for files")

      {:error, _} ->
        error(500, "M_UNKNOWN", "The file could not be stored")
    end
  end

  @doc """
  `GET /_matrix/client/v1/media/download/{serverName}/{mediaId}[/{fileName}]`
  and `.../thumbnail/...`: the file, or an error to send as JSON.
  """
  @spec download(Plug.Conn.t(), Auth.t(), String.t(), String.t(), String.t() | nil) ::
          Plug.Conn.t() | {pos_integer(), map()}
  def download(conn, %Auth{}, server_name, media_id, file_name \\ nil) do
    with :ok <- ours(server_name),
         {:ok, key} <- key(media_id) do
      case Uploads.fetch(key) do
        {:ok, body, ct} ->
          conn
          # an mxc URI names one file forever
          |> put_resp_header("cache-control", "private, max-age=31536000, immutable")
          |> Uploads.send_file_body(body, ct, file_name)

        {:error, :not_found} ->
          not_found()

        {:error, :not_configured} ->
          error(404, "M_NOT_FOUND", "This server has no place for files")

        {:error, :failed} ->
          error(502, "M_UNKNOWN", "The file could not be read just now")
      end
    end
  end

  @doc "The `mxc://` URI of a file uploaded to this server, from its URL, or nil."
  @spec mxc_of_url(String.t() | nil) :: String.t() | nil
  def mxc_of_url(url) do
    case Uploads.key_of_url(url) do
      nil -> nil
      key -> "mxc://" <> Matrix.server_name() <> "/" <> Base.url_encode64(key, padding: false)
    end
  end

  # Until federation, a file of another server is not one we have.
  defp ours(server_name) do
    if server_name == Matrix.server_name(), do: :ok, else: not_found()
  end

  defp key(media_id) do
    with {:ok, key} <- Base.url_decode64(media_id, padding: false),
         true <- String.valid?(key) and key != "" and ".." not in String.split(key, "/") do
      {:ok, key}
    else
      _ -> not_found()
    end
  end

  defp content_type(conn) do
    case get_req_header(conn, "content-type") do
      [ct | _] -> ct |> String.split(";") |> hd() |> String.trim() |> String.downcase()
      [] -> "application/octet-stream"
    end
  end

  # The stored file's name ends in an extension, so it reads back with its
  # type (`SukhiFedi.Web.Uploads.content_type/1`); a name without one gets
  # the one its type has.
  defp filename(name, type) do
    name = if is_binary(name) and name != "", do: Path.basename(name), else: "upload"

    case {Path.extname(name), MIME.extensions(type)} do
      {"", [ext | _]} -> name <> "." <> ext
      _ -> name
    end
  end

  defp not_found, do: error(404, "M_NOT_FOUND", "No such file")
  defp error(status, errcode, message), do: {status, %{"errcode" => errcode, "error" => message}}
end
