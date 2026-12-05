# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Addons.Media do
  @moduledoc """
  Media addon — server-side multipart uploads and presigned URL
  generation. Two upload modes:

  * **Server-side (Mastodon `POST /api/v1/media`)** —
    `create_from_upload/3` accepts the file bytes already received by
    the api plugin node, PUTs them to the S3-compatible store, and
    inserts a `Media` row. Inline size caps at `@max_inline_bytes`
    (the distributed Erlang transport limit).

  * **Presigned client-direct upload** — `generate_upload_url/3`
    returns an S3 PUT URL the client uses directly. Not exposed via
    the Mastodon REST surface yet (Mastodon clients always POST bytes
    to the server); kept here for future use.

  There is no on-disk path. Both modes need S3 configured — without
  it `create_from_upload/3` stops at `{:error, :s3_not_configured}`
  rather than falling back to the filesystem, so an instance either
  has object storage or has no uploads.

    * `S3_BUCKET` (default `"sukhi-media"`)
    * `S3_REGION` (default `"auto"`)
    * `S3_ENDPOINT` — e.g. `https://<account>.r2.cloudflarestorage.com`
      (in prod: the rustfs accessory)
    * `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`
    * `S3_PUBLIC_URL` — CDN URL

  Stored bytes are never addressed by their S3 URL from outside. The
  row's `url` is always `https://<domain>/uploads/<key>` and the
  gateway route proxies it back out of the store, so the bucket's
  location and credentials stay one instance's business.
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  use SukhiFedi.Addon, id: :media

  require Logger
  import Ecto.Query
  alias SukhiFedi.Repo
  alias SukhiFedi.Views.{Media, Note}

  @max_inline_bytes 8 * 1024 * 1024

  # ── server-side upload ───────────────────────────────────────────────────

  @doc """
  Persist an uploaded file. `file_bytes` must already be in memory on
  the gateway (the api plugin node forwards it via `:rpc`). Caps the
  inline size at #{@max_inline_bytes} bytes to keep distributed Erlang
  happy; larger uploads need the presigned-URL flow (deferred).

  Attrs map can carry `description`, `filename`, `content_type`.
  """
  @spec create_from_upload(String.t(), binary(), map()) ::
          {:ok, Media.t()} | {:error, atom() | {:validation, map()}}
  def create_from_upload(account_id, file_bytes, attrs)
      when is_uuid(account_id) and is_binary(file_bytes) and is_map(attrs) do
    cond do
      byte_size(file_bytes) == 0 ->
        {:error, :empty_upload}

      byte_size(file_bytes) > @max_inline_bytes ->
        {:error, :file_too_large}

      true ->
        do_create_from_upload(account_id, file_bytes, attrs)
    end
  end

  defp do_create_from_upload(account_id, file_bytes, attrs) do
    filename = Map.get(attrs, "filename") || Map.get(attrs, :filename) || "upload.bin"

    content_type =
      Map.get(attrs, "content_type") || Map.get(attrs, :content_type) ||
        "application/octet-stream"

    description = Map.get(attrs, "description") || Map.get(attrs, :description)

    type = type_for(content_type)
    # Drop Exif/metadata (GPS, capture time, device) from images before
    # anything touches storage — privacy shouldn't depend on the uploader
    # remembering to strip it. Non-images pass through untouched.
    file_bytes = maybe_scrub(type, file_bytes)
    ext = Path.extname(filename)
    key = "#{account_id}/#{:crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)}#{ext}"

    {width, height} =
      case SukhiFedi.Addons.Media.Dimensions.measure(file_bytes) do
        {w, h} -> {w, h}
        nil -> {nil, nil}
      end

    case persist_bytes(key, file_bytes) do
      {:ok, url} ->
        %Media{}
        |> Media.changeset(%{
          url: url,
          kind: type,
          description: description,
          filename: filename,
          size: byte_size(file_bytes),
          width: width,
          height: height,
          account_id: account_id
        })
        |> Repo.insert()
        |> case do
          {:ok, media} ->
            {:ok, media}

          {:error, %Ecto.Changeset{} = cs} ->
            {:error, {:validation, SukhiFedi.Changeset.errors(cs)}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # S3 PutObject. Object lives in the rustfs accessory in prod; URL
  # returned still points at `/uploads/<key>` on our domain because
  # router.ex serve_upload/2 proxies GetObject. That keeps existing
  # DB rows valid if we ever swap the backend again.
  defp persist_bytes(key, bytes) do
    if s3_enabled?() do
      bucket = s3_bucket()

      case ExAws.S3.put_object(bucket, key, bytes) |> ExAws.request() do
        {:ok, _resp} ->
          {:ok, public_local_url(key)}

        {:error, reason} ->
          Logger.warning("media: s3 put_object failed key=#{key} reason=#{inspect(reason)}")
          {:error, :write_failed}
      end
    else
      {:error, :s3_not_configured}
    end
  end

  defp s3_enabled? do
    Application.get_env(:sukhi_fedi, :s3, [])[:enabled] == true
  end

  defp s3_bucket do
    Application.get_env(:sukhi_fedi, :s3, [])[:bucket] || "media"
  end

  defp public_local_url(key) do
    domain = SukhiFedi.Config.domain!()
    scheme = if String.starts_with?(domain, "localhost"), do: "http", else: "https"
    "#{scheme}://#{domain}/uploads/#{key}"
  end

  defp type_for("image/" <> _), do: "image"
  defp type_for("video/" <> _), do: "video"
  defp type_for("audio/" <> _), do: "audio"
  defp type_for(_), do: "unknown"

  defp maybe_scrub("image", bytes), do: SukhiFedi.Addons.Media.Scrub.scrub(bytes)
  defp maybe_scrub(_type, bytes), do: bytes

  @doc """
  Take the files at these URLs out of the object store: our own uploads
  (`https://<domain>/uploads/<key>`); a file elsewhere is not ours to delete.
  A key that is gone already is no error.
  """
  @spec delete_files([String.t()]) :: :ok | {:error, term()}
  def delete_files(urls) do
    ours = public_local_url("")

    urls
    |> Enum.filter(&String.starts_with?(&1, ours))
    |> Enum.map(&String.replace_prefix(&1, ours, ""))
    |> Enum.reduce_while(:ok, fn key, :ok ->
      case delete_bytes(key) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp delete_bytes(key) do
    if s3_enabled?() do
      case ExAws.S3.delete_object(s3_bucket(), key) |> ExAws.request() do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :s3_not_configured}
    end
  end

  # ── reads ────────────────────────────────────────────────────────────────

  @doc "Owner-scoped read. `:not_found` if the media doesn't exist OR isn't owned by the caller."
  @spec get_media(String.t(), String.t()) ::
          {:ok, Media.t()} | {:error, :not_found | :forbidden}
  def get_media(account_id, media_id) when is_uuid(account_id) do
    case SukhiFedi.Coercion.parse_uuid(media_id) do
      nil ->
        {:error, :not_found}

      id ->
        case Repo.get(Media, id) do
          nil -> {:error, :not_found}
          %Media{account_id: ^account_id} = m -> {:ok, m}
          %Media{} -> {:error, :forbidden}
        end
    end
  end

  # ── update ──────────────────────────────────────────────────────────────

  @doc """
  Update description / tags. Only allowed while the Media row is
  unattached (i.e. `attached_at IS NULL`). Returns
  `{:error, :already_attached}` once a Note has incorporated it.
  """
  @spec update_media(String.t(), String.t(), map()) ::
          {:ok, Media.t()}
          | {:error, :not_found | :forbidden | :already_attached | {:validation, map()}}
  def update_media(account_id, media_id, attrs) when is_uuid(account_id) do
    case get_media(account_id, media_id) do
      {:error, e} ->
        {:error, e}

      {:ok, %Media{attached_at: %DateTime{}}} ->
        {:error, :already_attached}

      {:ok, %Media{} = m} ->
        m
        |> Media.changeset_update(attrs)
        |> Repo.update()
        |> case do
          {:ok, updated} ->
            {:ok, updated}

          {:error, %Ecto.Changeset{} = cs} ->
            {:error, {:validation, SukhiFedi.Changeset.errors(cs)}}
        end
    end
  end

  # ── existing presigned-URL surface ───────────────────────────────────────

  def generate_upload_url(account_id, filename, _content_type) do
    key =
      "#{account_id}/#{:crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)}/#{filename}"

    url = presigned_put_url(key)

    {:ok, %{upload_url: url, key: key, public_url: public_url(key)}}
  end

  def create_media(attrs) do
    %Media{}
    |> Media.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Attach media to a note that has none yet: the note names them (`media_ids`), and each is
  stamped `attached_at` so later `update_media/3` calls are refused (Mastodon's contract).
  A note written with its media already named needs only `mark_attached/1`.
  """
  def attach_to_note(note_id, media_ids) do
    case Repo.get(Note, note_id) do
      %Note{media_ids: []} = note ->
        {:ok, _} = note |> Ecto.Changeset.change(media_ids: media_ids) |> Repo.update()
        mark_attached(media_ids)

      _ ->
        :ok
    end
  end

  @doc "Stamp `attached_at` on media a note now names."
  def mark_attached(media_ids) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Repo.update_all(
      from(m in Media, where: m.id in ^media_ids and is_nil(m.attached_at)),
      set: [attached_at: now]
    )
  end

  def list_by_account(account_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 20)

    Media
    |> where([m], m.account_id == ^account_id)
    |> order_by([m], desc: m.id)
    |> limit(^limit)
    |> Repo.all()
  end

  # Read at runtime, from the same config runtime.exs builds out of the
  # S3_* env (credentials: S3_ACCESS_KEY_ID / S3_SECRET_ACCESS_KEY) — one
  # place names them, so this path cannot drift from the upload path.
  # Not module attributes: those would freeze a compile-time nil into the
  # release.
  defp s3_endpoint, do: System.get_env("S3_ENDPOINT")
  defp s3_access_key, do: Application.get_env(:ex_aws, :access_key_id)
  defp s3_secret_key, do: Application.get_env(:ex_aws, :secret_access_key)
  defp s3_region, do: :ex_aws |> Application.get_env(:s3, []) |> Keyword.get(:region, "us-east-1")

  defp s3_bucket_name,
    do: :sukhi_fedi |> Application.get_env(:s3, []) |> Keyword.get(:bucket, "media")

  defp s3_public_url, do: System.get_env("S3_PUBLIC_URL")

  defp presigned_put_url(key) do
    endpoint = s3_endpoint()
    access_key = s3_access_key()
    secret_key = s3_secret_key()

    if endpoint && access_key && secret_key do
      timestamp = DateTime.utc_now() |> DateTime.to_iso8601(:basic)
      date = String.slice(timestamp, 0, 8)

      url = "#{endpoint}/#{s3_bucket_name()}/#{key}"

      query =
        "X-Amz-Algorithm=AWS4-HMAC-SHA256" <>
          "&X-Amz-Credential=#{access_key}%2F#{date}%2F#{s3_region()}%2Fs3%2Faws4_request" <>
          "&X-Amz-Date=#{timestamp}" <>
          "&X-Amz-Expires=900" <>
          "&X-Amz-SignedHeaders=host"

      signature = sign_request("PUT", key, query, timestamp, date, endpoint, secret_key)
      "#{url}?#{query}&X-Amz-Signature=#{signature}"
    else
      "/uploads/#{key}"
    end
  end

  defp sign_request(method, key, query, timestamp, date, endpoint, secret_key) do
    host = URI.parse(endpoint).host

    canonical_request =
      "#{method}\n/#{s3_bucket_name()}/#{key}\n#{query}\nhost:#{host}\n\nhost\nUNSIGNED-PAYLOAD"

    string_to_sign =
      "AWS4-HMAC-SHA256\n#{timestamp}\n#{date}/#{s3_region()}/s3/aws4_request\n" <>
        (:crypto.hash(:sha256, canonical_request) |> Base.encode16(case: :lower))

    signing_key =
      hmac("AWS4#{secret_key}", date)
      |> hmac(s3_region())
      |> hmac("s3")
      |> hmac("aws4_request")

    hmac(signing_key, string_to_sign) |> Base.encode16(case: :lower)
  end

  defp hmac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)

  defp public_url(key) do
    case s3_public_url() do
      nil -> "#{s3_endpoint()}/#{s3_bucket_name()}/#{key}"
      base -> "#{base}/#{key}"
    end
  end
end
