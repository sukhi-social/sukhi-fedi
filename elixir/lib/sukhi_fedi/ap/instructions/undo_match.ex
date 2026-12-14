# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AP.Instructions.UndoMatch do
  @moduledoc """
  Which stored row an inbound `Undo` reverses. The one place that answers
  it, for every handler that deletes on an `Undo`.

  A boost or a follow is stored once per (actor, target) pair, so the pair
  alone would let an old `Undo` (delayed, or sent again) remove the newer
  boost or follow that replaced the one it was about. The row keeps the id
  of the activity that made it (`ap_id`), and the `Undo` names that id in
  its `object`: when both are known they must be the same. A row stored
  before its id was kept, or an `Undo` that names no id, falls back to the
  pair, which is what every `Undo` matched before.
  """

  import Ecto.Query

  @doc "Narrow `query` (rows of one pair) to the one the `Undo`'s `inner` object made."
  @spec scope(Ecto.Queryable.t(), term()) :: Ecto.Query.t()
  def scope(query, inner) do
    case activity_id(inner) do
      id when is_binary(id) -> where(query, [r], is_nil(r.ap_id) or r.ap_id == ^id)
      nil -> from(r in query)
    end
  end

  @doc "The id of the activity an `Undo` reverses, or nil when it names none."
  @spec activity_id(term()) :: String.t() | nil
  def activity_id(%{"id" => id}) when is_binary(id) and id != "", do: id
  def activity_id(_inner), do: nil
end
