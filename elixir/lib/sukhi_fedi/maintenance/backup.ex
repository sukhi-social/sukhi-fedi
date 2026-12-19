# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Maintenance.Backup do
  @moduledoc """
  A copy of everything the store needs to come back
  (docs/OPS_DRAIN_BACKUP.ja.md), into one directory:

      <root>/<UTC stamp>/
        datalevin/ecto_hosi/events/   the store (restore: `datalevin/` is DATALEVIN_DIR)
        datalevin/.sukhi-store.json   when there is one
        backup-manifest.json  the restore inventory `Release.check_backup_manifest!/1` reads
        backup-info.json      what this run copied: size, the last write in it, the door's state

  The store makes the copy itself (`Hosi.backup/3`), so `run/1` works on a
  live server and only on a running one: reads and writes go on, writes wait
  for the last step, and the copy is the store as it was at one moment. Only
  the event log is copied; the current-state database is made again from it
  when the restored store first opens. Every chunk is checked against the
  store's own hashes while it is copied. The drain
  (`SukhiFedi.Maintenance.Drain.backup/1`) is what makes the moment quiet for
  PostgreSQL too. A plain `cp` of a running store is not a backup.

  The directory is built as `<stamp>.partial` and renamed only after every
  piece was copied, so a directory with a bare stamp is a whole copy. A failed
  run removes its partial and leaves nothing that looks like a backup.

  **Not covered**: everything in PostgreSQL — the accounts and how they sign
  in, the audit trail, the outbox, the job queues, and the raw bodies when
  `SUKHI_RAW_BACKEND=postgres`, the default. Take those with the database's own
  backup; a restore needs both. Also not covered: raw bodies in S3 (the bucket's own
  versioning/replication), the mounted `/etc/sukhi/instance.json`, and every
  `podman secret` — a secret copied into a backup directory would be a secret
  copied to every place the backup goes. `backup-info.json` says which raw
  backend applied.

  Only one `run/1` at a time (`:global` lock); a second caller gets
  `{:error, :already_running}` at once.
  """

  alias SukhiFedi.Store.{Config, Manifest}

  @default_root "/var/lib/sukhi/backups"
  @default_keep 3
  @stamp ~r/\A\d{8}T\d{6}Z\z/
  @partial ~r/\A\d{8}T\d{6}Z\.partial\z/
  # Under DATALEVIN_DIR, as `SukhiFedi.Repo.init/2` places it.
  @store "ecto_hosi"

  @type info :: %{dir: String.t(), bytes: non_neg_integer(), items: [map()], pruned: [String.t()]}

  @doc "Where backups go (`SUKHI_BACKUP_DIR`)."
  @spec root() :: String.t()
  def root do
    case Application.get_env(:sukhi_fedi, :backup_dir) || System.get_env("SUKHI_BACKUP_DIR") do
      dir when is_binary(dir) and dir != "" -> dir
      _ -> @default_root
    end
  end

  @doc """
  Take a backup. `{:ok, info}` or `{:error, reason}`.

  Options (all for tests, apart from `:keep`): `:root`, `:keep` (how many
  complete backups to retain, default #{@default_keep}; `nil` keeps all),
  `:config` (a `Store.Config`), `:copy`, `:source`, `:free_bytes`,
  `:now`, `:manifest`.
  """
  @spec run(keyword()) :: {:ok, info()} | {:error, term()}
  def run(opts \\ []) do
    # `{resource, requester}`: the requester must be this caller, or two
    # callers would count as one and both be let in.
    case :global.trans({__MODULE__, self()}, fn -> locked_run(opts) end, [node()], 0) do
      :aborted -> {:error, :already_running}
      result -> result
    end
  end

  defp locked_run(opts) do
    ctx = ctx(opts)

    stamp = Calendar.strftime(ctx.now.(), "%Y%m%dT%H%M%SZ")
    final = Path.join(ctx.root, stamp)
    partial = final <> ".partial"

    result =
      with :ok <- absent(final),
           :ok <- File.mkdir_p(partial),
           :ok <- enough_space(ctx, partial),
           {:ok, report} <- copy_store(ctx, partial),
           items = [%{kind: :datalevin, path: "datalevin", bytes: report.bytes}],
           :ok <- write_manifests(ctx, partial, items, report),
           :ok <- File.rename(partial, final) do
        {:ok, %{dir: final, items: items, bytes: report.bytes}}
      end

    case result do
      {:ok, info} ->
        {:ok, Map.put(info, :pruned, prune(ctx.root, Keyword.get(opts, :keep, @default_keep)))}

      {:error, _} = error ->
        File.rm_rf(partial)
        error
    end
  end

  @doc """
  Remove all but the newest `keep` complete backups under `root`, and any
  leftover `.partial`. Only directories named like a stamp are touched, and a
  complete one must hold our `backup-info.json`: a directory somebody else put
  there is never removed. Returns the names removed.
  """
  @spec prune(String.t(), pos_integer() | nil) :: [String.t()]
  def prune(root, keep) do
    names =
      case File.ls(root) do
        {:ok, names} -> names
        {:error, _} -> []
      end

    leftovers = Enum.filter(names, &Regex.match?(@partial, &1))

    complete =
      names
      |> Enum.filter(&Regex.match?(@stamp, &1))
      |> Enum.filter(&File.regular?(Path.join([root, &1, "backup-info.json"])))
      |> Enum.sort(:desc)

    old = if is_integer(keep) and keep > 0, do: Enum.drop(complete, keep), else: []

    for name <- leftovers ++ old do
      File.rm_rf!(Path.join(root, name))
      name
    end
  end

  # ── The store ─────────────────────────────────────────────────────────────

  defp copy_store(ctx, partial) do
    dest = Path.join(partial, "datalevin")
    legacy = Manifest.path(ctx.config)

    case ctx.copy.(Path.expand(Path.join(dest, @store))) do
      {:ok, report} ->
        with :ok <- carry(legacy, Path.join(dest, Path.basename(legacy))), do: {:ok, report}

      {:error, reason} ->
        {:error, {:store_backup, reason}}
    end
  end

  defp carry(from, to), do: if(File.regular?(from), do: File.cp(from, to), else: :ok)

  # The open store copies its own event log; it is the only one that may.
  defp hosi_backup(dir) do
    %{conn: conn} = Ecto.Adapter.lookup_meta(SukhiFedi.Repo)
    Hosi.backup(conn, dir)
  end

  # ── Manifests ─────────────────────────────────────────────────────────────

  defp write_manifests(ctx, partial, items, report) do
    with :ok <- ctx.manifest.(Path.join(partial, "backup-manifest.json")) do
      info = %{
        format: 2,
        created_at: DateTime.to_iso8601(ctx.now.()),
        app_version: to_string(Application.spec(:sukhi_fedi, :vsn)),
        store: "hosi",
        last_seq: report[:"last-seq"],
        raw_backend: System.get_env("SUKHI_RAW_BACKEND", "postgres"),
        items: items,
        intake: SukhiShared.Intake.marker(SukhiShared.Intake.status())
      }

      File.write(Path.join(partial, "backup-info.json"), JSON.encode!(info) <> "\n")
    end
  end

  # ── Space and sizes ───────────────────────────────────────────────────────

  # A backup that fills the disk takes the server down with it. Compare what
  # the sources weigh (a little over, for the copy's own overhead) with what
  # the volume has; when the volume cannot be read, say nothing and go on.
  defp enough_space(ctx, partial) do
    need = ceil(size(ctx.source.()) * 1.1)

    case ctx.free_bytes.(partial) do
      free when is_integer(free) and free < need ->
        {:error, {:no_space, %{need: need, free: free}}}

      _ ->
        :ok
    end
  end

  @doc false
  def free_bytes(path) do
    with {out, 0} <- System.cmd("df", ["-Pk", path], stderr_to_stdout: true),
         [_header, line | _] <- String.split(out, "\n", trim: true),
         [_fs, _blocks, _used, avail | _] <- String.split(line),
         {kb, ""} <- Integer.parse(avail) do
      kb * 1024
    else
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  end

  defp size(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, size: n}} ->
        n

      {:ok, %{type: :directory}} ->
        Path.wildcard(Path.join(path, "**/*"), match_dot: true)
        |> Enum.reduce(0, fn p, acc ->
          case File.stat(p) do
            {:ok, %{type: :regular, size: n}} -> acc + n
            _ -> acc
          end
        end)

      _ ->
        0
    end
  end

  # ── Plumbing ──────────────────────────────────────────────────────────────

  defp absent(path),
    do: if(File.exists?(path), do: {:error, {:exists, path}}, else: :ok)

  defp ctx(opts) do
    config = Keyword.get_lazy(opts, :config, &Config.current/0)

    %{
      root: Keyword.get_lazy(opts, :root, &root/0),
      config: config,
      copy: Keyword.get(opts, :copy, &hosi_backup/1),
      # what the copy weighs: the event log (the current-state database is not copied)
      source:
        Keyword.get(opts, :source, fn ->
          Path.join(Keyword.fetch!(SukhiFedi.Repo.config(), :dir), "events")
        end),
      free_bytes: Keyword.get(opts, :free_bytes, &free_bytes/1),
      manifest:
        Keyword.get(opts, :manifest, fn path ->
          SukhiFedi.Release.write_backup_manifest!(path)
        end),
      now: Keyword.get(opts, :now, fn -> DateTime.utc_now() |> DateTime.truncate(:second) end)
    }
  end
end
