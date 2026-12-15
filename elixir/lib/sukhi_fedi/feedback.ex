# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Feedback do
  @moduledoc """
  The feedback inbox (docs/FEEDBACK.md).

  Writing is open (anonymous allowed); reading is the operator's, gated
  one layer up by `SukhiApi.AdminAuth` + the `admin:*` scope, the same
  way `Announcements` trusts its caller. Validation lives in
  `Views.Feedback.submit_changeset/2` and nowhere else; the rate limit
  lives at the gateway route.
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  import Ecto.Query

  alias SukhiFedi.Coercion
  alias SukhiFedi.Repo
  alias SukhiFedi.Views.Feedback, as: Item

  @doc "Store one item. `account_id` is the verified sender, or `nil`."
  @spec submit(map(), String.t() | nil) :: {:ok, Item.t()} | {:error, Ecto.Changeset.t()}
  def submit(attrs, account_id) when is_map(attrs) do
    attrs |> Item.submit_changeset(account_id) |> Repo.insert()
  end

  @doc """
  A page, newest first, with the total. `handled`: `true`, `false`, or
  `nil` for both.
  """
  @spec list(%{offset: non_neg_integer(), limit: pos_integer()}, boolean() | nil) ::
          {[Item.t()], non_neg_integer()}
  def list(%{offset: offset, limit: limit}, handled \\ nil) do
    base = filter(Item, handled)

    items = Repo.all(from f in base, order_by: [desc: f.id], offset: ^offset, limit: ^limit)

    {items, Repo.aggregate(base, :count, :id)}
  end

  @doc "Feedback no admin has marked handled, as a query (`SukhiFedi.Today`)."
  @spec unhandled_query() :: Ecto.Query.t()
  def unhandled_query, do: filter(Item, false)

  defp filter(q, nil), do: q
  defp filter(q, true), do: from(f in q, where: not is_nil(f.handled_at))
  defp filter(q, false), do: from(f in q, where: is_nil(f.handled_at))

  @doc "Mark one item handled by `admin_id`. Idempotent."
  @spec mark_handled(String.t(), String.t()) ::
          {:ok, Item.t()} | {:error, :not_found}
  def mark_handled(id, admin_id) when is_uuid(admin_id) do
    case Coercion.parse_uuid(id) do
      nil -> {:error, :not_found}
      uuid -> Item |> Repo.get(uuid) |> do_mark(admin_id)
    end
  end

  defp do_mark(nil, _admin_id), do: {:error, :not_found}
  defp do_mark(%Item{handled_at: %DateTime{}} = item, _admin_id), do: {:ok, item}

  defp do_mark(%Item{} = item, admin_id) do
    item |> Item.handled_changeset(admin_id) |> Repo.update()
  end

  @doc """
  Retention: delete *handled* items handled before `cutoff`. Unhandled
  items are never purged. Operator-invoked (not scheduled); returns the
  number deleted.
  """
  @spec purge_handled_before(DateTime.t()) :: non_neg_integer()
  def purge_handled_before(%DateTime{} = cutoff) do
    {n, _} = Repo.delete_all(from f in Item, where: f.handled_at < ^cutoff)
    n
  end
end
