# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiDelivery.Outbox.Recipients do
  @moduledoc """
  Who an outbox event is for: resolving the acting local account, the
  followers' / author's / relays' inboxes, and the AP ids derived from them.
  Local actors use the `<actor_uri>/inbox` convention. Remote ones use the
  inbox kept on their `accounts` row: the gateway fetched that actor through
  its guarded fetch (`Fedi.HttpFetch`) when it first met them, so delivery
  never fetches an actor document itself.
  """

  import Ecto.Query, only: [from: 2]

  alias SukhiDelivery.{QueueRepo, Relays}
  alias SukhiDelivery.Schema.{Account, DeliveryReceipt}

  @doc false
  def local_actor_uri(%Account{username: u}) do
    domain = SukhiDelivery.Config.domain!()
    "https://#{domain}/users/#{u}"
  end

  @doc false
  def parse_id(id) do
    {:ok, id} = SukhiShared.Uuid.cast(id)
    id
  end

  # ── DB helpers ───────────────────────────────────────────────────────────

  # A genuinely-missing account (the lookup → nil) or an unparseable id is
  # structural → nil → :no_actor → ACK. But a transient DB error (it
  # raising on a dropped connection) must NOT be swallowed to nil: that maps a
  # retryable failure onto the permanent :no_actor path and silently drops the
  # outbound activity for an account that really exists. So we no longer
  # blanket-rescue — a DB exception bubbles to handle_event/2's try, which
  # returns :crashed (transient → backoff + retry, never an instant ACK).
  @doc false
  def actor_for(account_id) when is_binary(account_id) do
    case safe_account_id(account_id) do
      nil ->
        nil

      id ->
        case SukhiDelivery.Accounts.get(id) do
          nil ->
            nil

          %Account{username: u} ->
            domain = SukhiDelivery.Config.domain!()
            %{actor_uri: "https://#{domain}/users/#{u}", username: u}
        end
    end
  end

  defp safe_account_id(id) do
    case SukhiShared.Uuid.cast(id) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  @doc false
  def follower_uri_to_account(follower_uri) when is_binary(follower_uri) do
    domain = SukhiDelivery.Config.domain!()
    expected_prefix = "https://#{domain}/users/"

    if String.starts_with?(follower_uri, expected_prefix) do
      username = String.replace_prefix(follower_uri, expected_prefix, "")

      case SukhiDelivery.Accounts.by_local_username(username) do
        nil -> nil
        _ -> %{actor_uri: follower_uri, username: username}
      end
    else
      # Remote actor following us — they'd never be the source of an outbound activity.
      nil
    end
  end

  @doc false
  def followers_inboxes(actor_uri) do
    domain = SukhiDelivery.Config.domain!()
    expected_prefix = "https://#{domain}/users/"

    if String.starts_with?(actor_uri, expected_prefix) do
      username = String.replace_prefix(actor_uri, expected_prefix, "")

      case SukhiDelivery.Accounts.by_local_username(username) do
        nil ->
          []

        %Account{id: id} ->
          [id]
          |> SukhiDelivery.Store.followers()
          |> Enum.map(& &1.actor_uri)
          |> inboxes_for_actor_uris()
      end
    else
      []
    end
  end

  @doc false
  # The remote accounts this actor follows (or asked to). They never
  # received the owner's posts by follow, but they hold the Follow itself
  # — an account Delete has to reach them too, so they let it go.
  def followed_inboxes(actor_uri) when is_binary(actor_uri) do
    actor_uri
    |> SukhiDelivery.Store.following()
    |> SukhiDelivery.Accounts.by_ids()
    |> Enum.reject(&is_nil(&1.domain))
    |> Enum.map(fn a -> a |> followee_endpoints() |> elem(1) end)
    |> Enum.uniq()
  end

  # Where an activity about someone else's note goes: that note's author.
  #
  # The gateway names the author (`note_author_id`, the note's `account_id`)
  # and the account row already holds the real `actor_uri` / inbox — so ask
  # that, not the note's URL. Guessing from the URL is only a last resort for
  # events that carry no author (older queued ones): it only works for the
  # `<actor>/notes/<id>` and `<actor>/statuses/<id>` shapes, and gives nothing
  # for Misskey (`/notes/<id>`) or Pleroma (`/objects/<uuid>`).
  @doc false
  def note_author_inbox(note_ap_id, author_id) do
    case author_endpoints(author_id) do
      {_uri, inbox} -> [inbox]
      nil -> note_author_inbox(note_ap_id)
    end
  end

  @doc false
  def note_author_uri(note_ap_id, author_id) do
    case author_endpoints(author_id) do
      {uri, _inbox} -> [uri]
      nil -> note_author_uri(note_ap_id)
    end
  end

  # `{actor_uri, inbox}` of the account with this id, or nil when there is no
  # id / no such account. A DB error is not swallowed (see `actor_for/1`).
  defp author_endpoints(nil), do: nil

  defp author_endpoints(author_id) do
    case safe_account_id(author_id) do
      nil -> nil
      id -> author_endpoints_of(SukhiDelivery.Accounts.get(id))
    end
  end

  # Pure half of the above. A remote shadow row without an `actor_uri` says
  # nothing we can send to, so it falls back to the URL guess too.
  @doc false
  def author_endpoints_of(%Account{domain: nil} = a), do: followee_endpoints(a)

  def author_endpoints_of(%Account{actor_uri: uri} = a) when is_binary(uri),
    do: followee_endpoints(a)

  def author_endpoints_of(_), do: nil

  @doc false
  def note_author_inbox(note_ap_id) when is_binary(note_ap_id) do
    # Convention: a note URI is `<actor_uri>/notes/<id>` or similar; the
    # author's actor URI is the parent path. This works for our own
    # notes and for Mastodon-shaped URIs. Best-effort.
    case URI.parse(note_ap_id) do
      %URI{scheme: scheme, host: host, path: path}
      when is_binary(scheme) and is_binary(host) and is_binary(path) ->
        # Strip the trailing `/notes/<id>` or `/statuses/<id>`
        actor_path =
          path
          |> String.split("/")
          |> Enum.reverse()
          |> Enum.drop(2)
          |> Enum.reverse()
          |> Enum.join("/")

        if actor_path == "" do
          []
        else
          ["#{scheme}://#{host}#{actor_path}/inbox"]
        end

      _ ->
        []
    end
  end

  def note_author_inbox(_), do: []

  # The author's actor URI for a note URI (`<actor_uri>/notes/<id>`), used to
  # address a poll-vote ballot `to` the Question's author. Same convention as
  # note_author_inbox/1, minus the `/inbox` suffix. Returns [] when unparseable
  # so the ballot is still built (best-effort addressing).
  @doc false
  def note_author_uri(note_ap_id) when is_binary(note_ap_id) do
    case URI.parse(note_ap_id) do
      %URI{scheme: scheme, host: host, path: path}
      when is_binary(scheme) and is_binary(host) and is_binary(path) ->
        actor_path =
          path
          |> String.split("/")
          |> Enum.reverse()
          |> Enum.drop(2)
          |> Enum.reverse()
          |> Enum.join("/")

        if actor_path == "", do: [], else: ["#{scheme}://#{host}#{actor_path}"]

      _ ->
        []
    end
  end

  @doc false
  def inbox_for_actor_uri(actor_uri) when is_binary(actor_uri) do
    [actor_uri] |> inboxes_for_actor_uris() |> List.first()
  end

  def inbox_for_actor_uri(_), do: nil

  # The inbox of each of these actors, in order; one lookup for all of them.
  # A remote actor's inbox is the one on its `accounts` row (see the
  # moduledoc). A DB error is not swallowed (see `actor_for/1`).
  @doc false
  def inboxes_for_actor_uris(actor_uris) do
    uris = Enum.filter(actor_uris, &is_binary/1)
    rows = uris |> Enum.reject(&local_actor?/1) |> SukhiDelivery.Accounts.by_actor_uris()

    Enum.map(uris, fn uri ->
      if local_actor?(uri), do: "#{uri}/inbox", else: remote_inbox(rows[uri], uri)
    end)
  end

  # Pure half of the above: shared inbox first, then the personal one, then
  # the `<actor_uri>/inbox` convention (no row, or a row with neither).
  @doc false
  def remote_inbox(%Account{} = a, actor_uri),
    do: a.shared_inbox_url || a.inbox_url || "#{actor_uri}/inbox"

  def remote_inbox(nil, actor_uri), do: "#{actor_uri}/inbox"

  # Exact host match, not a substring — `our.domain.evil.com` and
  # `evil.com/our.domain/...` must NOT count as local.
  defp local_actor?(actor_uri) do
    case URI.parse(actor_uri) do
      %URI{host: host} when is_binary(host) ->
        String.downcase(host) == String.downcase(SukhiDelivery.Config.domain!())

      _ ->
        false
    end
  end

  # Local accounts (domain IS NULL) use the convention; remote shadow
  # accounts carry the actual `actor_uri` + `inbox_url` (or
  # `shared_inbox_url`) from the actor JSON.
  @doc false
  def followee_endpoints(%Account{domain: nil, username: u}) do
    domain = SukhiDelivery.Config.domain!()
    uri = "https://#{domain}/users/#{u}"
    {uri, "#{uri}/inbox"}
  end

  def followee_endpoints(%Account{actor_uri: uri} = a) when is_binary(uri) do
    inbox = a.shared_inbox_url || a.inbox_url || "#{uri}/inbox"
    {uri, inbox}
  end

  @doc false
  def relay_inboxes, do: Relays.get_active_inbox_urls()

  @doc """
  The inboxes an earlier activity reached, from `delivery_receipts`.

  An Update or a Delete has to reach whoever holds a copy, and the
  followers today are not all of them: the Create also went to the
  author of the note it answered, to the people it mentioned, to the
  group it was posted to, and to followers who have left since. The
  receipts name them all. A receipt that is pruned takes its inbox off
  this list, so the oldest notes reach fewer of them.
  """
  @spec delivered_inboxes(String.t() | nil) :: [String.t()]
  def delivered_inboxes(activity_id) when is_binary(activity_id) do
    QueueRepo.all(
      from(r in DeliveryReceipt,
        where: r.activity_id == ^activity_id and r.status == "delivered",
        distinct: true,
        select: r.inbox_url
      )
    )
  end

  def delivered_inboxes(_), do: []

  @doc false
  def note_ap_id(actor_uri, note_id) when is_binary(actor_uri) and not is_nil(note_id) do
    "#{actor_uri}/notes/#{note_id}"
  end

  def note_ap_id(_, _), do: nil
end
