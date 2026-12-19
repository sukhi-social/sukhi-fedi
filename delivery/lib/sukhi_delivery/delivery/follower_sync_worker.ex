# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiDelivery.Delivery.FollowerSyncWorker do
  @moduledoc """
  FEP-8fcf: Background Oban worker that fetches a remote actor's followers
  collection and reconciles local follow records.
  """

  use Oban.Worker, queue: :federation, max_attempts: 3

  alias SukhiDelivery.Delivery.FollowersSync

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"actor_uri" => actor_uri, "collection_url" => collection_url}}) do
    case fetch_collection(collection_url) do
      {:ok, items} ->
        FollowersSync.reconcile(actor_uri, items)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The URL comes from the sender's header: public hosts only, and no
  # redirect (it would lead somewhere neither check has seen).
  defp fetch_collection(url) do
    if SukhiShared.UrlGuard.safe?(url),
      do: get_collection(url),
      else: {:error, "blocked egress host"}
  end

  defp get_collection(url) do
    case Req.get(url,
           redirect: false,
           headers: [{"accept", "application/activity+json, application/ld+json"}],
           receive_timeout: 10_000
         ) do
      {:ok, %{status: 200, body: body}} when is_map(body) ->
        # Only an inline item list is authoritative. A paginated collection
        # (items under `first`/`next`) inlines nothing; coercing that to [] would
        # make reconcile wipe every local follow edge to this remote. So a
        # non-inline body becomes a transient error → Oban retries, no reconcile.
        FollowersSync.items_from_body(body)

      {:ok, %{status: status}} ->
        {:error, "unexpected status #{status}"}

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end
end
