# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Names do
  @moduledoc """
  An account's name record in the store (`Views.Actor`), under the account's PostgreSQL id. The
  records an account makes point at it, and the store refuses them while it is missing, so every
  road that makes an account comes through `ensure/1` right after the row is written.

  The two writes are in two databases. `ensure/1` can be run again at any time: a remote actor
  gets a missing record at its next fetch.
  """

  alias SukhiFedi.AP.ActorJson
  alias SukhiFedi.Repo
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.Actor

  @doc """
  Make `account`'s name record, or bring its `kind` up to date. A closed account's name record
  is a tombstone, left as it is: `{:ok, nil}`.
  """
  @spec ensure(Account.t()) :: {:ok, Actor.t() | nil} | {:error, Ecto.Changeset.t()}
  def ensure(%Account{deleted_at: %DateTime{}}), do: {:ok, nil}

  def ensure(%Account{id: id} = account) do
    kind = kind(account)

    case Repo.get(Actor, id) do
      nil -> insert(account, kind)
      %Actor{kind: ^kind} = name -> {:ok, name}
      %Actor{} = name -> name |> Ecto.Changeset.change(kind: kind) |> Repo.update()
    end
  end

  @doc false
  # Two resolutions can both find the record missing: the one that writes second meets the taken id
  # (the store raises it, it is not a changeset error), and the record is there for it to hand back.
  def insert(account, kind) do
    %Actor{}
    |> Actor.changeset(%{
      id: account.id,
      ap_id: ap_id(account),
      username: account.username,
      domain: account.domain,
      kind: kind
    })
    |> Repo.insert()
    |> case do
      {:ok, name} ->
        {:ok, name}

      # Someone else may have written it just now.
      {:error, changeset} ->
        case Repo.get(Actor, account.id) do
          nil -> {:error, changeset}
          name -> {:ok, name}
        end
    end
  rescue
    error in Ecto.Hosi.Error ->
      case error.reason == :id_taken and Repo.get(Actor, account.id) do
        %Actor{} = name -> {:ok, name}
        _ -> reraise error, __STACKTRACE__
      end
  end

  defp ap_id(%Account{domain: nil} = account), do: ActorJson.actor_uri(account)
  defp ap_id(%Account{actor_uri: uri}), do: uri

  # The store knows four kinds. A remote actor of another type is read as a person.
  defp kind(%Account{domain: nil, is_bot: true}), do: "Service"
  defp kind(%Account{actor_type: type}) when type in ["Service", "Group", "Application"], do: type
  defp kind(_), do: "Person"
end
