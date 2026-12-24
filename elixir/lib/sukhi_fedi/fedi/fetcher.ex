# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Fedi.Fetcher do
  @moduledoc """
  Remote ActivityPub document fetch (`fedify.fetch.v1`), optionally
  HTTP-signed for Mastodon Secure Mode / Misskey auth-fetch peers.

  Every hop — including each redirect target — passes
  `SukhiShared.UrlGuard.safe?/1`, preserving the SSRF property the
  fedify document loader provided. Redirects are followed manually so
  the signature can be recomputed per hop (it covers
  `(request-target)`, which changes with the URL).

  Signing always uses draft-cavage; that is what the entire current
  fediverse accepts on GET. (fedify could double-knock RFC 9421 — no
  known peer requires it, so we don't carry that machinery.)
  """

  require Logger

  alias SukhiFedi.Cache.Ets
  alias SukhiShared.UrlGuard
  alias SukhiFedi.Fedi.HttpFetch
  alias SukhiShared.{HttpSignature, JWK, PeerCapabilities}

  @accept ~s(application/activity+json, application/ld+json; profile="https://www.w3.org/ns/activitystreams")
  @max_redirects 5
  @receive_timeout 15_000
  @cache_table :fedi_documents
  @cache_ttl_seconds 6 * 3600
  # A `:fresh` fetch of one document at most this often. A signature that
  # fails against the cached key asks for one (`Fedi.Verifier`), so without
  # this a sender could make us fetch a key document on every request just
  # by signing badly.
  @fresh_every_seconds 60
  # What a signature check reads of a document (`Verifier`, `Oip`,
  # `KeyBinding`): whose it is, and its keys. The rest of an actor's document
  # is profile, and this table holds one for every actor that wrote to us in
  # the last six hours.
  @key_members ~w(id type owner controller publicKey publicKeyPem publicKeyMultibase assertionMethod)

  @doc """
  Fetches an AP document. `sign_as` is `nil` or a
  `%{"keyId" => …, "privateJwk" => …}` map (the wire shape
  `Accounts.signing_identity/0` produces). Returns
  `{:ok, %{"document" => map}}` to match the Bun endpoint.
  """
  @spec fetch_document(String.t(), map() | nil) :: {:ok, map()} | {:error, term()}
  def fetch_document(uri, sign_as \\ nil) when is_binary(uri) do
    with {:ok, document} <- get_json(uri, signer(sign_as)) do
      {:ok, %{"document" => document}}
    end
  end

  @doc """
  The keys a document publishes, cached: signing-key lookups during inbound
  verification, where the same actor document is needed for every activity a
  peer delivers. The answer, hit or miss, holds only what `keys_of/1` leaves;
  for the actor itself, use `fetch_document/2`. `:fresh` bypasses the cache
  (the stale-key retry in `Fedi.Verifier`), at most once a minute per
  document: a second `:fresh` within the minute is served like a plain
  cached fetch.

  A redirect to another host is not followed: these documents say whose a
  key is, and an open redirect must not let another host say it.

  Unsigned by default; `sign_as` is the *receiving* account's signing
  identity (only known for a user-scoped inbox — shared inbox has none).
  A peer with authorized-fetch on can 401/403 even this key lookup, not
  only the activity's own actor fetch, so a plain fetch that gets turned
  away for lacking auth retries once, signed, when a signer is available.
  """
  @spec fetch_cached(String.t(), [:fresh], map() | nil) :: {:ok, map()} | {:error, term()}
  def fetch_cached(uri, opts \\ [], sign_as \\ nil) do
    if :fresh in opts and fresh_allowed?(uri) do
      refresh(uri, sign_as)
    else
      case Ets.get(@cache_table, uri) do
        {:ok, document} -> {:ok, document}
        :miss -> refresh(uri, sign_as)
      end
    end
  end

  # True the first time in a minute for `uri`, and marks it.
  defp fresh_allowed?(uri) do
    case Ets.get(@cache_table, {:fresh, uri}) do
      {:ok, _} ->
        false

      :miss ->
        Ets.put(@cache_table, {:fresh, uri}, true, @fresh_every_seconds)
        true
    end
  end

  defp refresh(uri, sign_as) do
    host = PeerCapabilities.host_of(uri)

    case get_json(uri, nil, @max_redirects, host) do
      {:error, {:http_status, status}} when status in [401, 403] and not is_nil(sign_as) ->
        with {:ok, document} <- get_json(uri, signer(sign_as), @max_redirects, host),
          do: keep(uri, document)

      {:ok, document} ->
        keep(uri, document)

      other ->
        other
    end
  end

  defp keep(uri, document) do
    keys = keys_of(document)
    Ets.put(@cache_table, uri, keys, @cache_ttl_seconds)
    {:ok, keys}
  end

  @doc false
  # Decoded strings are parts of the whole body: a part kept keeps the body
  # with it, so each is copied out.
  def keys_of(document) when is_map(document),
    do: document |> Map.take(@key_members) |> copy()

  def keys_of(document), do: document

  defp copy(s) when is_binary(s), do: :binary.copy(s)
  defp copy(l) when is_list(l), do: Enum.map(l, &copy/1)
  defp copy(m) when is_map(m), do: Map.new(m, fn {k, v} -> {copy(k), copy(v)} end)
  defp copy(other), do: other

  # ── HTTP ─────────────────────────────────────────────────────────────────

  defp signer(%{"keyId" => key_id, "privateJwk" => jwk}) when is_map(jwk) do
    case JWK.private_key(jwk) do
      {:ok, private_key} ->
        {private_key, key_id}

      {:error, _} ->
        # A broken local key should not make remote fetch impossible;
        # fall back to the unsigned reach we had before keys existed.
        Logger.warning("fedi.fetch: signing key JWK is invalid, fetching unsigned")
        nil
    end
  end

  defp signer(_), do: nil

  @doc """
  One signed GET that reports the status and headers instead of folding them
  into an error — for callers that act on `429`/`503` + `Retry-After` (Pull
  Federation). Same guard and signing as `fetch_document/2`; no redirects
  (the peer's endpoint is a fixed path, a redirect there is a misconfig).
  Returns `{:ok, %{status: integer, headers: map, body: binary}}`.
  """
  @spec get_raw(String.t(), map() | nil) :: {:ok, map()} | {:error, term()}
  def get_raw(url, sign_as \\ nil) when is_binary(url) do
    with :ok <- guard(url),
         {:ok, %{status: status, headers: headers, body: body}} <-
           request(url, signer(sign_as)) do
      {:ok, %{status: status, headers: headers, body: body}}
    end
  end

  # `only_host`: redirects may not leave this host (nil: any public host).
  defp get_json(url, signer, redirects_left \\ @max_redirects, only_host \\ nil)

  defp get_json(_url, _signer, 0, _only_host), do: {:error, :too_many_redirects}

  defp get_json(url, signer, redirects_left, only_host) do
    with :ok <- guard(url),
         {:ok, response} <- request(url, signer) do
      case response do
        %{status: status, headers: headers} when status in [301, 302, 303, 307, 308] ->
          case location(headers, url) do
            nil -> {:error, {:redirect_without_location, status}}
            next -> follow(next, signer, redirects_left - 1, only_host)
          end

        %{status: 200, body: body} when is_binary(body) ->
          HttpFetch.decode_json(body)

        %{status: status} ->
          {:error, {:http_status, status}}
      end
    end
  end

  defp follow(url, signer, redirects_left, only_host) do
    if is_nil(only_host) or PeerCapabilities.host_of(url) == only_host,
      do: get_json(url, signer, redirects_left, only_host),
      else: {:error, :redirect_off_host}
  end

  defp request(url, signer) do
    headers =
      case signer do
        nil -> %{"accept" => @accept}
        {private_key, key_id} -> HttpSignature.sign_get(url, private_key, key_id) |> Map.put("accept", @accept)
      end

    HttpFetch.capped_get(url, headers: headers, receive_timeout: @receive_timeout)
  end

  defp guard(url) do
    if UrlGuard.safe?(url), do: :ok, else: {:error, {:unsafe_url, url}}
  end

  defp location(headers, base) do
    case Map.get(headers, "location") do
      [value | _] -> base |> URI.merge(value) |> URI.to_string()
      value when is_binary(value) -> base |> URI.merge(value) |> URI.to_string()
      _ -> nil
    end
  end
end
