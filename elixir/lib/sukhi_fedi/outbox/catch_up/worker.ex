# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Outbox.CatchUp.Worker do
  @moduledoc """
  The ten-minute run of `Outbox.CatchUp` (`config/config.exs` crontab), which also covers a
  node coming back after a stop. Skipped while the server is draining for a stop. One at a time,
  so two runs never queue the same event twice.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 1,
    unique: [period: 9 * 60, states: [:available, :scheduled, :executing]]

  require Logger

  alias SukhiFedi.Outbox.CatchUp

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    if SukhiShared.Intake.closed?() do
      Logger.info("outbox catch-up: skipped, the server is draining")
    else
      %{checked: _, queued: _} = CatchUp.run()
    end

    :ok
  end
end
