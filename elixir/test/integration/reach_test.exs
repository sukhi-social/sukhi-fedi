# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.ReachTest do
  @moduledoc """
  The servers our posts are not reaching, from the delivery node's sends:
  late and given-up sends counted per server, the oldest first, sends that
  arrived or are still on their way left out, and old ones outside the
  window too.
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  alias SukhiFedi.Reach

  defp send!(inbox, state, inserted_at, errors \\ []) do
    SukhiFedi.Queue.repo().insert!(%Oban.Job{
      state: state,
      queue: "delivery",
      worker: "SukhiDelivery.Delivery.Worker",
      args: %{"activity_id" => "https://here.test/a/#{System.unique_integer([:positive])}", "inbox_url" => inbox},
      max_attempts: 10,
      inserted_at: inserted_at,
      errors: errors
    })
  end

  test "nothing late is an empty list" do
    now = DateTime.utc_now()
    send!("https://fine.test/inbox", "completed", DateTime.add(now, -60, :second))
    send!("https://busy.test/inbox", "available", DateTime.add(now, -60, :second))

    assert Reach.unreached(now) == []
  end

  test "late and given-up sends, per server, the longest-troubled first" do
    now = DateTime.utc_now()
    hour = fn h -> DateTime.add(now, -h * 3600, :second) end

    send!("https://slow.test/inbox", "retryable", hour.(3))
    send!("https://slow.test/users/a/inbox", "retryable", hour.(2), [%{"attempt" => 1, "error" => "old"}])
    send!("https://slow.test/inbox", "discarded", hour.(1), [%{"attempt" => 9, "error" => "connection refused"}])
    send!("https://Gone.TEST/inbox", "discarded", hour.(20))
    send!("https://fine.test/inbox", "completed", hour.(1))
    # outside the window: the job would have been pruned, and says nothing now
    send!("https://ancient.test/inbox", "discarded", hour.(24 * Reach.window_days() + 1))

    assert [gone, slow] = Reach.unreached(now)

    assert %{host: "gone.test", retrying: 0, given_up: 1, inboxes: 1, resting_until: nil} = gone

    assert %{host: "slow.test", retrying: 2, given_up: 1, inboxes: 2, last_error: "connection refused"} = slow
    assert DateTime.diff(slow.since, hour.(3)) |> abs() <= 1
  end
end
