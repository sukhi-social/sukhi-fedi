# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Upsert do
  @moduledoc """
  Write a record unless one with the same unique fields is already there; the one place that
  does it.

  `Repo.insert(…, on_conflict: …)` cannot: a view's changeset gives the record its id, and
  ecto_hosi's `on_conflict` acts only on the record that has that id, so a conflict with another
  record raises. Here the record is looked up first, by `by` (a unique key of its view; a nil
  value matches an absent fact), and then written or left.

  * `{:ok, record}` — written now, or `{:replace, fields}` copied those fields onto the one there,
    or `{:renew, fields}` did the same — unless the record there carries another AP id, when it
    is removed and this one written in its place, in one atomic write

  * `{:exists, record}` — `:nothing`, and one was there; or `:renew`, and this one is older than
    the one there (the caller says what that means)
  * `{:error, changeset}` — the changeset was not valid (nothing is looked up or written: a
    record already there is not replaced by input that would not have been accepted), or the
    insert failed

  Two writers at once: the later insert fails its unique constraint, and the record the earlier
  one wrote is looked up and handled the same way.
  """

  import Ecto.Query

  alias Ecto.Changeset
  alias Ecto.Multi
  alias SukhiFedi.Repo

  @doc """
  Write `changeset` unless a record with the same `by` fields is there; `on_found` says what to
  do with that one.

  `{:renew, fields}` (or `{:renew, fields, newer_by: field}`) is for a record that keeps the id
  of the activity that stated it (a Follow, an Announce), so an `Undo` names the one it takes
  back. Its view has `superseded_ap_ids`. A newer activity stating the same fact takes the record
  over, id and all. An AP id is final on its record (ecto_hosi's limit), so a different one
  cannot be copied over: the record is removed and written anew in one atomic write, and a
  failed write leaves the old one standing. The new record lists the ids it replaced, so one of
  them delivered again (a server's retry) is older, not newer, and changes nothing; so is one
  whose `newer_by` time is earlier than the record's. A changeset with no id copies the other
  fields and leaves the id there as it is.
  """
  @spec put(
          Changeset.t(),
          [atom()],
          :nothing | {:replace | :renew, [atom()]} | {:renew, [atom()], keyword()}
        ) ::
          {:ok, struct()} | {:exists, struct()} | {:error, Changeset.t()}
  def put(changeset, by, on_found)

  def put(%Changeset{valid?: false} = changeset, by, _on_found) when is_list(by),
    do: {:error, changeset}

  def put(%Changeset{} = changeset, by, on_found) when is_list(by) do
    case find(changeset, by) do
      nil ->
        case Repo.insert(changeset) do
          {:error, %Changeset{} = failed} = error ->
            case unique_error?(failed) && find(changeset, by) do
              found when is_struct(found) -> on_found(found, changeset, on_found)
              _ -> error
            end

          written ->
            written
        end

      found ->
        on_found(found, changeset, on_found)
    end
  end

  @doc "For a caller to whom a record already there is as good as one just written."
  @spec ok({:ok | :exists, struct()} | {:error, Changeset.t()}) ::
          {:ok, struct()} | {:error, Changeset.t()}
  def ok({:exists, record}), do: {:ok, record}
  def ok(result), do: result

  defp on_found(found, _changeset, :nothing), do: {:exists, found}

  defp on_found(found, changeset, {:replace, fields}) do
    changes = Map.new(fields, &{&1, Changeset.get_field(changeset, &1)})
    found |> Changeset.change(changes) |> Repo.update()
  end

  defp on_found(found, changeset, {:renew, fields}),
    do: on_found(found, changeset, {:renew, fields, []})

  defp on_found(found, changeset, {:renew, fields, opts}) do
    id = Changeset.get_field(changeset, :ap_id)
    replaced = found.superseded_ap_ids || []

    cond do
      is_nil(id) or id == found.ap_id ->
        on_found(found, changeset, {:replace, List.delete(fields, :ap_id)})

      id in replaced or earlier?(changeset, found, opts[:newer_by]) ->
        {:exists, found}

      true ->
        take_over(found, changeset, replaced)
    end
  end

  # How many replaced ids a record keeps: a retry comes back within days, not after dozens of
  # newer activities.
  @superseded_kept 16

  defp take_over(found, changeset, replaced) do
    replaced =
      [found.ap_id | replaced]
      |> Enum.reject(&is_nil/1)
      |> Enum.take(@superseded_kept)

    Multi.new()
    |> Multi.delete(:found, found)
    |> Multi.insert(:renewed, Changeset.put_change(changeset, :superseded_ap_ids, replaced))
    |> Repo.transaction()
    |> case do
      {:ok, %{renewed: record}} -> {:ok, record}
      {:error, :renewed, %Changeset{} = failed, _} -> {:error, failed}
      {:error, _step, _reason, _} ->
        {:error, Changeset.add_error(changeset, :ap_id, "was not renewed")}
    end
  end

  defp earlier?(_changeset, _found, nil), do: false

  defp earlier?(changeset, found, field) do
    case {Changeset.get_field(changeset, field), Map.get(found, field)} do
      {%DateTime{} = new, %DateTime{} = old} -> DateTime.compare(new, old) == :lt
      _ -> false
    end
  end

  defp find(%Changeset{data: %schema{}} = changeset, by) do
    by
    |> Enum.reduce(from(r in schema), fn key, query ->
      case Changeset.get_field(changeset, key) do
        nil -> where(query, [r], is_nil(field(r, ^key)))
        value -> where(query, [r], field(r, ^key) == ^value)
      end
    end)
    |> limit(1)
    |> Repo.one()
  end

  defp unique_error?(%Changeset{errors: errors}),
    do: Enum.any?(errors, fn {_, {_, opts}} -> opts[:constraint] == :unique end)
end
