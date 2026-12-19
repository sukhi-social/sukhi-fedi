# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AP.Instructions.ActorUpdate do
  @moduledoc """
  Inbound `Update(Person)` (and Service / Application / Group /
  Organization): a remote actor changed its profile — avatar, header,
  name, bio, fields. We already hold a shadow `accounts` row for them,
  and nothing else would ever refresh it.

  The embedded body is only a *signal*. The sender's own server vouched
  for it (`Instructions.execute/3` has already matched the HTTP-signature
  host to the activity's `actor`), but we do not ingest it: we drop the
  cached actor document, fetch it again from its origin, and run that
  through `RemoteAccounts.upsert_from_actor_json/2` — the one place that
  checks the id's host and decides what may overwrite what.

  Acted on only when:

    * `object.id` is exactly the activity's `actor` (an actor may update
      only itself);
    * the actor is not on our own host;
    * we already have a remote row for it. An actor we have never met is
      ignored — it is ingested on first contact (follow, mention, …).

  The `Update` is the only signal that the row went stale, and it comes
  once. So when the re-fetch fails (origin down, timeout, Bun not
  answering) the actor is handed to `Federation.ActorRefreshWorker`, which
  tries again later. Otherwise the old inbox, avatar and keys would stay
  until a manual `Maintenance.RefetchActors` run.
  """

  import Ecto.Query

  alias SukhiFedi.AP.Instructions.Extract
  alias SukhiFedi.Federation.{ActorFetcher, ActorRefreshWorker, RemoteAccounts}
  alias SukhiFedi.AccountRepo
  alias SukhiFedi.Schema.Account

  @actor_types ["Person", "Service", "Application", "Group", "Organization"]

  @doc """
  `fetch` is the re-fetch step (defaults to `ActorFetcher.refresh/1`) and
  `retry` what happens to an actor whose re-fetch failed (defaults to
  `ActorRefreshWorker.enqueue/1`); parameters so tests need no network.
  """
  @spec maybe_handle(
          map(),
          (String.t() -> {:ok, map()} | {:error, term()}),
          (String.t() -> term())
        ) :: :ok
  def maybe_handle(activity, fetch \\ &ActorFetcher.refresh/1, retry \\ &ActorRefreshWorker.enqueue/1)

  def maybe_handle(
        %{"type" => "Update", "actor" => actor_uri, "object" => %{"type" => type, "id" => actor_uri}},
        fetch,
        retry
      )
      when is_binary(actor_uri) and type in @actor_types do
    case refresh_known(actor_uri, fetch) do
      :ok ->
        :ok

      {:error, _reason} ->
        # Whether the retry could be queued does not change what we answer
        # the sender: the activity itself was fine.
        _ = retry.(actor_uri)
        :ok
    end
  end

  def maybe_handle(_, _, _), do: :ok

  @doc """
  Fetch a known remote actor's document again and store what it says.

  `:ok` when there is nothing to do (our own host, no remote row) or the
  document was read; whether `RemoteAccounts` took it is its own decision
  and is not retried. `{:error, reason}` only when the fetch itself failed
  — the one outcome worth trying again. The same checks run here for
  `maybe_handle/3` and for every retry, so a row deleted in between is
  not brought back.
  """
  @spec refresh_known(String.t(), (String.t() -> {:ok, map()} | {:error, term()})) ::
          :ok | {:error, term()}
  def refresh_known(actor_uri, fetch \\ &ActorFetcher.refresh/1) when is_binary(actor_uri) do
    with false <- Extract.own_host?(actor_uri),
         true <- remote_row?(actor_uri),
         {:ok, json} <- fetch.(actor_uri) do
      # A document RemoteAccounts refuses (another host's id, no inbox …)
      # will not change on a second read: nothing to retry.
      _ = RemoteAccounts.upsert_from_actor_json(json, actor_uri)
      :ok
    else
      # our own host
      true -> :ok
      # no remote row: an actor we never met is not created here
      false -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp remote_row?(actor_uri) do
    AccountRepo.exists?(from(a in Account, where: a.actor_uri == ^actor_uri and not is_nil(a.domain)))
  end
end
