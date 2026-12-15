# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Store.Devices do
  @moduledoc """
  The one door to the names users gave their Matrix devices
  (`SukhiFedi.Views.MatrixDevice`). Whose device it is, and whether it
  exists, is decided before, by `SukhiFedi.Matrix.Client.Devices`.
  """

  import Ecto.Query

  alias SukhiFedi.Repo
  alias SukhiFedi.Views.MatrixDevice

  @doc "The names these users gave their devices: `%{{user_id, device_id} => name}`."
  @spec names([String.t()]) :: %{{String.t(), String.t()} => String.t()}
  def names([]), do: %{}

  def names(user_ids) do
    from(d in MatrixDevice, where: d.user_id in ^user_ids)
    |> Repo.all()
    |> Map.new(&{{&1.user_id, &1.device_id}, &1.display_name})
  end

  @doc "Name the device. Two at once: the later one stands."
  @spec put_name(String.t(), String.t(), String.t(), pos_integer()) :: :ok
  def put_name(user_id, device_id, name, tries \\ 2) do
    case Repo.one(from d in MatrixDevice, where: d.user_id == ^user_id and d.device_id == ^device_id) do
      nil ->
        attrs = %{user_id: user_id, device_id: device_id, display_name: name}

        case Repo.insert(MatrixDevice.changeset(%MatrixDevice{}, attrs)) do
          {:ok, _} -> :ok
          # someone made it between the read and the insert
          {:error, _} when tries > 1 -> put_name(user_id, device_id, name, tries - 1)
          {:error, changeset} -> raise "device name not kept: #{inspect(changeset.errors)}"
        end

      row ->
        {:ok, _} = Repo.update(MatrixDevice.name_changeset(row, name))
        :ok
    end
  end

  @doc "Forget the name of a device that was signed out."
  @spec forget(String.t(), String.t()) :: :ok
  def forget(user_id, device_id) do
    Repo.delete_all(from d in MatrixDevice, where: d.user_id == ^user_id and d.device_id == ^device_id)
    :ok
  end
end
