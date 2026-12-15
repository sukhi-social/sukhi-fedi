# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Reach do
  @moduledoc """
  Which servers our posts are not reaching, said per server and not per
  job (`docs/GOV_PLAN.ja.md` §3b, 3): "nothing has reached
  ◯◯.example since yesterday (n sends)", and whether that server told us
  it is resting (FEP-f799), in which case being late is expected.

  Read from the sends the delivery node keeps (`SukhiDelivery.Delivery.Worker`
  jobs in `oban_jobs`) over the last `window_days/0` days: one being
  retried is late, one given up on never arrived. Jobs are pruned, so an
  older trouble has nothing to say here.

  The last error is kept for "くわしく"; the page leads with the server and
  how long, not with the error.
  """

  import Ecto.Query

  alias SukhiShared.DeliverySuspension.{Cache, Gate, Policy}

  @send_worker "SukhiDelivery.Delivery.Worker"
  @window_days 2
  @limit 50
  @error_chars 300

  @type item :: %{
          host: String.t(),
          retrying: non_neg_integer(),
          given_up: non_neg_integer(),
          inboxes: pos_integer(),
          since: DateTime.t(),
          resting_until: DateTime.t() | nil,
          last_error: String.t() | nil
        }

  @doc "How many days back the sends are read."
  def window_days, do: @window_days

  @doc """
  The servers with late or given-up sends, the longest-troubled first, at
  most #{@limit}:

    * `host`
    * `retrying` — sends still being retried
    * `given_up` — sends given up on
    * `inboxes` — how many of its inboxes these were for
    * `since` — when the oldest of them was queued
    * `resting_until` — the end of its FEP-f799 rest, if one is in effect
    * `last_error` — the newest error, cut to #{@error_chars} characters

  `[]` means every send in the window arrived or is still on its way.
  """
  @spec unreached(DateTime.t()) :: [item()]
  def unreached(now \\ DateTime.utc_now()) do
    since = now |> DateTime.add(-@window_days * 86_400, :second) |> DateTime.to_naive()

    query =
      from(j in "oban_jobs",
        where:
          j.worker == ^@send_worker and j.state in ["retryable", "discarded"] and
            j.inserted_at >= ^since,
        group_by: [fragment("CAST(?->>'inbox_url' AS TEXT)", j.args), j.state],
        select:
          {fragment("CAST(?->>'inbox_url' AS TEXT)", j.args), j.state, count(j.id),
           min(type(j.inserted_at, :naive_datetime))}
      )

    SukhiFedi.Queue.job_repos()
    |> Enum.flat_map(& &1.all(query))
    |> Enum.filter(fn {inbox, _, _, _} -> is_binary(host(inbox)) end)
    |> Enum.group_by(fn {inbox, _, _, _} -> host(inbox) end)
    |> Enum.map(fn {host, rows} -> summarize(host, rows, now) end)
    |> Enum.sort_by(&DateTime.to_unix(&1.since, :microsecond))
    |> Enum.take(@limit)
    |> Enum.map(&Map.put(&1, :last_error, last_error(&1.inbox_urls)))
    |> Enum.map(&Map.delete(&1, :inbox_urls))
  end

  defp summarize(host, rows, now) do
    inboxes = rows |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    count = fn state -> rows |> Enum.filter(&(elem(&1, 1) == state)) |> Enum.map(&elem(&1, 2)) |> Enum.sum() end
    oldest = rows |> Enum.map(&elem(&1, 3)) |> Enum.min(NaiveDateTime)

    %{
      host: host,
      retrying: count.("retryable"),
      given_up: count.("discarded"),
      inboxes: length(inboxes),
      since: DateTime.from_naive!(oldest, "Etc/UTC"),
      resting_until: resting_until(inboxes, now),
      inbox_urls: inboxes
    }
  end

  # A rest is announced for an inbox or for a whole origin; any inbox of the
  # server that is resting means the server is.
  defp resting_until(inboxes, now) do
    inboxes
    |> Enum.map(&Gate.resume_at(&1, now, Cache.candidates(&1), Policy.default()))
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
  end

  defp last_error(inboxes) do
    query =
      from(j in "oban_jobs",
        where:
          j.worker == ^@send_worker and j.state in ["retryable", "discarded"] and
            fragment("CAST(?->>'inbox_url' AS TEXT)", j.args) in ^inboxes,
        order_by: [desc: j.id],
        limit: 1,
        select: type(j.errors, {:array, :map})
      )

    SukhiFedi.Queue.job_repos()
    |> Enum.flat_map(& &1.all(query))
    |> Enum.find_value(fn errors -> errors |> List.wrap() |> List.last() |> error_text() end)
  end

  defp error_text(%{"error" => e}) when is_binary(e), do: String.slice(e, 0, @error_chars)
  defp error_text(_), do: nil

  defp host(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: h} when is_binary(h) and h != "" -> String.downcase(h)
      _ -> nil
    end
  end

  defp host(_), do: nil
end
