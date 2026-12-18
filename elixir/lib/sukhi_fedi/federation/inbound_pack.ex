# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Federation.InboundPack do
  @moduledoc """
  The pack format of the inbound archive, and the staging table in front of it.

  One object per activity cost a file system block each (a 1.7 KB original took
  4 KB on disk; 4.7 million of them took 19 GB for 8.3 GB). So the originals are
  gathered into packs: the zstd frames of many activities, one after another,
  are a single object

      inbound/<yyyy>/<mm>/<dd>/pack-<id>.zst

  (a valid zstd stream: `zstd -dc` reads it whole). Next to it, the index

      inbound/<yyyy>/<mm>/<dd>/pack-<id>.idx.jsonl.zst

  holds one JSON array per record:
  `[sha256, offset, length, received_at, actor, type, activity_id, http_date, digest]`,
  so the pack can be read without the database.

  `inbound_events.object_key` of a packed record is the pack key and the byte
  range of its frame: `inbound/2026/12/19/pack-0123abcd.zst#4096+812`. A key
  without `#` is a loose object of the old layout and is read as before.

  Activities wait in `inbound_staging` (the queue database) until
  `SukhiFedi.Federation.InboundPacker` packs them.
  """

  alias SukhiFedi.QueueRepo

  @doc "Create the staging table; idempotent, called at boot by `SukhiFedi.Queue.Migrate`."
  @spec ensure_table(module()) :: :ok
  def ensure_table(repo \\ QueueRepo) do
    repo.query!("""
    CREATE TABLE IF NOT EXISTS inbound_staging (
      sha text PRIMARY KEY,
      received_at timestamptz NOT NULL,
      body bytea NOT NULL,
      actor text,
      activity_type text,
      activity_id text,
      inbox text,
      http_date text,
      digest text,
      staged_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    :ok
  end

  @doc "Build the pack of `records` (maps with `:sha`, `:body` (a zstd frame) and the provenance)."
  @spec build([map()]) :: %{
          id: String.t(),
          pack: binary(),
          idx: binary(),
          ranges: %{String.t() => {non_neg_integer(), non_neg_integer()}}
        }
  def build([_ | _] = records) do
    {iodata, ranges, _} =
      Enum.reduce(records, {[], %{}, 0}, fn r, {acc, ranges, off} ->
        len = byte_size(r.body)
        {[acc, r.body], Map.put(ranges, r.sha, {off, len}), off + len}
      end)

    id =
      records
      |> Enum.map(& &1.sha)
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    idx =
      records
      |> Enum.map(fn r ->
        {off, len} = Map.fetch!(ranges, r.sha)

        [
          JSON.encode!([
            r.sha,
            off,
            len,
            DateTime.to_iso8601(r.received_at),
            r.actor,
            r.activity_type,
            r.activity_id,
            r.http_date,
            r.digest
          ]),
          ?\n
        ]
      end)
      |> IO.iodata_to_binary()
      |> :zstd.compress(%{compressionLevel: 19})
      |> IO.iodata_to_binary()

    %{id: id, pack: IO.iodata_to_binary(iodata), idx: idx, ranges: ranges}
  end

  @doc "`inbound/yyyy/mm/dd/pack-<id>.zst` for a pack of the day of `dt`."
  @spec pack_key(DateTime.t(), String.t()) :: String.t()
  def pack_key(%DateTime{} = dt, id), do: day_prefix(dt) <> "pack-#{id}.zst"

  @spec idx_key(DateTime.t(), String.t()) :: String.t()
  def idx_key(%DateTime{} = dt, id), do: day_prefix(dt) <> "pack-#{id}.idx.jsonl.zst"

  @doc "The `object_key` of a record inside a pack."
  @spec ref(String.t(), non_neg_integer(), non_neg_integer()) :: String.t()
  def ref(pack_key, offset, length), do: "#{pack_key}##{offset}+#{length}"

  @doc """
  Split an `object_key` into the object and the byte range of the frame in it:
  `{"inbound/…/pack-x.zst", {offset, length}}`, or `{key, :whole}` for a loose object.
  """
  @spec parse_key(String.t()) :: {String.t(), :whole | {non_neg_integer(), pos_integer()}}
  def parse_key(key) do
    with [path, range] <- String.split(key, "#", parts: 2),
         [off, len] <- String.split(range, "+", parts: 2),
         {off, ""} <- Integer.parse(off),
         {len, ""} when len > 0 <- Integer.parse(len) do
      {path, {off, len}}
    else
      _ -> {key, :whole}
    end
  end

  @doc "Object path of `key`, without the range: what exists in the bucket."
  @spec object_path(String.t()) :: String.t()
  def object_path(key), do: key |> parse_key() |> elem(0)

  @doc "The zstd frame of the record at `key` (a Range GET for a packed one)."
  @spec fetch_frame(String.t(), String.t()) :: {:ok, binary()} | {:error, term()}
  def fetch_frame(bucket, key) do
    {path, range} = parse_key(key)

    opts =
      case range do
        :whole -> []
        {off, len} -> [range: "bytes=#{off}-#{off + len - 1}"]
      end

    case bucket |> ExAws.S3.get_object(path, opts) |> ExAws.request() do
      {:ok, %{body: body}} -> {:ok, body}
      {:error, _} = err -> err
    end
  end

  defp day_prefix(%DateTime{} = dt) do
    pad = fn n, w -> n |> Integer.to_string() |> String.pad_leading(w, "0") end
    "inbound/#{pad.(dt.year, 4)}/#{pad.(dt.month, 2)}/#{pad.(dt.day, 2)}/"
  end
end
