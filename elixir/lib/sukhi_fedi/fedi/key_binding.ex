# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Fedi.KeyBinding do
  @moduledoc """
  May this key speak for that owner? A key document says who owns its key
  (`owner` / `controller`), and whoever serves the document writes that
  line. It is a claim, checked here and nowhere else; the HTTP signature
  (`Fedi.Verifier`) and the object proof (`Fedi.Oip`) both ask.

    * The key and its owner are on one host.
    * The owner publishes the key: either the document we fetched *is* the
      owner's (the keyId is the owner's address plus a fragment), or the
      owner's own document lists this key. A shared host alone is not
      enough, since a person there may be able to upload a JSON file.
  """

  alias SukhiShared.PeerCapabilities

  @doc """
  `listed?` says whether an actor document publishes this key.
  `fetch_opts` is passed on to `fetch_fun` (`[:fresh]` on a retry).
  """
  @spec confirm(String.t(), term(), map(), (map() -> boolean()), function(), [:fresh]) ::
          :ok | {:error, :key_not_owners}
  def confirm(key_id, owner, key_document, listed?, fetch_fun, fetch_opts)
      when is_binary(key_id) and is_binary(owner) do
    host = PeerCapabilities.host_of(key_id)

    cond do
      is_nil(host) or host != PeerCapabilities.host_of(owner) ->
        {:error, :key_not_owners}

      without_fragment(key_id) == owner and key_document["id"] == owner ->
        :ok

      true ->
        case fetch_fun.(owner, fetch_opts) do
          {:ok, %{"id" => ^owner} = document} ->
            if listed?.(document), do: :ok, else: {:error, :key_not_owners}

          _ ->
            {:error, :key_not_owners}
        end
    end
  end

  def confirm(_key_id, _owner, _key_document, _listed?, _fetch_fun, _fetch_opts),
    do: {:error, :key_not_owners}

  defp without_fragment(uri), do: uri |> String.split("#", parts: 2) |> hd()
end
