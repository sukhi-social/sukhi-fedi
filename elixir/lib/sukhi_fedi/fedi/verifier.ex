# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Fedi.Verifier do
  @moduledoc """
  Inbound HTTP-signature verification (`fedify.verify.v1`).

  Resolves the signing key named by the `Signature` header's `keyId`
  (fetching the actor/key document), then delegates the cryptographic
  and policy checks to `SukhiShared.HttpSignature.verify/5`.

  On success the result names *who* signed — `keyId` and the key's
  `owner` — because the inbox controller binds the signer's host to the
  activity's claimed `actor` (`Instructions.trusted_inline_origin?/2`).
  Verifying bytes without that binding would let any server sign
  activities for anyone, which is exactly the hole the security audit
  closed.

  Key documents are cached; a signature that fails against a cached key
  is retried once against a freshly fetched copy, so key rotation on the
  remote side doesn't strand its followers (same behavior as fedify). The
  fresh copy is fetched at most once a minute per key
  (`Fetcher.fetch_cached/3`), so bad signatures cannot make us fetch a key
  document on every request.

  A request whose `keyId` names a suspended host never gets here:
  `Web.SignedRequest.verify/3` turns it away first.
  """

  alias SukhiFedi.Fedi.{Fetcher, KeyBinding, Ojak, OjakShadow}
  alias SukhiShared.{HttpSignature, JWK}

  @type fetch_fun :: (String.t(), [:fresh] -> {:ok, map()} | {:error, term()})

  @doc """
  Verifies a `fedify.verify.v1` payload. Returns the Bun-compatible
  result map: `%{"ok" => true, "keyId" => …, "owner" => …}` on success,
  `%{"ok" => false}` when the signature does not check out.
  """
  @spec verify(map(), fetch_fun() | nil) :: {:ok, map()} | {:error, term()}
  def verify(payload, fetch_fun \\ nil)

  def verify(%{"raw" => raw, "headers" => headers, "method" => method, "url" => url} = payload, fetch_fun) do
    headers = Map.new(headers, fn {name, value} -> {String.downcase(name), value} end)
    fetch_fun = fetch_fun || default_fetch_fun(payload["signAs"])

    with {:ok, key_id} <- HttpSignature.key_id(headers),
         {:ok, result} <- check(method, url, headers, raw, key_id, fetch_fun) do
      {:ok, result}
    else
      # No/odd signature header, unresolvable key, bad PEM, failed
      # verification — all the same answer for the controller: reject.
      _ -> {:ok, %{"ok" => false}}
    end
  end

  def verify(_payload, _fetch_fun), do: {:ok, %{"ok" => false}}

  # `signAs` is the receiving account's signing identity — present only for
  # a user-scoped inbox (`InboxController.sign_as_for/1`); nil for shared
  # inbox. `Fetcher.fetch_cached/3` only spends it when a plain fetch is
  # turned away for lacking auth, so this stays free for the common case.
  defp default_fetch_fun(sign_as), do: fn uri, opts -> Fetcher.fetch_cached(uri, opts, sign_as) end

  defp check(method, url, headers, raw, key_id, fetch_fun, retried? \\ false) do
    fetch_opts = if retried?, do: [:fresh], else: []

    with {:ok, document} <- fetch_fun.(key_id, fetch_opts),
         {:ok, pem, owner} <- find_public_key(document, key_id),
         {:ok, public_key} <- JWK.public_key_from_pem(pem) do
      result = HttpSignature.verify(method, url, headers, raw, public_key)

      # `result` is the answer; with OJAK_SHADOW=1 ojak is asked too, and a
      # disagreement is logged.
      OjakShadow.compare(:http_signature, result, fn ->
        Ojak.verify_http_signature(method, url, headers, raw, pem)
      end)

      case result do
        :ok ->
          listed? = &publishes?(&1, key_id, pem)

          case KeyBinding.confirm(key_id, owner, document, listed?, fetch_fun, fetch_opts) do
            :ok ->
              {:ok, %{"ok" => true, "keyId" => key_id, "owner" => owner}}

            # The owner's cached document may predate this key.
            {:error, _} when not retried? ->
              check(method, url, headers, raw, key_id, fetch_fun, true)

            error ->
              error
          end

        {:error, :bad_signature} when not retried? ->
          # The cached key may be stale (remote rotated it). One retry
          # against a fresh fetch before giving up.
          check(method, url, headers, raw, key_id, fetch_fun, true)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # The keys are compared, not their PEM text: line endings may differ.
  defp publishes?(document, key_id, pem) do
    key = JWK.public_key_from_pem(pem)

    document["publicKey"]
    |> List.wrap()
    |> Enum.any?(fn
      %{"id" => ^key_id, "publicKeyPem" => other} ->
        match?({:ok, _}, key) and JWK.public_key_from_pem(other) == key

      _ ->
        false
    end)
  end

  # The keyId document is either the actor (with a `publicKey` member,
  # single or list) or a standalone key document carrying
  # `publicKeyPem` directly.
  #
  # TODO(FEP-521a): fedify-family actors (hackers.pub, Hollo) also
  # publish `assertionMethod` Multikey entries (`publicKeyMultibase`,
  # RSA + Ed25519). We only read the legacy `publicKey` PEM, which every
  # current peer still ships; parse Multikey here the day one stops.
  defp find_public_key(%{"publicKey" => public_key} = document, key_id) do
    entries = List.wrap(public_key)

    entry =
      Enum.find(entries, fn entry -> is_map(entry) and entry["id"] == key_id end) ||
        match_single(entries)

    case entry do
      %{"publicKeyPem" => pem} = entry when is_binary(pem) ->
        {:ok, pem, entry["owner"] || entry["controller"] || document["id"]}

      _ ->
        {:error, :key_not_found}
    end
  end

  defp find_public_key(%{"publicKeyPem" => pem} = document, _key_id) when is_binary(pem) do
    {:ok, pem, document["owner"] || document["controller"] || document["id"]}
  end

  defp find_public_key(_document, _key_id), do: {:error, :key_not_found}

  # Some servers publish exactly one key without repeating its id in a
  # resolvable form; fedify accepts that, so do we.
  defp match_single([entry]) when is_map(entry), do: entry
  defp match_single(_), do: nil
end
