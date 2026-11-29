# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiDelivery.PullFederation.Fallback do
  @moduledoc """
  The safety net under notification: when a host will not take (or no longer
  understands) our notifications, push it everything it has not been told
  about, through the ordinary `Delivery.Worker` path, and mark the backlog
  handled. After this a host is exactly where it would have been had it
  never been pulled from.

  Idempotent: `delivery_receipts` makes a repeated push of the same
  `(activity, inbox)` a no-op.
  """

  alias SukhiDelivery.Schema.{PullLog, PullPeer}
  import Ecto.Query

  alias SukhiDelivery.Accounts
  alias SukhiDelivery.Delivery.Worker
  alias SukhiDelivery.Outbox.Recipients
  alias SukhiDelivery.PullFederation.Peers
  alias SukhiDelivery.Repo
  alias SukhiShared.{PeerCapabilities, PullStats}

  @spec push(String.t()) :: non_neg_integer()
  def push(host) do
    through =
      Repo.one(from(p in PullPeer, where: p.host == ^host, select: p.notified_through)) || 0

    domain = SukhiDelivery.Config.domain!()

    entries =
      from(l in PullLog,
        where: l.id > ^through,
        order_by: l.id,
        select: %{id: l.id, activity_id: l.activity_id, body: l.body, account_id: l.account_id}
      )
      |> Repo.all()

    usernames = Accounts.usernames(Enum.map(entries, & &1.account_id))

    rows =
      for e <- entries,
          username <- List.wrap(usernames[e.account_id]),
          do: Map.put(e, :username, username)

    jobs =
      rows
      |> Enum.group_by(& &1.username)
      |> Enum.flat_map(fn {username, entries} ->
        actor_uri = "https://#{domain}/users/#{username}"

        inboxes =
          actor_uri
          |> Recipients.followers_inboxes()
          |> Enum.filter(&(PeerCapabilities.host_of(&1) == String.downcase(host)))
          |> Enum.uniq()

        for e <- entries, inbox <- inboxes do
          Worker.new(%{
            raw_json: e.body,
            actor_uri: actor_uri,
            activity_id: e.activity_id,
            inbox_url: inbox
          })
        end
      end)

    SukhiDelivery.Queue.insert_all(jobs)

    if rows != [] do
      through = rows |> Enum.map(& &1.id) |> Enum.max()

      Peers.advance(host, through)
    end

    PullStats.bump("push_fallback", n: length(jobs), host: host)
    length(jobs)
  end
end
