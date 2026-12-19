# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Federation.ActivityFetcher do
  @moduledoc """
  Fetch one activity back from its own origin, to check a copy that
  reached us some other way (a forwarded `Announce`, an archived one).

  The document is returned as served; what it proves is the caller's
  question (`AP.Instructions.Boosts.confirmed_by?/2`). The GET is signed
  like every other fetch (`FedifyClient.fetch/2`), and the address comes
  from remote data, so it passes `UrlGuard` first.
  """

  alias SukhiFedi.Federation.FedifyClient
  alias SukhiShared.UrlGuard

  @spec fetch(String.t()) :: {:ok, map()} | {:error, term()}
  def fetch(uri) when is_binary(uri) do
    if UrlGuard.safe?(uri) do
      case FedifyClient.fetch(uri, SukhiFedi.Accounts.signing_identity()) do
        {:ok, %{"document" => doc}} when is_map(doc) -> {:ok, doc}
        {:ok, other} -> {:error, {:unexpected_fetch_result, other}}
        {:error, _} = err -> err
      end
    else
      {:error, :unsafe_url}
    end
  end

  def fetch(_uri), do: {:error, :no_id}
end
