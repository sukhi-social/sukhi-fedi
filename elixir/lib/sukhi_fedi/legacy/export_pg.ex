# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Legacy.ExportPg do
  @moduledoc """
  Writes the rows of a 0.4 server's PostgreSQL store (sukhi-fedi a6253f7, v0.4.14, where
  `SUKHI_STORE` was unset or `postgres`) as `rows.edn`, the file `SukhiFedi.Legacy.Import` reads.
  So a 0.4 server comes over by the same import as the old Datalevin store, and the file between
  the two can be read, kept and set beside the import's report.

  It only reads the old database: one `REPEATABLE READ READ ONLY` transaction, so the file is one
  moment of it. Before it reads, it refuses

    * a database whose newest migration is not a6253f7's (`allow_version: true` goes on), since
      the import knows the columns by a6253f7's names and leaves out any other without a word;
    * one with work the old server has not finished (`allow_pending: true` goes on): activities in
      `outbox` not yet handed to delivery, and Oban jobs due now. The import moves neither.

  Jobs booked for later (a scheduled post, a closing after its grace day: `scheduled`, and not yet
  due) are not refused but counted in the manifest by worker: the runbook says what to do with each.

  Next to `rows.edn` it writes `rows.manifest.json`: rows per table, what was left out and why,
  the newest migration, the file's sha256.

  rows.edn, as `SukhiFedi.Legacy.Rows` reads it: one row a line; a NULL column is left out;
  integers (ids; times in microseconds since 1970; dates as Gregorian days), `true`/`false`, and
  strings (text; json, jsonb and arrays as JSON text; bytea as Base64; anything else as its text).
  """

  # The newest migration of a6253f7 (core and addons).
  @version 20_261_029_000_001

  # Not business data; the new version keeps its own.
  @never ~w(schema_migrations)

  # Left out unless `all: true`: logs and archives the import does not move (its `@left`), which
  # can be large. The manifest still counts them.
  @logs %{
    "inbound_events" => "the old database stays as the archive",
    "outbound_events" => "delivery log",
    "delivery_receipts" => "delivery log",
    "metric_samples" => "counters",
    "nodeinfo_snapshots" => "history, polled again",
    "pull_log" => "log",
    "note_cleanup_ledger" => "log",
    "maintenance_runs" => "log"
  }

  # Elixir's Gregorian day of 1970-01-01.
  @epoch_day 719_528

  @ints ~w(int2 int4 int8 oid bool)
  @texts ~w(text varchar bpchar citext name)

  @doc "a6253f7's newest migration."
  def version, do: @version

  @doc """
  Export the database at `conn` (a URL, or Postgrex options) to `out`. Options: `dry_run: true`
  only counts; `all: true` also writes the log tables; `allow_version: true`,
  `allow_pending: true` as above. Returns the manifest.
  """
  @spec run(String.t() | keyword(), Path.t(), keyword()) :: map()
  def run(conn, out, opts \\ []) do
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, pid} = Postgrex.start_link(conn_opts(conn))

    try do
      export(pid, out, opts)
    after
      GenServer.stop(pid)
    end
  end

  defp conn_opts(url) when is_binary(url),
    do: Ecto.Repo.Supervisor.parse_url(url) ++ [pool_size: 1, timeout: :infinity]

  defp conn_opts(opts) when is_list(opts), do: opts ++ [pool_size: 1, timeout: :infinity]

  defp export(pid, out, opts) do
    {:ok, manifest} =
      Postgrex.transaction(
        pid,
        fn c ->
          Postgrex.query!(c, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY", [])
          check_version!(c, opts)
          columns = columns(c)

          unless Map.has_key?(columns, "accounts") and Map.has_key?(columns, "notes"),
            do: raise("no accounts or notes table: is this a sukhi-fedi 0.4 PostgreSQL store?")

          pending = pending(c, columns)
          check_pending!(pending, opts)

          counts = Map.new(columns, fn {t, _} -> {t, count(c, t)} end)
          {write, skipped} = choose(columns, opts)

          manifest = %{
            "format" => 1,
            "source" => "sukhi-fedi 0.4 PostgreSQL store",
            "newest_migration" => newest(c),
            "exported_at" => DateTime.utc_now() |> DateTime.truncate(:second),
            "rows" => counts,
            "skipped" => skipped,
            "pending" => pending
          }

          if opts[:dry_run], do: manifest, else: write!(c, columns, write, counts, out, manifest)
        end,
        timeout: :infinity
      )

    manifest
  end

  ## Checks

  defp newest(c) do
    if exists?(c, "schema_migrations"),
      do: one(c, "SELECT max(version) FROM schema_migrations")
  end

  defp check_version!(c, opts) do
    case newest(c) do
      @version ->
        :ok

      other ->
        unless opts[:allow_version] do
          raise "this database's newest migration is #{inspect(other)}, not #{@version} " <>
                  "(a6253f7, v0.4.14). Bring the old server to a6253f7 first (its boot migrates), " <>
                  "or pass allow_version: true once the columns the import reads are named the same."
        end
    end
  end

  # Work not finished: `due` is what would run now (a `scheduled` job whose time has passed counts:
  # Oban promotes it on a staging tick, which a stopped server never runs); `due_by` says which
  # workers and states it is; `booked` is for later, by worker.
  defp pending(c, columns) do
    outbox =
      if Map.has_key?(columns, "outbox"),
        do: one(c, "SELECT count(*) FROM outbox WHERE status = 'pending'"),
        else: 0

    {due, due_by, booked} =
      if Map.has_key?(columns, "oban_jobs") do
        due_by =
          Postgrex.query!(
            c,
            """
            SELECT worker || ' (' || state || ')', count(*) FROM oban_jobs
            WHERE state IN ('available', 'executing', 'retryable')
               OR (state = 'scheduled' AND scheduled_at <= transaction_timestamp())
            GROUP BY 1
            """,
            []
          ).rows
          |> Map.new(fn [k, n] -> {k, n} end)

        booked =
          Postgrex.query!(
            c,
            """
            SELECT worker, count(*) FROM oban_jobs
            WHERE state = 'scheduled' AND scheduled_at > transaction_timestamp()
            GROUP BY worker
            """,
            []
          ).rows
          |> Map.new(fn [w, n] -> {w, n} end)

        {due_by |> Map.values() |> Enum.sum(), due_by, booked}
      else
        {0, %{}, %{}}
      end

    %{"outbox" => outbox, "jobs_due" => due, "jobs_due_by" => due_by, "jobs_booked" => booked}
  end

  defp check_pending!(%{"outbox" => outbox, "jobs_due" => due} = pending, opts) do
    if (outbox > 0 or due > 0) and !opts[:allow_pending] do
      raise "the old server still has unfinished work (#{outbox} activities in outbox, " <>
              "#{due} jobs due: #{by(pending["jobs_due_by"])}). The import moves neither: let the " <>
              "old server deliver it, with its inbox closed, and export again. " <>
              "allow_pending: true drops it knowingly."
    end
  end

  defp by(map) when map_size(map) == 0, do: "none"

  defp by(map),
    do: map |> Enum.sort_by(&{-elem(&1, 1), elem(&1, 0)}) |> Enum.map_join(", ", fn {k, n} -> "#{k} #{n}" end)

  defp choose(columns, opts) do
    columns
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce({[], %{}}, fn table, {write, skipped} ->
      cond do
        table in @never or String.starts_with?(table, "oban_") ->
          {write, Map.put(skipped, table, "not business data")}

        Map.has_key?(@logs, table) and !opts[:all] ->
          {write, Map.put(skipped, table, @logs[table])}

        true ->
          {[table | write], skipped}
      end
    end)
    |> then(fn {write, skipped} -> {Enum.reverse(write), skipped} end)
  end

  ## Reading

  defp columns(c) do
    Postgrex.query!(
      c,
      """
      SELECT c.table_name, c.column_name, c.udt_name
      FROM information_schema.columns c
      JOIN information_schema.tables t
        ON t.table_schema = c.table_schema AND t.table_name = c.table_name
      WHERE c.table_schema = 'public' AND t.table_type = 'BASE TABLE'
      ORDER BY c.table_name, c.ordinal_position
      """,
      []
    ).rows
    |> Enum.group_by(fn [t, _, _] -> t end, fn [_, col, udt] -> {col, udt} end)
  end

  defp exists?(c, table),
    do: one(c, "SELECT to_regclass($1) IS NOT NULL", ["public." <> table])

  defp count(c, table), do: one(c, "SELECT count(*) FROM #{ident(table)}")

  defp one(c, sql, params \\ []) do
    [[v]] = Postgrex.query!(c, sql, params).rows
    v
  end

  defp ident(name), do: ~s(") <> String.replace(name, ~s("), ~s("")) <> ~s(")

  # The column as the value rows.edn wants, in JSON.
  @doc false
  def column_sql(name, udt) do
    c = ident(name)

    cond do
      udt in @ints or udt in @texts -> c
      udt in ~w(timestamp timestamptz) -> "(extract(epoch from #{c}) * 1000000)::bigint"
      udt == "date" -> "((#{c} - date '1970-01-01') + #{@epoch_day})"
      udt == "bytea" -> "translate(encode(#{c}, 'base64'), E'\\n', '')"
      udt in ~w(json jsonb) -> "#{c}::text"
      String.starts_with?(udt, "_") -> "to_json(#{c})::text"
      true -> "#{c}::text"
    end
  end

  defp select(table, cols) do
    exprs = Enum.map_join(cols, ", ", fn {c, u} -> "#{column_sql(c, u)} AS #{ident(c)}" end)
    order = if Enum.any?(cols, &(elem(&1, 0) == "id")), do: " ORDER BY id", else: ""
    "SELECT row_to_json(r)::text FROM (SELECT #{exprs} FROM #{ident(table)}#{order}) r"
  end

  ## Writing

  defp write!(c, columns, write, counts, out, manifest) do
    File.mkdir_p!(Path.dirname(out))
    tmp = Path.join(Path.dirname(out), ".#{Path.basename(out)}.#{System.unique_integer([:positive])}")

    try do
      {written, sha} =
        File.open!(tmp, [:write, :binary, :raw, {:delayed_write, 1_048_576, 1000}], fn file ->
          Enum.reduce(write, {%{}, :crypto.hash_init(:sha256)}, fn table, {written, sha} ->
            names = Enum.map(columns[table], &elem(&1, 0))

            {n, sha} =
              c
              |> Postgrex.stream(select(table, columns[table]), [], max_rows: 2000)
              |> Stream.flat_map(& &1.rows)
              |> Enum.reduce({0, sha}, fn [json], {n, sha} ->
                line = [edn_line(table, names, Jason.decode!(json)), ?\n]
                :ok = :file.write(file, line)
                {n + 1, :crypto.hash_update(sha, line)}
              end)

            if n != counts[table],
              do: raise("#{table}: counted #{counts[table]} rows but wrote #{n}")

            {Map.put(written, table, n), sha}
          end)
        end)

      File.rename!(tmp, out)

      manifest =
        Map.merge(manifest, %{
          "written" => written,
          "rows_edn" => Path.basename(out),
          "sha256" => sha |> :crypto.hash_final() |> Base.encode16(case: :lower)
        })

      File.write!(manifest_path(out), Jason.encode_to_iodata!(manifest, pretty: true))
      manifest
    after
      File.rm(tmp)
    end
  end

  @doc "Where the manifest of `out` goes: `rows.edn` → `rows.manifest.json`."
  def manifest_path(out), do: Path.rootname(out, ".edn") <> ".manifest.json"

  @doc false
  def edn_line(table, names, row) do
    pairs =
      for name <- names, (v = row[name]) != nil do
        [?:, table, ?/, name, ?\s, edn_value(table, name, v)]
      end

    if pairs == [], do: raise("#{table}: a row with every column NULL")
    [?{, Enum.intersperse(pairs, ?\s), ?}]
  end

  defp edn_value(_, _, true), do: "true"
  defp edn_value(_, _, false), do: "false"
  defp edn_value(_, _, v) when is_integer(v), do: Integer.to_string(v)
  defp edn_value(_, _, v) when is_binary(v), do: edn_string(v)

  defp edn_value(table, name, v),
    do: raise("#{table}.#{name}: not an integer, a boolean or a string: #{inspect(v)}")

  @doc false
  # Clojure's printed string, which `SukhiFedi.Legacy.Rows` reads: \" \\ \n \t \r \b \f, and
  # \uXXXX for any other control character.
  def edn_string(s) do
    body =
      s
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("\n", "\\n")
      |> String.replace("\t", "\\t")
      |> String.replace("\r", "\\r")
      |> String.replace("\b", "\\b")
      |> String.replace("\f", "\\f")

    body =
      Regex.replace(~r/[\x00-\x1f\x7f]/, body, fn <<ch>> ->
        "\\u" <> String.pad_leading(Integer.to_string(ch, 16), 4, "0")
      end)

    [?", body, ?"]
  end
end
