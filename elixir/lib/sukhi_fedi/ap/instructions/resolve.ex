# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AP.Instructions.Resolve do
  @moduledoc """
  Resolving inbound AP references to local rows: actors (with shadow
  ingest on first contact) and target notes.
  """

  alias SukhiFedi.Accounts
  alias SukhiFedi.AP.Instructions.Extract
  alias SukhiFedi.Repo
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.Note

  @doc """
  Look up an existing shadow Account by actor_uri, otherwise fetch +
  upsert via the federation client. Local actor URIs (host == ours)
  are matched by username.
  """
  def resolve_or_ingest_actor(actor_uri) do
    domain = SukhiFedi.Config.domain!()

    cond do
      String.contains?(actor_uri, domain) ->
        username =
          Extract.actor_username(actor_uri)

        case SukhiFedi.Accounts.by_local_username(username) do
          %Account{} = a -> {:ok, a}
          nil -> {:error, :no_local_actor}
        end

      true ->
        case Accounts.by_actor_uri(actor_uri) do
          %Account{} = a ->
            {:ok, a}

          nil ->
            with {:ok, json} <- SukhiFedi.Federation.ActorFetcher.fetch(actor_uri),
                 {:ok, %Account{} = a} <-
                   SukhiFedi.Federation.RemoteAccounts.upsert_from_actor_json(json, actor_uri) do
              {:ok, a}
            else
              _ -> {:error, :ingest_failed}
            end
        end
    end
  end

  @doc """
  Resolve the Note an inbound activity targets, by its AP id. Every note
  keeps one, ours (`…/users/<name>/notes/<id>`) and mirrored ones alike.
  """
  def resolve_target_note(object) do
    case Extract.extract_object_id(object) do
      uri when is_binary(uri) -> Repo.get_by(Note, ap_id: uri)
      _ -> nil
    end
  end

  def local_account_id_from_uri(uri) when is_binary(uri) do
    domain = SukhiFedi.Config.domain!()

    if String.contains?(uri, domain) do
      username = Extract.actor_username(uri)

      case SukhiFedi.Accounts.by_local_username(username) do
        nil -> nil
        account -> account.id
      end
    end
  end
end
