# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Maintenance.WipeRemote do
  @moduledoc """
  Wipe mirrored remote-origin notes so they can be rebuilt from scratch —
  the "external data is a reconstructible cache" half of keeping external
  and internal data separate. Use it when a peer fed us bad note data and
  the cleanest fix is to drop the mirror and re-mirror it.

  Scope is strictly remote notes (`domain` set, via
  `SukhiFedi.Notes.remote_notes/1`). A local note has no `domain`, so this
  can never touch one. Pass `domain: "peer.example"` to reset just one
  server's notes instead of every remote note.

  Deleting a note takes what points at it in the same write: boosts and
  reactions (their `ap/object`), and every record whose `note_id` is a
  `hosi_ref` with `on_delete: :cascade` — bookmarks, pins, notifications,
  the poll and its options and votes, the preview card; `reports.note_id`
  is `:nilify`. **Accounts and follow edges are not
  touched**, so local follow relationships survive the wipe. Remote actor
  shadows are corrected separately with `RefetchActors` (in-place update),
  not here — they're protected by a `RESTRICT` on `follows.followee_id`
  anyway.

  Two honest caveats, both surfaced by `run(:dry_run)`:

    * A *local* user's reaction / boost / bookmark of a remote note
      references that note, so it cascades away with it. After a rebuild the
      note returns under a fresh id, so such a local interaction couldn't
      have been carried across regardless. Accepted for a personal instance.
    * Rebuild only restores notes the archive (or the origin) still has. A
      remote note that was never archived to `inbound` and whose origin is
      now gone would not come back. So this is a reset of the *cache*, not a
      lossless round-trip — read the dry-run before executing.

  Run on the live gateway, dry-run first, then rebuild:

      bin/sukhi_fedi rpc 'SukhiFedi.Maintenance.WipeRemote.run(:dry_run)'
      bin/sukhi_fedi rpc 'SukhiFedi.Maintenance.WipeRemote.run(:execute)'
      bin/sukhi_fedi rpc 'SukhiFedi.Maintenance.RebuildFromArchive.run(:execute)'

  Scope to one peer:

      bin/sukhi_fedi rpc 'SukhiFedi.Maintenance.WipeRemote.run(:dry_run, domain: "peer.example")'
  """

  import Ecto.Query
  require Logger

  alias SukhiFedi.Maintenance.Progress
  alias SukhiFedi.{Notes, AccountRepo, Repo}
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.Note

  @spec run(:dry_run | :execute, keyword()) :: map()
  def run(mode \\ :dry_run, opts \\ []) do
    domain = opts[:domain]
    scope = scope(domain)
    count = Repo.aggregate(scope, :count, :id)
    # Every (table, column) that goes with a note, or lets go of it — read
    # from the views so one added later is reported, not silently missed.
    cascades = note_fk_refs()

    Logger.info(
      "wipe_remote: mode=#{mode}, domain=#{domain || "(all)"}, " <>
        "remote_notes=#{count}, cascades=#{inspect(cascades)}"
    )

    case mode do
      :dry_run ->
        %{mode: :dry_run, domain: domain, remote_notes: count, cascades: cascades}

      :execute ->
        # One statement, so there is no mid-way count to report; the run row
        # still tells the admin page "this is happening" while it executes.
        %{deleted: deleted} =
          Progress.track("wipe_remote", mode, count, "deleting", fn run ->
            {deleted, _} = Repo.delete_all(scope)
            {%{deleted: deleted}, %{run | done: deleted}}
          end)

        Logger.info("wipe_remote done: deleted #{deleted} remote note(s)")
        %{mode: :execute, domain: domain, deleted: deleted, cascades: cascades}
    end
  end

  defp scope(nil), do: Notes.remote_notes(Note)

  defp scope(domain) when is_binary(domain) do
    # read first, then `in ^ids`: the store has no subquery in a where
    account_ids = AccountRepo.all(from(a in Account, where: a.domain == ^domain, select: a.id))
    from(n in Notes.remote_notes(Note), where: n.account_id in ^account_ids)
  end

  @doc """
  Every `(table, column)` that points at a note: the records a wipe takes with it (or lets go
  of). A view's `hosi_ref(:note_id, ...)` names them; a `hosi_ref` has no target, so the field
  name is what says "a note". Boosts and reactions point at it through `ap/object` instead.
  """
  def note_fk_refs do
    {:ok, modules} = :application.get_key(:sukhi_fedi, :modules)

    refs =
      for m <- modules,
          String.starts_with?(Atom.to_string(m), "Elixir.SukhiFedi.Views."),
          Code.ensure_loaded?(m),
          function_exported?(m, :__hosi__, 1),
          {:note_id, _opts} <- m.__hosi__(:refs),
          do: {m.__schema__(:source), "note_id"}

    Enum.sort(refs ++ [{"boosts", "note_id"}, {"reactions", "note_id"}])
  end
end
