# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Outbox do
  @moduledoc """
  Transactional Outbox writer.

  Use `enqueue_multi/6` inside an `Ecto.Multi` after the domain write:
  if the event cannot be written, the transaction fails with it. The
  `SukhiDelivery.Outbox.Relay` process on the delivery node then turns
  pending rows into Oban delivery jobs.

  The `outbox` table is in PostgreSQL (`SukhiFedi.AccountRepo`), and the
  domain rows are in the store. A Multi over the store is therefore not one
  atomic write: a node that stops between the domain write and the event
  leaves the row without it, and a rollback does not take back an event
  already written.

  ## Example

      Ecto.Multi.new()
      |> Ecto.Multi.insert(:note, Note.changeset(%Note{}, attrs))
      |> SukhiFedi.Outbox.enqueue_multi(
           :outbox_event,
           "sns.outbox.note.created",
           "note",
           & &1.note.id,
           fn %{note: note} ->
             %{note_id: note.id, account_id: note.account_id}
           end
         )
      |> SukhiFedi.Repo.transaction()
  """

  import Ecto.Query, only: [from: 2]

  alias SukhiFedi.AccountRepo
  alias SukhiFedi.Schema.OutboxEvent
  alias Ecto.Multi

  @doc """
  The rows after `cursor` (an outbox id, or `nil` for the start), oldest
  first, at most `limit` of them — for a reader that follows the outbox by
  id. Ids are UUIDv7, made monotonic, so their order is the order of writing.
  """
  @spec after_id(Ecto.UUID.t() | nil, pos_integer()) :: [OutboxEvent.t()]
  def after_id(nil, limit) when is_integer(limit) do
    AccountRepo.all(from(o in OutboxEvent, order_by: o.id, limit: ^limit))
  end

  def after_id(cursor, limit) when is_binary(cursor) and is_integer(limit) do
    AccountRepo.all(from(o in OutboxEvent, where: o.id > ^cursor, order_by: o.id, limit: ^limit))
  end

  @doc "How many rows the outbox has had (rows are never deleted)."
  @spec count() :: non_neg_integer()
  def count do
    AccountRepo.aggregate(OutboxEvent, :count)
  end

  @doc "How many rows are still `pending` (not yet handed to a dispatch job)."
  @spec pending_count() :: non_neg_integer()
  def pending_count do
    AccountRepo.one(from(e in OutboxEvent, where: e.status == "pending", select: count(e.id))) || 0
  end

  @doc """
  Enqueue a single event outside any existing transaction.
  Prefer `enqueue_multi/6` when writing a domain entity in the same step.
  """
  def enqueue(subject, aggregate_type, aggregate_id, payload, headers \\ %{})
      when is_binary(subject) and is_binary(aggregate_type) and
             is_map(payload) and is_map(headers) do
    %OutboxEvent{}
    |> OutboxEvent.changeset(%{
      subject: subject,
      aggregate_type: aggregate_type,
      aggregate_id: to_string(aggregate_id),
      payload: payload,
      headers: headers
    })
    |> AccountRepo.insert()
  end

  @doc """
  Append an outbox insert step to an existing `Ecto.Multi`, after the
  steps that write what the event is about.

  `aggregate_fn` and `payload_fn` each receive the accumulated changes
  map so they can pull values out of prior multi steps.
  """
  def enqueue_multi(multi, name, subject, aggregate_type, aggregate_fn, payload_fn)
      when is_binary(subject) and is_binary(aggregate_type) and
             is_function(aggregate_fn, 1) and is_function(payload_fn, 1) do
    Multi.run(multi, name, fn _repo, changes ->
      enqueue(subject, aggregate_type, aggregate_fn.(changes), payload_fn.(changes))
    end)
  end
end
