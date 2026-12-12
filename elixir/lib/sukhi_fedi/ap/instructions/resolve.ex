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
            # its name record may be missing (`Names.ensure/1` failed after the row was written)
            with {:ok, _} <- SukhiFedi.Names.ensure(a), do: {:ok, a}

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
    with username when is_binary(username) <- local_username(uri),
         %{id: id} <- SukhiFedi.Accounts.by_local_username(username) do
      id
    else
      _ -> nil
    end
  end

  @doc """
  Like `local_account_id_from_uri/1`, and also the id of a local account its owner closed: the
  Deletes such an account sends go out after it is closed.
  """
  def local_or_closed_account_id_from_uri(uri) when is_binary(uri) do
    with username when is_binary(username) <- local_username(uri) do
      case SukhiFedi.Accounts.by_local_username(username) do
        %{id: id} -> id
        nil -> SukhiFedi.Accounts.closed_local_id(username)
      end
    end
  end

  # The name in a local actor URI, or `nil` when the URI is not one of ours.
  defp local_username(uri) do
    if String.contains?(uri, SukhiFedi.Config.domain!()), do: Extract.actor_username(uri)
  end
end
