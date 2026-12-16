# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Maintenance.HollowRemote do
  @moduledoc """
  The nightly care that hollows old remote notes: their body goes, their shell stays.
  `SukhiFedi.RemoteRetention` says which notes; this module does it, a batch at a time.

  For each batch of `@batch` notes, in one pass each:

    1. the preview cards of those notes are deleted;
    2. the notes are updated in one write: `content` empty, `title`, `cw`, `mfm`, `emojis`,
       `tags` and `media_ids` taken out, `hollowed_at` set. The write re-checks that each note
       is still remote, public or unlisted and not hollow.

  Media records are only unlinked (`media_ids` emptied), not deleted: a media record names a
  file (`hosi_file(:url)`), and ecto_hosi removes such records only through `Repo.erase*`.
  A remote one holds an address and no file here; the later erase of unreferenced records
  takes it.

  A run that stops between steps leaves a note that is not hollow yet, so the next run picks
  it up again; deleting what is already gone is nothing. Nothing is sent to other servers.

  A run stops at `per_night` notes or after `minutes`, whichever comes first, and goes on
  the next night. Polls are left as they are (a local vote would go with them).

  Disk space is not freed here: the store keeps the old values in its history until
  hosigraph's carry-forward lands. What gets lighter is "now" — what reads look at.

      bin/sukhi_fedi rpc 'SukhiFedi.Maintenance.HollowRemote.run(:dry_run)'
      bin/sukhi_fedi rpc 'SukhiFedi.Maintenance.HollowRemote.run(:execute)'

  `:execute` by hand runs even when the nightly job is off; `settings:` overrides the instance
  config for that run (`%{"after_days" => 120}` merges over it).
  """

  import Ecto.Query
  require Logger

  alias SukhiFedi.Maintenance.Progress
  alias SukhiFedi.{RemoteRetention, Repo, Visibility}
  alias SukhiFedi.Views.{Note, PreviewCard}

  @batch 200

  @spec run(:dry_run | :execute, keyword()) :: map()
  def run(mode \\ :dry_run, opts \\ []) do
    # The time limit counts from here, the job's start, so the reads below are inside it.
    started = System.monotonic_time(:millisecond)
    # `settings:` follows the same rules as the file (14 days at least, minutes up to 12).
    settings =
      RemoteRetention.settings()
      |> Map.merge(Keyword.get(opts, :settings, %{}))
      |> SukhiShared.InstanceConfig.check_hollow_remote_notes!()
    now = Keyword.get_lazy(opts, :now, &now/0)
    cutoff = RemoteRetention.cutoff(settings, now)
    held = RemoteRetention.held(now)
    scope = RemoteRetention.hollowable(cutoff, held)
    hollowable = Repo.aggregate(scope, :count, :id)

    report = %{
      after_days: settings["after_days"],
      cutoff: cutoff,
      hollowable: hollowable,
      held: %{notes: length(held.note_ids), accounts: length(held.account_ids)}
    }

    Logger.info("hollow_remote: mode=#{mode} #{inspect(report)}")

    case mode do
      :dry_run ->
        Map.put(report, :mode, :dry_run)

      :execute ->
        budget = min(hollowable, settings["per_night"])
        deadline = started + settings["minutes"] * 60_000

        %{hollowed: hollowed} =
          Progress.track("hollow_remote", :execute, budget, "hollowing", fn run ->
            {hollowed, run} = loop(cutoff, now, budget, deadline, 0, run)
            {%{hollowed: hollowed}, run}
          end)

        Logger.info("hollow_remote done: hollowed #{hollowed} note(s)")
        Map.merge(report, %{mode: :execute, hollowed: hollowed, left: hollowable - hollowed})
    end
  end

  # Holds, open reports and the live scope are read again for every batch, so a note held,
  # reported or hollowed meanwhile drops out. What is left is the gap between that read and the
  # batch's write (one batch, two stores); a hold placed for a note already hollowed keeps the
  # shell, and the store's history still has the body until the carry-forward.
  defp loop(_cutoff, _now, budget, _deadline, hollowed, run) when budget <= 0,
    do: {hollowed, run}

  defp loop(cutoff, now, budget, deadline, hollowed, run) do
    case System.monotonic_time(:millisecond) >= deadline do
      true ->
        {hollowed, run}

      false ->
        take = min(@batch, budget)

        ids =
          cutoff
          |> RemoteRetention.hollowable(RemoteRetention.held(now))
          |> order_by([n], asc: n.id)
          |> limit(^take)
          |> select([n], n.id)
          |> Repo.all()

        case ids do
          [] ->
            {hollowed, run}

          ids ->
            done = hollow_batch!(ids, now)
            run = Enum.reduce(1..done//1, run, fn _, run -> Progress.step(run, :ok) end)
            loop(cutoff, now, budget - length(ids), deadline, hollowed + done, run)
        end
    end
  end

  @doc false
  # One batch, as the moduledoc lists it. Answers how many notes became shells.
  def hollow_batch!(ids, %DateTime{} = now) do
    {_, _} = Repo.delete_all(from(c in PreviewCard, where: c.note_id in ^ids))

    {hollowed, _} =
      Repo.update_all(
        from(n in Note,
          where:
            n.id in ^ids and not is_nil(n.domain) and is_nil(n.hollowed_at) and
              n.visibility in ^Visibility.public_only()
        ),
        set: [
          content: "",
          title: nil,
          cw: nil,
          mfm: nil,
          emojis: [],
          tags: [],
          media_ids: [],
          hollowed_at: now
        ]
      )

    hollowed
  end


  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
