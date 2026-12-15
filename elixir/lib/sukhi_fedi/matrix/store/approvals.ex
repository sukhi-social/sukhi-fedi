# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Store.Approvals do
  @moduledoc """
  The one door to the approvals users give in sukhi's settings
  (`SukhiFedi.Views.MatrixApproval`). How long one is good for, and when
  one is needed, is `SukhiFedi.Matrix.AccountManagement`'s to say.
  """

  import Ecto.Query

  alias SukhiFedi.Repo
  alias SukhiFedi.Views.MatrixApproval

  @doc "Keep the user's approval, good until `until_ms`, in place of the one before."
  @spec put(String.t(), integer(), pos_integer()) :: :ok
  def put(user_id, until_ms, tries \\ 2) do
    case Repo.one(from a in MatrixApproval, where: a.user_id == ^user_id) do
      nil ->
        case Repo.insert(MatrixApproval.changeset(%MatrixApproval{}, %{user_id: user_id, until_ms: until_ms})) do
          {:ok, _} -> :ok
          # someone kept one between the read and the insert
          {:error, _} when tries > 1 -> put(user_id, until_ms, tries - 1)
          {:error, changeset} -> raise "matrix approval not kept: #{inspect(changeset.errors)}"
        end

      row ->
        {:ok, _} = Repo.update(MatrixApproval.until_changeset(row, until_ms))
        :ok
    end
  end

  @doc "Until when the user's approval is good, or nil."
  @spec until_ms(String.t()) :: integer() | nil
  def until_ms(user_id) do
    Repo.one(from a in MatrixApproval, where: a.user_id == ^user_id, select: a.until_ms)
  end

  @doc """
  Use the user's approval, if it is still good at `now_ms`: it is gone
  after, so two uses at once get one `:ok`. An approval past its time is
  taken away too.
  """
  @spec take(String.t(), integer()) :: :ok | :none
  def take(user_id, now_ms) do
    {good, _} = Repo.delete_all(from a in MatrixApproval, where: a.user_id == ^user_id and a.until_ms > ^now_ms)
    _ = Repo.delete_all(from a in MatrixApproval, where: a.user_id == ^user_id)
    if good > 0, do: :ok, else: :none
  end
end
