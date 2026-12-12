# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiDelivery.PullFederation.Log do
  @moduledoc """
  The per-actor log a puller reads, numbered per actor by seq. Written here,
  served by the gateway; both go through the store (`SukhiDelivery.Store`).

  An entry is the signed activity body exactly as it would have been POSTed,
  so the puller's admission path sees the same bytes (and the same FEP-8b32
  proof) a push would have carried. `append/3` is idempotent on the activity
  id — an Oban retry of the fan-out appends once.
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  alias SukhiDelivery.Store
  alias SukhiShared.PullStats

  # Per-actor cap, and the age past which entries go even under the cap. The
  # gateway answers a cursor older than the oldest kept entry with a resync.
  @keep_per_actor 10_000
  @keep_days 14

  def keep_per_actor, do: @keep_per_actor
  def keep_days, do: @keep_days

  @doc """
  Append `body` to `account_id`'s log. Returns `{:ok, %{id, seq}}`; the
  existing entry's numbers when `activity_id` is already there.
  """
  @spec append(String.t(), String.t(), map()) :: {:ok, %{id: String.t(), seq: pos_integer()}}
  def append(account_id, activity_id, body)
      when is_uuid(account_id) and is_binary(activity_id) do
    case Store.pull_append(account_id, activity_id, body) do
      {:appended, numbers} ->
        PullStats.bump("log_appended")
        {:ok, numbers}

      {:existing, numbers} ->
        {:ok, numbers}
    end
  end

  @doc """
  Take an activity out of the log (a Delete is pushed to everyone, and a
  puller must not later be handed the Create it retracts). The seq stays
  used; pullers see a gap, which is harmless.
  """
  @spec retract(String.t()) :: non_neg_integer()
  def retract(activity_id) when is_binary(activity_id), do: Store.pull_retract(activity_id)

  @doc """
  Drop entries past the age limit or over the per-actor cap; the store
  remembers per actor how far the pruning reached, so the gateway can tell a
  puller it has missed entries. Returns how many went.
  """
  @spec prune(DateTime.t()) :: non_neg_integer()
  def prune(now \\ DateTime.utc_now()), do: Store.pull_prune(now, @keep_days, @keep_per_actor)
end
