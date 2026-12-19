# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Federation.InboundPacker do
  @moduledoc """
  Gathers the activities waiting in `inbound_staging` into packs
  (`SukhiFedi.Federation.InboundPack`), puts them in the `inbound` bucket,
  indexes them in `inbound_events` and drops them from the staging table.

  Cron runs it every five minutes. It takes what has waited a minute (`min_age`
  seconds in the args, for tests), a day at a time, at most 16 MiB to a pack.

  The order is the safe one: the pack and its index are put first, the rows are
  indexed second, the staging rows are deleted last. A crash or a failed put
  leaves the rows staged; the next run packs them again to the same key (the id
  is the hash of the contents), and a row already indexed is not indexed twice.
  The only cost of a crash between the last two steps is a second copy of the
  frames in another pack.
  """

  use Oban.Worker, queue: :inbound_archive, max_attempts: 5

  require Logger

  alias SukhiFedi.Federation.InboundPack
  alias SukhiFedi.{QueueRepo, Repo}
  alias SukhiFedi.Views.InboundEvent

  @pack_bytes 16 * 1024 * 1024
  @batch 5_000
  # A run reads at most this many bytes of staged bodies at a time (the first
  # row always comes, whatever its size), so the memory it holds is bounded.
  @batch_bytes 32 * 1024 * 1024
  @default_min_age 60

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    if s3_enabled?() do
      run(Map.get(args, "min_age", @default_min_age))
    else
      :ok
    end
  end

  defp run(min_age) do
    case staged(min_age) do
      [] ->
        :ok

      rows ->
        # Packed rows leave staging, so the next read is the next batch.
        case rows |> chunks() |> Enum.reduce_while(:ok, &pack_one/2) do
          :ok -> run(min_age)
          result -> result
        end
    end
  end

  defp pack_one(records, :ok) do
    [first | _] = records
    pack = InboundPack.build(records)
    pack_key = InboundPack.pack_key(first.received_at, pack.id)
    idx_key = InboundPack.idx_key(first.received_at, pack.id)

    with {:ok, _} <- put(pack_key, pack.pack),
         {:ok, _} <- put(idx_key, pack.idx) do
      Enum.each(records, fn r ->
        {off, len} = Map.fetch!(pack.ranges, r.sha)
        index(InboundPack.ref(pack_key, off, len), r)
      end)

      unstage(Enum.map(records, & &1.sha))
      {:cont, :ok}
    else
      {:error, reason} = err ->
        Logger.warning("inbound_packer: put failed key=#{pack_key} reason=#{inspect(reason)}")
        {:halt, err}
    end
  end

  defp put(key, body) do
    inbound_bucket()
    |> ExAws.S3.put_object(key, body, content_type: "application/zstd")
    |> ExAws.request()
  end

  # The index names the sender's record. The inbox fetched the actor to check
  # the signature, so it is here; a body whose sender is not (or that is
  # already indexed) is kept in the pack and not indexed again.
  defp index(key, r) do
    with actor_uri when is_binary(actor_uri) <- r.actor,
         %{id: actor_id} <- SukhiFedi.Accounts.by_actor_uri(actor_uri) do
      %InboundEvent{}
      |> InboundEvent.changeset(%{
        actor_id: actor_id,
        received_at: r.received_at,
        activity_type: r.activity_type,
        activity_id: r.activity_id,
        object_key: key,
        body_sha256: r.sha,
        inbox: r.inbox
      })
      |> Repo.insert()
    end

    :ok
  end

  defp staged(min_age) do
    %{rows: rows} =
      QueueRepo.query!(
        """
        SELECT sha, received_at, body, actor, activity_type, activity_id, inbox, http_date, digest
        FROM (
          SELECT *, sum(octet_length(body)) OVER (ORDER BY received_at, sha) AS running
          FROM inbound_staging
          WHERE staged_at <= now() - make_interval(secs => $1)
        ) s
        WHERE running - octet_length(body) < $3
        ORDER BY received_at, sha
        LIMIT $2
        """,
        [min_age * 1.0, @batch, @batch_bytes]
      )

    Enum.map(rows, fn [sha, at, body, actor, type, id, inbox, date, digest] ->
      %{
        sha: sha,
        received_at: at,
        body: body,
        actor: actor,
        activity_type: type,
        activity_id: id,
        inbox: inbox,
        http_date: date,
        digest: digest
      }
    end)
  end

  defp unstage(shas), do: QueueRepo.query!("DELETE FROM inbound_staging WHERE sha = ANY($1)", [shas])

  # A pack is one day (UTC) and at most @pack_bytes.
  defp chunks(rows) do
    rows
    |> Enum.chunk_by(&DateTime.to_date(&1.received_at))
    |> Enum.flat_map(fn day ->
      day
      |> Enum.chunk_while(
        {[], 0},
        fn r, {acc, size} ->
          n = byte_size(r.body)

          if acc != [] and size + n > @pack_bytes,
            do: {:cont, Enum.reverse(acc), {[r], n}},
            else: {:cont, {[r | acc], size + n}}
        end,
        fn
          {[], _} -> {:cont, {[], 0}}
          {acc, _} -> {:cont, Enum.reverse(acc), {[], 0}}
        end
      )
    end)
  end

  defp s3_enabled?, do: Application.get_env(:sukhi_fedi, :s3, [])[:enabled] == true

  defp inbound_bucket,
    do: Application.get_env(:sukhi_fedi, :s3, [])[:inbound_bucket] || "inbound"
end
