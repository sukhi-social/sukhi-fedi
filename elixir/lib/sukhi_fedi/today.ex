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

  alias SukhiFedi.{AccountRepo, Feedback, JoinApplications, Repo, UpdateStatus}
  alias SukhiFedi.Addons.Moderation

  @type item :: %{
          required(:kind) => String.t(),
          required(:count) => pos_integer(),
          required(:oldest_at) => DateTime.t() | nil,
          optional(:state) => String.t(),
          optional(:version) => String.t() | nil
        }

  @doc """
  The waiting kinds, in the order the page lists them:

    * `"join_applications"` — confirmed applications not yet welcomed or
      declined
    * `"reports"` — open reports (only while the moderation addon runs)
    * `"feedback"` — feedback no admin has marked handled
    * `"update"` — the box's update check (`SukhiFedi.UpdateStatus`) says
      something other than "up to date": a new version is waiting
      (`state: "update_available"`, with its `version`), or the check is in
      trouble (`"rejected"`, `"error"`, `"stale"`). Always `count: 1`. Left
      out when there is no status file (local dev, or a box without the
      update timer). gov only says so: putting a version in is the box's
      job (`docs/OPS_UPDATE_PROPOSAL.ja.md`), not gov's.
  """
  @spec waiting() :: [item()]
  def waiting do
    [join_applications(), reports(), feedback(), update()]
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

  @doc false
  # The update item from what `UpdateStatus.read/0` returned; split out so it
  # can be checked without a status file.
  @spec update_item(UpdateStatus.t() | nil) :: item() | nil
  def update_item(nil), do: nil
  def update_item(%{state: :up_to_date}), do: nil

  def update_item(%{state: state} = status) do
    version =
      case status[:available] do
        %{"version" => v} when is_binary(v) -> v
        _ -> nil
      end

    %{kind: "update", count: 1, oldest_at: nil, state: Atom.to_string(state), version: version}
  end

  defp update, do: update_item(UpdateStatus.read())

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
