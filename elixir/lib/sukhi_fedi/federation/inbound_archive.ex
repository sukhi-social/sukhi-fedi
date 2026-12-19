# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Federation.InboundArchive do
  @moduledoc """
  Archive verified inbound ActivityPub originals to the `inbound`
  object-storage bucket, and index them in `inbound_events` (Q10).

  The bytes the remote signed (`raw_body`) are the system of record:
  stored verbatim, zstd-compressed, content-addressed. The DB row is a
  thin time-ordered index that drives replay/rebuild.

  This runs off the inbox hot path — the controller enqueues an Oban
  job (`enqueue/4`) and returns 202 immediately; the staging insert
  happens here. The job is durable (survives a crash) and retried, which
  is what makes the archive trustworthy as a record; if S3 is unconfigured
  we no-op.

  The job stages the compressed original in `inbound_staging`;
  `SukhiFedi.Federation.InboundPacker` gathers the staged ones into packs
  (`SukhiFedi.Federation.InboundPack`: many frames to an object, key
  `inbound/<yyyy>/<mm>/<dd>/pack-<id>.zst`) and indexes them. Idempotent:
  the staging row is keyed on the sha256 of the body, and
  `inbound_events.body_sha256` is unique.
  """

  use Oban.Worker, queue: :inbound_archive, max_attempts: 5

  require Logger

  # Archive density over speed — this is async and write-once.
  @zstd_level 19

  @doc """
  Enqueue an archive job for a verified inbound activity.

  `raw_body` is the exact signed bytes; `raw_json` the parsed map (for
  cheap actor/type/id extraction); `headers` the request headers (a
  small provenance subset is mirrored into S3 object metadata);
  `inbox_kind` is `"shared"` or `"user"`.
  """
  @spec enqueue(binary(), map(), map(), String.t()) ::
          {:ok, Oban.Job.t() | :archive_disabled} | {:error, term()}
  def enqueue(raw_body, raw_json, headers, inbox_kind)
      when is_binary(raw_body) and is_map(raw_json) do
    if s3_enabled?() do
      %{
        "raw_body" => raw_body,
        "actor_uri" => extract_actor(raw_json),
        "activity_type" => string_or_nil(raw_json["type"]),
        "activity_id" => string_or_nil(raw_json["id"]),
        "inbox" => inbox_kind,
        "received_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "http_date" => headers["date"],
        "digest" => headers["digest"]
      }
      |> __MODULE__.new()
      |> then(&Oban.insert(SukhiFedi.Oban, &1))
    else
      # No object store configured → archiving is a deliberate no-op. Don't
      # enqueue a job that would only no-op; tell the caller it was skipped (an
      # expected outcome, not a failure to warn about).
      {:ok, :archive_disabled}
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"raw_body" => raw_body} = args}) do
    cond do
      not s3_enabled?() ->
        Logger.debug("inbound_archive: S3 not configured, skipping archive")
        :ok

      true ->
        sha = :crypto.hash(:sha256, raw_body) |> Base.encode16(case: :lower)
        archive(args, raw_body, sha)
    end
  end

  # The compressed original waits in the staging table of the queue database;
  # `SukhiFedi.Federation.InboundPacker` packs it into the bucket and indexes
  # it. The row is the durable copy until then, so an object store that is down
  # no longer fails the job.
  defp archive(args, raw_body, sha) do
    {:ok, received_at, _} = DateTime.from_iso8601(args["received_at"])

    compressed =
      raw_body
      |> :zstd.compress(%{compressionLevel: @zstd_level})
      |> IO.iodata_to_binary()

    SukhiFedi.QueueRepo.query!(
      """
      INSERT INTO inbound_staging
        (sha, received_at, body, actor, activity_type, activity_id, inbox, http_date, digest)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
      ON CONFLICT (sha) DO NOTHING
      """,
      [
        sha,
        received_at,
        compressed,
        args["actor_uri"],
        args["activity_type"],
        args["activity_id"],
        args["inbox"],
        args["http_date"],
        args["digest"]
      ]
    )

    :ok
  end

  # fedify inlines the resolved actor object into `actor` instead of a
  # bare id string for some activities — accept both shapes.
  defp extract_actor(%{"actor" => actor}), do: extract_uri(actor)
  defp extract_actor(_), do: nil

  defp extract_uri(uri) when is_binary(uri), do: uri
  defp extract_uri(%{"id" => id}) when is_binary(id), do: id
  defp extract_uri(_), do: nil

  defp string_or_nil(v) when is_binary(v), do: v
  defp string_or_nil(_), do: nil

  defp s3_enabled?, do: Application.get_env(:sukhi_fedi, :s3, [])[:enabled] == true

end
