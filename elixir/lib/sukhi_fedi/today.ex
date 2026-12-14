# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Today do
  @moduledoc """
  What is waiting for an admin, said as things to do rather than numbers:
  the first page of gov.sukhi.social ("きょうのこと", `docs/GOV_PLAN.ja.md`
  §3b).

  Each item is a kind of waiting work, how many are waiting and when the
  oldest one came in, so the page can say "3 applications, the oldest from
  three days ago" and open the list. A kind with nothing waiting is left
  out: on a small server the usual answer is an empty list, which the page
  shows as "nothing to do right now".

  This is the one place that decides what counts as waiting; the page only
  draws it.
  """

  import Ecto.Query

  alias SukhiFedi.{AccountRepo, Feedback, JoinApplications, Repo}
  alias SukhiFedi.Addons.Moderation

  @type item :: %{kind: String.t(), count: pos_integer(), oldest_at: DateTime.t() | nil}

  @doc """
  The waiting kinds, in the order the page lists them:

    * `"join_applications"` — confirmed applications not yet welcomed or
      declined
    * `"reports"` — open reports (only while the moderation addon runs)
    * `"feedback"` — feedback no admin has marked handled
  """
  @spec waiting() :: [item()]
  def waiting do
    [join_applications(), reports(), feedback()]
    |> Enum.reject(&is_nil/1)
  end

  defp join_applications do
    base = JoinApplications.waiting_query()

    case AccountRepo.aggregate(base, :count, :id) do
      0 ->
        nil

      n ->
        oldest =
          AccountRepo.one(from(a in base, order_by: [asc: a.created_at], limit: 1, select: a.created_at))

        item("join_applications", n, oldest)
    end
  end

  defp reports do
    if SukhiFedi.Addon.Registry.enabled?(:moderation) do
      store_item(Moderation.open_reports_query(), "reports")
    end
  end

  defp feedback do
    store_item(Feedback.unhandled_query(), "feedback")
  end

  # A store record's id is a UUIDv7, so the smallest id is the oldest one.
  defp store_item(base, kind) do
    case Repo.aggregate(base, :count, :id) do
      0 ->
        nil

      n ->
        oldest = Repo.one(from(r in base, order_by: [asc: r.id], limit: 1, select: r.registered_at))
        item(kind, n, oldest)
    end
  end

  defp item(kind, count, oldest_at), do: %{kind: kind, count: count, oldest_at: oldest_at}
end
