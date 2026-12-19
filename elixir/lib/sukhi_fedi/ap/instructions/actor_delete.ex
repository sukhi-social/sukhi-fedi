# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AP.Instructions.ActorDelete do
  @moduledoc """
  Inbound `Delete` of an actor: someone on another server closed their account there, and their
  server tells the servers that knew them (`Delete`, with the actor as its own `object`).

  Here that closes the account's copy and erases what it made, as Mastodon does: the row in
  PostgreSQL keeps its name and gets `deleted_at` with the personal columns blank, and the store
  erases every record the account owned (its notes, boosts, likes, follows, media), together
  with what refers to them (the likes, notifications and bookmarks of others on its notes) and
  to the account (others' follows of it). Erase cannot be undone.

  So it is not done on the activity's word. The inbox binds a signature to a host, not to an
  actor, and anyone on that host could sign a `Delete` naming someone else there. A job asks the
  actor's own server first and closes the account only when the server says the actor is gone
  (404, 410, or a `Tombstone`). An actor that is still served is left as it is.

  F13 of the sara review; ひなた chose to delete the posts too (2026-12-19).
  """

  require Logger

  import Ecto.Query, only: [from: 2]

  alias SukhiFedi.{AccountRepo, Accounts, Repo}
  alias SukhiFedi.AP.Instructions.Extract
  alias SukhiFedi.Cache.Ets
  alias SukhiFedi.Fedi.Fetcher
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Addons.Media

  @doc """
  Queue the check for a `Delete` whose object is its own actor, when that actor is an open
  remote account here. Anything else is left alone (`Mirror.maybe_handle_delete/1` takes the
  `Delete` of a note).
  """
  @spec maybe_handle(term()) :: :ok
  def maybe_handle(%{"type" => "Delete", "actor" => actor_uri, "object" => object})
      when is_binary(actor_uri) do
    with ^actor_uri <- Extract.extract_object_id(object),
         %Account{} <- open_remote(actor_uri) do
      enqueue(actor_uri)
    end

    :ok
  end

  def maybe_handle(_), do: :ok

  @doc "Queue `run/1` for `actor_uri`; repeated `Delete`s within an hour are one job."
  @spec enqueue(String.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(actor_uri) when is_binary(actor_uri) do
    %{"actor_uri" => actor_uri}
    |> __MODULE__.Worker.new(unique: [period: 3_600, keys: [:actor_uri]])
    |> then(&Oban.insert(SukhiFedi.Oban, &1))
  end

  @doc """
  Close the account at `actor_uri` if its server says it is gone. `gone?` answers that
  (`gone_at_origin?/1`, or a stand-in in tests). Returns `:closed`, `:still_there` (the server
  still serves the actor, or could not be asked), or `:not_ours` (no open remote account).
  """
  @spec run(String.t(), (String.t() -> boolean())) :: :closed | :still_there | :not_ours
  def run(actor_uri, gone? \\ &gone_at_origin?/1) when is_binary(actor_uri) do
    case open_remote(actor_uri) do
      %Account{} = account ->
        if gone?.(actor_uri), do: close(account), else: :still_there

      nil ->
        :not_ours
    end
  end

  @doc """
  True when the actor's own server says it is gone: `404`, `410`, or a `Tombstone`. Anything
  else, a network error included, is not taken as gone.
  """
  @spec gone_at_origin?(String.t()) :: boolean()
  def gone_at_origin?(actor_uri) do
    case Fetcher.fetch_document(actor_uri, sign_as()) do
      {:error, {:http_status, status}} when status in [404, 410] -> true
      {:ok, %{"document" => %{"type" => "Tombstone"}}} -> true
      _ -> false
    end
  end

  # An account here for another server's actor, not closed yet. Never one of ours.
  defp open_remote(actor_uri) do
    if Extract.own_host?(actor_uri) do
      nil
    else
      case Accounts.by_actor_uri(actor_uri) do
        %Account{domain: domain, deleted_at: nil} = account when is_binary(domain) -> account
        _ -> nil
      end
    end
  end

  defp close(%Account{id: id, actor_uri: actor_uri}) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    # The row first: once it is closed the account is not shown, even if the erase below has to
    # be run again.
    AccountRepo.update_all(from(a in Account, where: a.id == ^id),
      set: [
        deleted_at: now,
        summary: nil,
        summary_source: nil,
        fields: [],
        emojis: [],
        avatar_url: nil,
        banner_url: nil,
        avatar_decorations: [],
        location: nil,
        birthday: nil,
        aliases: []
      ]
    )

    Ets.delete(:actor_remote, actor_uri)

    case Repo.erase_account(id, delete_files: &Media.delete_files/1) do
      {:ok, _report} ->
        :closed

      {:error, reason} ->
        # The row is closed; the erase can be asked again (`enqueue/1`): each run finds less.
        Logger.warning("ActorDelete: erase of #{actor_uri} failed: #{inspect(reason)}")
        :closed
    end
  end

  # The fetch is signed when this server has a key (authorized-fetch peers answer 401 to an
  # unsigned GET, which would read as "still there").
  defp sign_as do
    case Accounts.signing_identity() do
      %{keyId: key_id, privateJwk: jwk} -> %{"keyId" => key_id, "privateJwk" => jwk}
      _ -> nil
    end
  end

  defmodule Worker do
    @moduledoc "Runs `ActorDelete.run/1` off the inbox request: it fetches, then erases."
    use Oban.Worker, queue: :maintenance, max_attempts: 3

    @impl Oban.Worker
    def perform(%Oban.Job{args: %{"actor_uri" => actor_uri}}) do
      SukhiFedi.AP.Instructions.ActorDelete.run(actor_uri)
      :ok
    end
  end
end
