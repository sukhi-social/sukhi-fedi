# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.MatrixAccount do
  @moduledoc """
  The Matrix side of a sukhi account, as its settings show it: its devices,
  signing one out, and the yes to replacing its cross-signing keys. The caller
  has proved whose account it is, and, for the last two, proved it again.

  The homeserver is one of two (`where/0`): the `:matrix` addon, inside sukhi,
  or sukhi-matrix, a server of its own (`SukhiFedi.MatrixServer`). This is the
  one place that chooses; with neither there is nothing to show.
  """

  alias SukhiFedi.{Matrix, MatrixServer}
  alias SukhiFedi.Matrix.AccountManagement
  alias SukhiFedi.Matrix.Client.Devices
  alias SukhiFedi.Schema.Account

  @doc "Where the homeserver is, or nil."
  @spec where() :: :addon | :server | nil
  def where do
    cond do
      SukhiFedi.Addon.Registry.enabled?(:matrix) -> :addon
      MatrixServer.connected?() -> :server
      true -> nil
    end
  end

  @doc "The account's Matrix ID, devices, and until when (ms) its keys may be replaced."
  @spec state(Account.t()) ::
          {:ok, %{user_id: String.t(), devices: [map()], reset_until: integer() | nil}} | {:error, :not_found}
  def state(%Account{} = account) do
    case where() do
      :addon ->
        with {:ok, user_id} <- user_id(account) do
          {:ok,
           %{
             user_id: user_id,
             devices: Devices.of(account.id, user_id),
             reset_until: AccountManagement.reset_until(user_id)
           }}
        end

      :server ->
        MatrixServer.state(account)

      nil ->
        {:error, :not_found}
    end
  end

  @doc "Sign the device out."
  @spec sign_out(Account.t(), String.t()) :: :ok | {:error, :not_found}
  def sign_out(%Account{} = account, device_id) do
    case where() do
      :addon -> with {:ok, user_id} <- user_id(account), do: Devices.sign_out(account.id, user_id, device_id)
      :server -> MatrixServer.sign_out(account, device_id)
      nil -> {:error, :not_found}
    end
  end

  @doc "The user's yes to replacing their cross-signing keys. Until when (ms)."
  @spec approve_reset(Account.t()) :: {:ok, integer()} | {:error, :not_found | :no_matrix_account | :unavailable}
  def approve_reset(%Account{} = account) do
    case where() do
      :addon -> with {:ok, user_id} <- user_id(account), do: {:ok, AccountManagement.approve_reset(user_id)}
      :server -> MatrixServer.approve_reset(account)
      nil -> {:error, :not_found}
    end
  end

  # an account whose name cannot be a Matrix ID has nothing here
  defp user_id(%Account{username: username}) do
    case Matrix.user_id(username) do
      nil -> {:error, :not_found}
      user_id -> {:ok, user_id}
    end
  end
end
