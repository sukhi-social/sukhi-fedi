# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AP.FollowAcceptWorker do
  @moduledoc """
  Accept an inbound `Follow` whose actor could not be resolved when it came
  in (`SukhiFedi.AP.Instructions.Follows.handle_accepted_follow/3`).

  Oban's growing delay spreads the 16 attempts over about 18 hours. After the
  last one the follow is dropped: the other side never got an Accept.
  """

  use Oban.Worker,
    queue: :publish,
    max_attempts: 16,
    unique: [period: :infinity, keys: [:follower_uri, :followee_id], states: :incomplete]

  import Ecto.Query, only: [from: 2]

  alias SukhiFedi.AP.Instructions.Follows

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    Follows.retry_accepted_follow(args["save_data"], args["reply"], args["inbox_url"])
  end

  @doc """
  Drop the waiting retry of this follow, if there is one (an `Undo` came).
  With `follow_id` (the id the `Undo` names), only a retry of that Follow,
  or of one that carried no id, is dropped: a newer Follow's stays.
  """
  def cancel(follower_uri, followee_id, follow_id \\ nil) do
    worker = inspect(__MODULE__)

    query =
      from(j in Oban.Job,
        where:
          j.worker == ^worker and
            fragment("?->>'follower_uri' = ?", j.args, ^follower_uri) and
            fragment("?->>'followee_id' = ?", j.args, ^followee_id)
      )

    query =
      if is_binary(follow_id),
        do:
          from(j in query,
            where:
              fragment(
                "coalesce(?->'save_data'->'follow'->>'id', ?) = ?",
                j.args,
                ^follow_id,
                ^follow_id
              )
          ),
        else: query

    Oban.cancel_all_jobs(SukhiFedi.Oban, query)
  end
end
