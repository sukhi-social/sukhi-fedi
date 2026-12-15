# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Web.Uploads do
  @moduledoc """
  The one place an uploaded file leaves the object store for a reader.
  Uploads live in the S3-compatible store under a random key
  (`SukhiFedi.Addons.Media.create_from_upload/3`); readers get them through
  this server, at `/uploads/<key>` (the router) and through the Matrix
  media API (`SukhiFedi.Matrix.Client.Media`), never from the store.

  Whatever the door, a file goes out locked down the same way: it is data,
  never a page of ours. A sandboxing CSP, no sniffing, and anything that is
  not plainly an image, a video or a sound is a download, so an uploaded
  `.html` or `.svg` cannot run script on our origin.
  """

  import Plug.Conn

  require Logger

  @doc """
  `GET /uploads/<key>`: the file, or 400 for a path that climbs, 503 with
  no store, 404 or 502 from the store.
  """
  @spec serve(Plug.Conn.t(), [String.t()]) :: Plug.Conn.t()
  def serve(conn, path_segments) do
    if Enum.any?(path_segments, &(&1 == "..")) do
      send_resp(conn, 400, "")
    else
      case fetch(Enum.join(path_segments, "/")) do
        {:ok, body, ct} ->
          conn
          # Upload keys are random and content-addressed by birth — a given
          # `/uploads/<key>` never changes — so let browsers and any CDN in
          # front cache it hard instead of re-proxying the full bytes
          # through the BEAM from rustfs on every view.
          |> put_resp_header("cache-control", "public, max-age=31536000, immutable")
          |> send_file_body(body, ct)

        {:error, :not_configured} -> send_resp(conn, 503, "media backend not configured")
        {:error, :not_found} -> send_resp(conn, 404, "")
        {:error, :failed} -> send_resp(conn, 502, "")
      end
    end
  end

  @doc "The file under `key`, with its content type."
  @spec fetch(String.t()) :: {:ok, binary(), String.t()} | {:error, :not_configured | :not_found | :failed}
  def fetch(key) do
    if s3_enabled?() do
      case ExAws.S3.get_object(s3_bucket(), key) |> ExAws.request() do
        {:ok, %{body: body, headers: headers}} ->
          {:ok, body, stored_type(header_value(headers, "content-type"), key)}

        {:error, {:http_error, 404, _}} ->
          {:error, :not_found}

        {:error, reason} ->
          Logger.warning("uploads: s3 get_object failed key=#{key} reason=#{inspect(reason)}")
          {:error, :failed}
      end
    else
      {:error, :not_configured}
    end
  end

  @doc """
  Send a file's bytes, locked down (see the moduledoc). `filename`, when
  given, is what a download is saved as.
  """
  @spec send_file_body(Plug.Conn.t(), binary(), String.t(), String.t() | nil) :: Plug.Conn.t()
  def send_file_body(conn, body, ct, filename \\ nil) do
    conn
    |> put_resp_content_type(ct)
    # Media is data, never executable. Lock the response down so an
    # uploaded `.html` / `.svg` can't run script in our origin, stop
    # MIME sniffing, and force non-media types to download rather than
    # render as a page. (Overrides the gateway's general CSP.)
    |> put_resp_header("content-security-policy", "default-src 'none'; sandbox")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("content-disposition", disposition(ct, filename))
    |> send_resp(200, body)
  end

  @doc "The key of a file uploaded here, from its URL (`https://<domain>/uploads/<key>`), or nil."
  @spec key_of_url(String.t() | nil) :: String.t() | nil
  def key_of_url(url) when is_binary(url) do
    domain = SukhiFedi.Config.domain!()

    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port, path: "/uploads/" <> key, query: nil}
      when scheme in ["http", "https"] and key != "" ->
        here = if port in [nil, 80, 443], do: host, else: "#{host}:#{port}"
        if here == domain and ".." not in String.split(key, "/"), do: key

      _ ->
        nil
    end
  end

  def key_of_url(_), do: nil

  # Real media renders inline; anything else (an uploaded text/html or
  # image/svg+xml, which can carry script) is forced to download so it
  # can't render as a page in our origin.
  defp disposition(ct, nil), do: kind(ct)
  defp disposition(ct, filename), do: kind(ct) <> "; filename*=UTF-8''" <> URI.encode(filename, &URI.char_unreserved?/1)

  defp kind("image/svg+xml"), do: "attachment"
  defp kind("image/" <> _), do: "inline"
  defp kind("video/" <> _), do: "inline"
  defp kind("audio/" <> _), do: "inline"
  defp kind(_), do: "attachment"

  # Files are put without a type, so the store answers with its default;
  # the name the file was stored under says more.
  defp stored_type(ct, key) when ct in [nil, "binary/octet-stream", "application/octet-stream"], do: content_type(key)
  defp stored_type(ct, _key), do: ct

  defp header_value(headers, name) when is_list(headers) do
    target = String.downcase(name)

    Enum.find_value(headers, fn
      {k, v} -> if String.downcase(to_string(k)) == target, do: v
      _ -> nil
    end)
  end

  defp header_value(_, _), do: nil

  defp s3_enabled?, do: Application.get_env(:sukhi_fedi, :s3, [])[:enabled] == true
  defp s3_bucket, do: Application.get_env(:sukhi_fedi, :s3, [])[:bucket] || "media"

  @doc "The content type a file's name says it is."
  @spec content_type(String.t()) :: String.t()
  def content_type(path) do
    case Path.extname(path) |> String.downcase() do
      ".png" -> "image/png"
      ".jpg" -> "image/jpeg"
      ".jpeg" -> "image/jpeg"
      ".gif" -> "image/gif"
      ".webp" -> "image/webp"
      ".svg" -> "image/svg+xml"
      ".ico" -> "image/x-icon"
      ".mp4" -> "video/mp4"
      ".webm" -> "video/webm"
      ".mp3" -> "audio/mpeg"
      ".ogg" -> "audio/ogg"
      # SvelteKit ビルド成果物。.js は ES module として読まれるので
      # text/javascript が必須(application/octet-stream だと browser
      # が module load を拒否する)。
      ".js" -> "text/javascript"
      ".mjs" -> "text/javascript"
      ".css" -> "text/css"
      ".html" -> "text/html; charset=utf-8"
      ".json" -> "application/json"
      ".map" -> "application/json"
      # PWA の manifest。octet-stream だと browser が読まずに捨てる。
      ".webmanifest" -> "application/manifest+json"
      ".woff" -> "font/woff"
      ".woff2" -> "font/woff2"
      ".ttf" -> "font/ttf"
      _ -> MIME.from_path(path)
    end
  end
end
