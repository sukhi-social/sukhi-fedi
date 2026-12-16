# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Maintenance.HollowRemote do
  @moduledoc """
  The nightly care that hollows old remote notes: their body goes, their shell stays.
  `SukhiFedi.RemoteRetention` says which notes; this module does it, a batch at a time.

  For each batch of `@batch` notes, in one pass each:

    1. the preview cards of those notes are deleted;
    2. their media records are deleted — only remote ones (`remote_url` set), which hold an
       address and no file here;
    3. the notes are updated in one write: `content` empty, `title`, `cw`, `mfm`, `emojis`,
       `tags` and `media_ids` taken out, `hollowed_at` set. The write re-checks that each note
       is still remote, public or unlisted and not hollow.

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
  alias SukhiFedi.Views.{Media, Note, PreviewCard}

  @batch 200

  @spec run(:dry_run | :execute, keyword()) :: map()
  def run(mode \\ :dry_run, opts \\ []) do
    settings = Map.merge(RemoteRetention.settings(), Keyword.get(opts, :settings, %{}))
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
        deadline = System.monotonic_time(:millisecond) + settings["minutes"] * 60_000

        %{hollowed: hollowed} =
          Progress.track("hollow_remote", :execute, budget, "hollowing", fn run ->
            {hollowed, run} = loop(scope, now, budget, deadline, 0, run)
            {%{hollowed: hollowed}, run}
          end)

        Logger.info("hollow_remote done: hollowed #{hollowed} note(s)")
        Map.merge(report, %{mode: :execute, hollowed: hollowed, left: hollowable - hollowed})
    end
  end

  # The live scope is read again for every batch, so a note held or hollowed meanwhile drops out.
  defp loop(_scope, _now, budget, _deadline, hollowed, run) when budget <= 0, do: {hollowed, run}

  defp loop(scope, now, budget, deadline, hollowed, run) do
    case System.monotonic_time(:millisecond) >= deadline do
      true ->
        {hollowed, run}

      false ->
        take = min(@batch, budget)

        ids =
          scope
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
            loop(scope, now, budget - length(ids), deadline, hollowed + done, run)
        end
    end
  end

  @doc false
  # One batch, as the moduledoc lists it. Answers how many notes became shells.
  def hollow_batch!(ids, %DateTime{} = now) do
    media_ids =
      from(n in Note, where: n.id in ^ids, select: n.media_ids)
      |> Repo.all()
      |> List.flatten()

    {_, _} = Repo.delete_all(from(c in PreviewCard, where: c.note_id in ^ids))
    :ok = delete_remote_media(media_ids)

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

  defp delete_remote_media([]), do: :ok

  defp delete_remote_media(media_ids) do
    {_, _} =
      Repo.delete_all(from(m in Media, where: m.id in ^media_ids and not is_nil(m.remote_url)))

    :ok
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
