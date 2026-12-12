# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Records do
  @moduledoc "Finding a record by an API ID."
  alias SukhiFedi.Views.{Actor, Boost, Follow, Ids, Note, Reaction, Tombstone}
  alias SukhiFedi.Repo

  @views [Note, Boost, Reaction, Follow, Actor, Tombstone]

  @doc """
  The record an API ID names, through the view of its type (a deleted one as `Tombstone`), or nil.
  Takes the record's UUID, or its `s1k` form (also grouped or in upper case).
  """
  def resolve(queried) do
    case Ecto.Type.cast(Ecto.Hosi.UUIDv7, queried) do
      {:ok, uuid} ->
        by_id(uuid)

      :error ->
        case Ids.decode_s1(Ids.normalize(queried)) do
          {:ok, %{uuid: uuid}} -> by_id(uuid)
          :error -> nil
        end
    end
  end

  # the id says nothing of the type: ask each view
  defp by_id(uuid) do
    Enum.find_value(@views, &Repo.get(&1, uuid))
  end
end
