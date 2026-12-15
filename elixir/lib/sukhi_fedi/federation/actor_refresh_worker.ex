# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Federation.ActorRefreshWorker do
  @moduledoc """
  A second try at re-reading a remote actor whose `Update` we could not
  act on, because the fetch failed (`AP.Instructions.ActorUpdate`).

  The checks and the store are `ActorUpdate.refresh_known/2`, the same
  ones the inbound path runs; this module only decides *when* to try again.
  A fetch error returns `{:error, _}`, so Oban schedules the next attempt
  by `backoff/1`; anything else ends the job.

  One job per actor while one is still waiting or running: a second failed
  `Update` from the same actor adds nothing, since a later read gets the
  newest document anyway. A finished job does not block a new one.

  The first try is a minute after the failure, then 5 and 15 minutes, 1
  and 3 hours later: five tries over a little more than four hours, so an
  origin that was down for an afternoon is still caught. After that the
  row waits for the actor's next `Update` or a `Maintenance.RefetchActors`
  run.
  """

  use Oban.Worker,
    queue: :preview,
    max_attempts: 5,
    unique: [period: :infinity, keys: [:actor_uri], states: :incomplete]

  require Logger

  alias SukhiFedi.AP.Instructions.ActorUpdate

  # seconds before attempt n + 1, for n = 1..4
  @waits [5 * 60, 15 * 60, 60 * 60, 3 * 60 * 60]
  @first_wait 60

  @doc "Queue a later re-read of `actor_uri`."
  @spec enqueue(String.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(actor_uri) when is_binary(actor_uri) do
    %{actor_uri: actor_uri}
    |> new(schedule_in: @first_wait)
    |> then(&Oban.insert(SukhiFedi.Oban, &1))
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"actor_uri" => actor_uri}, attempt: attempt}) do
    case ActorUpdate.refresh_known(actor_uri) do
      :ok ->
        :ok

      {:error, reason} = error ->
        Logger.info("actor refresh retry #{attempt}: #{actor_uri}: #{inspect(reason)}")
        error
    end
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: wait_after(attempt)

  @doc false
  def wait_after(attempt) when is_integer(attempt) and attempt >= 1,
    do: Enum.at(@waits, attempt - 1, List.last(@waits))
end
