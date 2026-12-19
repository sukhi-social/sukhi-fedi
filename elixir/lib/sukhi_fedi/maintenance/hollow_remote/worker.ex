# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Maintenance.HollowRemote.Worker do
  @moduledoc """
  The nightly run of `Maintenance.HollowRemote` (`config/config.exs` crontab). Does nothing
  unless `maintenance.hollow_remote_notes.enabled` is true in the instance config, or while
  the server is draining for a stop. One at a time: a night that overruns is not stacked on.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 1,
    unique: [period: 23 * 60 * 60, states: [:available, :scheduled, :executing]]

  require Logger

  alias SukhiFedi.Maintenance.HollowRemote
  alias SukhiFedi.RemoteRetention

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    case {RemoteRetention.settings(), SukhiShared.Intake.closed?()} do
      {%{"enabled" => true}, false} ->
        %{hollowed: _} = HollowRemote.run(:execute)
        :ok

      {%{"enabled" => true}, true} ->
        Logger.info("hollow_remote: skipped, the server is draining")
        :ok

      {_off, _intake} ->
        :ok
    end
  end
end
