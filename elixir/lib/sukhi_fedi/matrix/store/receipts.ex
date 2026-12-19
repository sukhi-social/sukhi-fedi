# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Store.Receipts do
  @moduledoc """
  The one door to read receipts in the store (`SukhiFedi.Views.MatrixReceipt`).
  It keeps what it is given: who may send a receipt, and for which event, is
  decided before, by `SukhiFedi.Matrix.Client.Ephemeral`.

  A receipt only moves forward: one for an event the room stored before the
  one already kept is not kept. Two at once on the same receipt: the later
  write stands.
  """

  import Ecto.Query

  alias SukhiFedi.Repo
  alias SukhiFedi.Views.MatrixReceipt

  @doc """
  The receipts in these rooms whose place in the stream is past `since`
  (all of them, `since` nil).
  """
  @spec receipts([String.t()], String.t() | nil) :: [%MatrixReceipt{}]
  def receipts([], _since), do: []

  def receipts(room_ids, nil), do: Repo.all(from r in MatrixReceipt, where: r.room_id in ^room_ids)

  def receipts(room_ids, since),
    do: Repo.all(from r in MatrixReceipt, where: r.room_id in ^room_ids and r.stream > ^since)

  @doc """
  Keep that `user_id` has read up to `event_id` (stored under the record ID
  `event_at`) at `ts`. `:old` when the receipt kept is already as far or
  further on.
  """
  @spec put(String.t(), String.t(), String.t(), String.t(), String.t(), String.t(), integer(), pos_integer()) ::
          :ok | :old
  def put(room_id, user_id, type, thread_id, event_id, event_at, ts, tries \\ 2) do
    stream = Ecto.UUID.generate(version: 7, precision: :monotonic)

    kept =
      Repo.one(
        from r in MatrixReceipt,
          where:
            r.room_id == ^room_id and r.user_id == ^user_id and r.receipt_type == ^type and
              r.thread_id == ^thread_id
      )

    case kept do
      nil ->
        attrs = %{
          room_id: room_id,
          user_id: user_id,
          receipt_type: type,
          thread_id: thread_id,
          event_id: event_id,
          event_at: event_at,
          ts: ts,
          stream: stream
        }

        case Repo.insert(MatrixReceipt.changeset(%MatrixReceipt{}, attrs)) do
          {:ok, _} -> :ok
          # someone made it between the read and the insert
          {:error, _} when tries > 1 -> put(room_id, user_id, type, thread_id, event_id, event_at, ts, tries - 1)
          {:error, changeset} -> raise "receipt not kept: #{inspect(changeset.errors)}"
        end

      %{event_at: at} when at >= event_at ->
        :old

      row ->
        {:ok, _} = Repo.update(MatrixReceipt.read_changeset(row, event_id, event_at, ts, stream))
        :ok
    end
  end
end
