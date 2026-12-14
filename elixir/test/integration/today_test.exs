# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.TodayTest do
  @moduledoc """
  What is waiting for an admin (gov's first page): each kind with how many
  and since when, and nothing at all when nothing waits. Join applications
  use `JoinApplications.waiting_query/0`, the same query as `list_waiting/0`
  (`join_applications_test.exs`).
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  alias SukhiFedi.{Feedback, Today}
  alias SukhiFedi.Addons.Moderation
  alias SukhiFedi.Schema.Account

  @by "019a0000-0000-7000-8000-000000000001"

  defp account!(name), do: insert_account!(%Account{username: name, display_name: name, summary: ""})

  test "nothing waiting is an empty list" do
    assert Today.waiting() == []
  end

  test "open reports and unhandled feedback, each counted, with the oldest's time" do
    alice = account!("today_alice")
    bob = account!("today_bob")

    {:ok, first} = Moderation.create_report(%{account_id: alice.id, target_id: bob.id, comment: "spam"})
    {:ok, _} = Moderation.create_report(%{account_id: alice.id, target_id: bob.id, comment: "again"})
    {:ok, done} = Moderation.create_report(%{account_id: bob.id, target_id: alice.id})
    {:ok, _} = Moderation.resolve_report(done.id, alice.id)

    {:ok, note} = Feedback.submit(%{"body" => "the button is hard to find"}, alice.id)
    {:ok, handled} = Feedback.submit(%{"body" => "thanks"}, nil)
    {:ok, _} = Feedback.mark_handled(handled.id, @by)

    assert [
             %{kind: "reports", count: 2, oldest_at: reports_since},
             %{kind: "feedback", count: 1, oldest_at: feedback_since}
           ] = Today.waiting()

    assert reports_since == first.registered_at
    assert feedback_since == note.registered_at
  end
end
