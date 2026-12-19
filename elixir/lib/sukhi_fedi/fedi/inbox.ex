# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Fedi.Inbox do
  @moduledoc """
  Turns a verified inbound activity into a small typed instruction
  (`fedify.inbox.v1`) — the classify step of the inbox's
  verify → classify → execute pipeline (CODE_STYLE §2).

  Follow gets the special shape: it needs an `Accept(Follow)` reply and
  the follower's inbox, which means resolving the remote actor (signed
  when we have a local keypair, for Secure-Mode peers). Every other
  known type passes through as `save`; the executor
  (`AP.Instructions`) works on the activity JSON as delivered.

  The Bun version round-tripped activities through fedify's vocab
  classes here. For Mastodon-family senders that round trip is the
  identity transform (they already deliver compacted AS JSON), so the
  port hands the raw activity straight to the instruction and keeps
  classification to the one field it needs: `type`.
  """

  alias SukhiFedi.Fedi.Fetcher

  # Follow and QuoteRequest stay out of this list because of their special
  # reply shapes (both resolve the requester's inbox here and hand back a
  # reply for the executor to deliver). The matching `Accept`/`Reject` of
  # *our* outbound QuoteRequest ride the generic `save` path (see
  # AP.Instructions.Quotes). The list itself is the dispatcher's table, so
  # a kind is passed through exactly when the executor has a row for it.
  @generic_kinds SukhiFedi.AP.Instructions.Route.kinds()

  @type fetch_fun :: (String.t(), map() | nil -> {:ok, map()} | {:error, term()})

  @doc """
  Handles a `fedify.inbox.v1` payload and returns the instruction map
  (`action: save | save_and_reply | ignore`) the executor expects.
  """
  @spec handle(map(), fetch_fun()) :: {:ok, map()} | {:error, term()}
  def handle(payload, fetch_fun \\ &Fetcher.fetch_document/2)

  def handle(%{"raw" => raw} = payload, fetch_fun) when is_map(raw) do
    case raw["type"] do
      "Follow" -> follow_instruction(raw, payload, fetch_fun)
      "QuoteRequest" -> quote_request_instruction(raw, payload, fetch_fun)
      kind when kind in @generic_kinds -> {:ok, %{"action" => "save", "object" => raw}}
      _ -> {:ok, %{"action" => "ignore"}}
    end
  end

  def handle(_payload, _fetch_fun), do: {:ok, %{"action" => "ignore"}}

  # The follower is waiting on the Accept — without it their
  # pending-follow state never resolves. Resolve their actor document
  # for the inbox URL, then hand back follow + reply + destination.
  defp follow_instruction(raw, payload, fetch_fun) do
    actor_uri = reference_uri(raw["actor"])
    followee_uri = reference_uri(raw["object"])

    with true <- is_binary(actor_uri) and is_binary(followee_uri),
         {:ok, %{"document" => actor}} <- fetch_fun.(actor_uri, payload["signAs"]),
         inbox when is_binary(inbox) <- actor["inbox"] do
      accept = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => accept_id(payload["selfDomain"] || URI.parse(followee_uri).host),
        "type" => "Accept",
        "actor" => followee_uri,
        "object" => %{
          "id" => raw["id"],
          "type" => "Follow",
          "actor" => actor_uri,
          "object" => followee_uri
        }
      }

      {:ok,
       %{
         "action" => "save_and_reply",
         "save" => %{"follow" => raw, "followeeUri" => followee_uri},
         "reply" => accept,
         "inbox" => inbox
       }}
    else
      # Missing ids or an unresolvable actor: same as the Bun handler,
      # ignore rather than fail the whole inbox POST.
      _ -> {:ok, %{"action" => "ignore"}}
    end
  end

  defp accept_id(domain) do
    "https://#{domain}/activities/accept/#{Ecto.UUID.generate()}"
  end

  # A remote actor wants to quote one of our notes (FEP-044f). Like
  # Follow, the requester is waiting on a reply — an `Accept` carrying a
  # `QuoteAuthorization`, or a `Reject`. Resolve their inbox here; the
  # decision (and minting the stamp, which needs the DB) is the
  # executor's job (`AP.Instructions.Quotes.handle_quote_request/2`).
  defp quote_request_instruction(raw, payload, fetch_fun) do
    actor_uri = reference_uri(raw["actor"])

    with true <- is_binary(actor_uri),
         {:ok, %{"document" => actor}} <- fetch_fun.(actor_uri, payload["signAs"]),
         inbox when is_binary(inbox) <- actor["inbox"] do
      {:ok,
       %{
         "action" => "quote_request",
         "quoteRequest" => raw,
         "inbox" => inbox
       }}
    else
      _ -> {:ok, %{"action" => "ignore"}}
    end
  end

  # AP object references arrive as a bare IRI or an embedded object.
  defp reference_uri(uri) when is_binary(uri) and uri != "", do: uri
  defp reference_uri(%{"id" => uri}) when is_binary(uri) and uri != "", do: uri
  defp reference_uri(_), do: nil
end
