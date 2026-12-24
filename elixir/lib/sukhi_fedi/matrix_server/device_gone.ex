# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.MatrixServer.DeviceGone do
  @moduledoc """
  Tells sukhi-matrix that a Matrix device was signed out, and again for a day
  or so if it does not answer.

  The tokens are in `AccountRepo` and the job is in `QueueRepo`, so the two are
  not one write, and the revoking may be part of a transaction that is not
  finished when the job is queued (a changed password). So the job waits a
  little, and looks for itself: a device that is signed in when it runs (signed
  in again, given a new key, or never signed out after all) is left alone.
  """

  use Oban.Worker, queue: :monitor, max_attempts: 12

  alias SukhiFedi.{Accounts, MatrixServer}
  alias SukhiFedi.Schema.Account

  require Logger

  @wait_seconds 5

  @doc "Queue it. A queue that cannot be written is logged, not raised."
  @spec enqueue(String.t(), String.t()) :: :ok
  def enqueue(account_id, device_id) do
    job = new(%{account_id: account_id, device_id: device_id}, schedule_in: @wait_seconds)

    case Oban.insert(SukhiFedi.Oban, job) do
      {:ok, _} -> :ok
      {:error, reason} -> not_queued(reason)
    end
  rescue
    e -> not_queued(e.__struct__)
  end

  defp not_queued(reason),
    do: Logger.error("a signed-out Matrix device is not told to sukhi-matrix: #{inspect(reason)}")

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"account_id" => account_id, "device_id" => device_id}}) do
    cond do
      not MatrixServer.connected?() -> {:cancel, :not_connected}
      MatrixServer.signed_in?(account_id, device_id) -> :ok
      true -> tell(Accounts.get(account_id), device_id)
    end
  end

  defp tell(%Account{username: username}, device_id), do: MatrixServer.device_gone(username, device_id)
  defp tell(nil, _device_id), do: :ok
end
