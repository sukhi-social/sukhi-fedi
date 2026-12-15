# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Store.Directory do
  @moduledoc """
  The one door to room aliases and the room directory in the store
  (`SukhiFedi.Views.MatrixAlias`, `SukhiFedi.Views.MatrixPublicRoom`). Who may
  name or list a room is decided before, by `SukhiFedi.Matrix.Client.Directory`.
  """

  import Ecto.Query

  alias SukhiFedi.Repo
  alias SukhiFedi.Views.{MatrixAlias, MatrixPublicRoom}

  @doc "The alias's record, or nil."
  @spec find_alias(String.t()) :: %MatrixAlias{} | nil
  def find_alias(name), do: Repo.one(from a in MatrixAlias, where: a.alias == ^name)

  @doc "The room's aliases, oldest first."
  @spec aliases(String.t()) :: [String.t()]
  def aliases(room_id),
    do: Repo.all(from a in MatrixAlias, where: a.room_id == ^room_id, order_by: a.id, select: a.alias)

  @doc "Name the room. `{:error, :taken}` if the name is someone else's already."
  @spec put_alias(String.t(), String.t(), String.t()) :: :ok | {:error, :taken}
  def put_alias(name, room_id, creator) do
    case Repo.insert(MatrixAlias.changeset(%MatrixAlias{}, %{alias: name, room_id: room_id, creator: creator})) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :taken}
    end
  end

  @doc "Take the name away."
  @spec delete_alias(String.t()) :: :ok
  def delete_alias(name) do
    Repo.delete_all(from a in MatrixAlias, where: a.alias == ^name)
    :ok
  end

  @doc "The rooms in the directory, oldest listing first."
  @spec public_rooms() :: [String.t()]
  def public_rooms, do: Repo.all(from p in MatrixPublicRoom, order_by: p.id, select: p.room_id)

  @doc "Is the room in the directory?"
  @spec public?(String.t()) :: boolean()
  def public?(room_id), do: Repo.one(from p in MatrixPublicRoom, where: p.room_id == ^room_id, select: p.id) != nil

  @doc "List the room, or take it off the list."
  @spec set_public(String.t(), boolean()) :: :ok
  def set_public(room_id, true) do
    case Repo.insert(MatrixPublicRoom.changeset(%MatrixPublicRoom{}, %{room_id: room_id})) do
      {:ok, _} -> :ok
      # listed already
      {:error, _} -> :ok
    end
  end

  def set_public(room_id, false) do
    Repo.delete_all(from p in MatrixPublicRoom, where: p.room_id == ^room_id)
    :ok
  end
end
