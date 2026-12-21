# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AP.Instructions.Follows do
  @moduledoc """
  Inbound follow traffic: recording an auto-accepted `Follow` (with the
  Accept delivery, actor-cache nudge and recent-post backfill) once the
  follower's actor is resolved, flipping
  our outbound follows on `Accept(Follow)`, relay accepts, and
  `Undo(Follow)`.
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  import Ecto.Query

  alias SukhiFedi.Accounts
  alias SukhiFedi.AP.{ActorJson, FollowAcceptWorker}
  alias SukhiFedi.AP.Instructions.{Extract, Resolve, UndoMatch}
  alias SukhiFedi.{Notifications, Outbox, RelationGate, Relays, Repo}
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.{Follow, FollowRequest, Note}

  # How many recent public posts to replay to a brand-new follower so
  # their timeline isn't blank until our next outbound post.
  @backfill_limit 20

  # Delivery runs on a separate BEAM node with its own Oban supervisor
  # polling the :delivery queue. We reach its worker via the fully-
  # qualified worker string so the gateway has no compile-time dependency
  # on the delivery app.
  @delivery_worker "SukhiDelivery.Delivery.Worker"
  @delivery_queue "delivery"

  @doc """
  The `save_and_reply` body: persist the accepted follow, notify the
  followee, deliver the prepared Accept, and warm the new follower up
  (actor-cache nudge + recent-post backfill).

  Whether to accept, hold or refuse is `SukhiFedi.RelationGate`'s to say,
  the same place a local follow asks.

  A follow is saved only with its follower's account. When the actor cannot
  be resolved now, nothing is saved or answered, and
  `SukhiFedi.AP.FollowAcceptWorker` tries again later.
  """
  def handle_accepted_follow(save_data, reply, inbox_url) do
    followee = local_followee(save_data)

    with {:error, _} <- answer(gate(save_data, followee), save_data, reply, inbox_url, followee) do
      retry_later(save_data, reply, inbox_url, followee)
    end
  end

  # What `SukhiFedi.RelationGate` decided, done. Refused ⇒ a Reject goes back
  # and nothing is kept. Pending (a locked account) ⇒ the Follow waits in the
  # request queue for the owner; the prepared Accept is NOT sent, it goes out
  # (rebuilt) only once the owner authorizes.
  defp answer(:refuse, save_data, _reply, inbox_url, followee),
    do: refuse_follow(save_data, inbox_url, followee)

  defp answer(:pending, save_data, _reply, _inbox_url, followee) do
    save_data
    |> hold_pending_request(followee)
    |> recheck_gate(save_data, followee)
  end

  defp answer(:accept, save_data, reply, inbox_url, followee) do
    save_data
    |> accept_follow(reply, inbox_url, followee)
    |> recheck_gate(save_data, followee)
  end

  # The gate read the block state before the row was written. A block that
  # committed in between ran `Social.sever/2` before the row existed, and
  # found nothing to cut. Asking once more after the write closes that gap:
  # `Moderation.block/2` writes then severs, we write then ask, so whichever
  # commits last sees the other. The follower now has a row (the write
  # resolved it); without one there was nothing to keep.
  defp recheck_gate(:ok, save_data, %Account{} = followee) do
    with uri when is_binary(uri) <- follower_uri(save_data),
         %Account{} = follower <- Accounts.by_actor_uri(uri),
         :refuse <- RelationGate.follow(follower, followee, invited?(save_data, followee)) do
      SukhiFedi.Social.sever(follower.id, followee.id)
    end

    :ok
  end

  defp recheck_gate(result, _save_data, _followee), do: result

  # A Follow aimed at no account of ours (a board, or an account gone) has
  # nothing for the gate to weigh; the old path handles it as before.
  defp gate(_save_data, nil), do: :accept

  defp gate(save_data, %Account{} = followee) do
    follower =
      case follower_uri(save_data) do
        uri when is_binary(uri) ->
          # An actor we have no row for cannot be blocked (a block names a
          # row); its host still answers to domain blocks.
          Accounts.by_actor_uri(uri) || %{id: nil, domain: URI.parse(uri).host}

        _ ->
          %{id: nil, domain: nil}
      end

    RelationGate.follow(follower, followee, invited?(save_data, followee))
  end

  defp refuse_follow(save_data, inbox_url, %Account{username: username}) do
    deliver_follow_reply("Reject", ActorJson.actor_uri(username), save_data["follow"], inbox_url)
    :ok
  end

  @doc """
  The retry of `handle_accepted_follow/3`: the same steps, with
  `{:error, :ingest_failed}` while the follower still cannot be resolved.
  A followee account closed in the meantime accepts nothing.
  """
  def retry_accepted_follow(save_data, reply, inbox_url) do
    followee = local_followee(save_data)

    if is_nil(followee),
      do: :ok,
      else: answer(gate(save_data, followee), save_data, reply, inbox_url, followee)
  end

  defp retry_later(save_data, reply, inbox_url, %Account{id: followee_id}) do
    %{
      follower_uri: follower_uri(save_data),
      followee_id: followee_id,
      save_data: save_data,
      reply: reply,
      inbox_url: inbox_url
    }
    |> FollowAcceptWorker.new()
    |> then(&Oban.insert!(SukhiFedi.Oban, &1))

    :ok
  end

  defp follower_uri(%{"follow" => %{"actor" => actor}}), do: Extract.extract_uri(actor)
  defp follower_uri(_), do: nil

  # FEP-bebd: a Follow carrying a valid invite (the code as its
  # `instrument`) skips the waiting room even when the account is locked.
  defp invited?(save_data, %Account{id: followee_id}) do
    instrument = get_in(save_data, ["follow", "instrument"])
    SukhiFedi.FollowInvites.invited?(followee_id, instrument)
  end

  defp accept_follow(save_data, reply, inbox_url, followee) do
    # 板宛ての Follow は accounts に相手が居ない ── そのままだと Accept
    # だけ返って、誰が追ってきたか残らない（実際にそうだった）。
    if maybe_deco_follow(save_data, inbox_url) == :deco do
      deliver_accept(reply, inbox_url, save_data["followeeUri"])
      :ok
    else
      with :ok <- record_follow(followee, follower_uri(save_data), follow_id(save_data)) do
        deliver_accept(reply, inbox_url, save_data["followeeUri"])
        account_follow_extras(save_data["followeeUri"], inbox_url)
        :ok
      end
    end
  end

  # The follower first, then the row and the followee's notification. With no
  # local followee or no follower there is nothing to record. The row keeps
  # the Follow's own id, so an `Undo` of an older Follow cannot remove it
  # (`UndoMatch`); a newer Follow moves the row to its id, and an older one
  # sent again leaves it (`Views.Upsert`'s `:renew`).
  defp record_follow(%Account{id: followee_id}, follower_uri, follow_id)
       when is_binary(follower_uri) do
    with {:ok, %Account{id: follower_id}} <- Resolve.resolve_or_ingest_actor(follower_uri) do
      %Follow{}
      |> Follow.changeset(%{
        ap_id: follow_id,
        follower_uri: follower_uri,
        follower_id: follower_id,
        followee_id: followee_id,
        state: "accepted"
      })
      |> SukhiFedi.Views.Upsert.put([:follower_uri, :followee_id], {:renew, [:ap_id]})

      FollowAcceptWorker.retire_waiting(follower_uri, followee_id)

      Notifications.create(%{
        account_id: followee_id,
        from_account_id: follower_id,
        kind: "follow"
      })

      :ok
    end
  end

  defp record_follow(_, _, _), do: :ok

  defp follow_id(%{"follow" => follow}), do: UndoMatch.activity_id(follow)
  defp follow_id(_save_data), do: nil

  # deco addon を切ってあるインスタンスでは、板の話は無い。
  defp maybe_deco_follow(save_data, inbox_url) do
    followee_uri = save_data["followeeUri"]
    follower_uri = save_data["follow"] && Extract.extract_uri(save_data["follow"]["actor"])

    with true <- SukhiFedi.Addon.Registry.enabled?(:deco),
         true <- is_binary(followee_uri) and is_binary(follower_uri),
         :ok <- SukhiFedi.Addons.Deco.record_follow(followee_uri, follower_uri, inbox_url) do
      :deco
    else
      _ -> :account
    end
  end

  defp deliver_accept(reply, inbox_url, followee_uri) do
    SukhiFedi.DeliveryQueue.insert!(
      Oban.Job.new(
        %{raw_json: reply, inbox_url: inbox_url, actor_uri: followee_uri},
        worker: @delivery_worker,
        queue: @delivery_queue
      )
    )
  end

  # 板には要らないもの ── actor の更新催促も、過去の投稿の巻き戻しも、
  # 人のアカウントの話。
  defp account_follow_extras(followee_uri, inbox_url) do
    maybe_enqueue_actor_update(followee_uri, inbox_url)
    maybe_backfill_recent_notes(followee_uri, inbox_url)
  end

  # Park a Follow aimed at a locked account. The request names its follower's
  # record, so the follower is resolved first (and retried like an accept when
  # it cannot be yet). A re-sent Follow does not pile up: the store keeps one
  # request per (followee, follower), and the owner is told once.
  defp hold_pending_request(save_data, %Account{id: followee_id}) do
    follow_data = save_data["follow"]

    with uri when is_binary(uri) <- follower_uri(save_data),
         {:ok, %Account{id: follower_id}} <- Resolve.resolve_or_ingest_actor(uri) do
      %FollowRequest{}
      |> FollowRequest.changeset(%{
        followee_id: followee_id,
        follower_id: follower_id,
        follow_activity: follow_data
      })
      |> Repo.insert()
      |> case do
        {:ok, _} ->
          Notifications.create(%{
            account_id: followee_id,
            from_account_id: follower_id,
            kind: "follow_request"
          })

        {:error, _already_waiting} ->
          :ok
      end

      :ok
    else
      nil -> :ok
      _ -> {:error, :ingest_failed}
    end
  end

  @doc """
  Pending inbound follow requests for a locked account's owner. Returns
  `%{request_id, follower_uri, account}` rows; `account` is the hydrated
  follower (nil for an un-ingested or local-only follower, which the
  caller renders minimally from `follower_uri`).
  """
  def list_requests(followee_id) when is_uuid(followee_id) do
    requests =
      from(r in FollowRequest,
        where: r.followee_id == ^followee_id,
        order_by: [desc: r.id],
        select: %{request_id: r.id, follower_id: r.follower_id}
      )
      |> Repo.all()

    accounts = Accounts.map_by_ids(Enum.map(requests, & &1.follower_id))

    for %{request_id: id, follower_id: fid} <- requests, %Account{} = a <- [accounts[fid]] do
      %{request_id: id, follower_uri: follower_uri_of(a), account: a}
    end
  end

  @doc """
  Owner authorizes the pending request from `follower_account_id`: deliver
  the (now real) Accept, turn it into an accepted follow, drop the request,
  and warm the follower up. Keyed by the follower's account id to match
  Mastodon's `POST /follow_requests/:account_id/authorize`.
  """
  def authorize(followee_id, follower_account_id) when is_uuid(followee_id) do
    with %Account{} = follower <- Accounts.get(follower_account_id),
         %FollowRequest{} = req <- get_request(followee_id, follower.id),
         %Account{} = followee <- Accounts.get(followee_id),
         :ok <- still_allowed(follower, followee) do
      actor_uri = ActorJson.actor_uri(followee.username)
      uri = follower_uri_of(follower)
      remote? = not is_nil(follower.domain)

      # A local follower asked through `Social.request_follow/2`: there is no
      # Follow activity to answer and no inbox to deliver to.
      if remote?,
        do: deliver_follow_reply("Accept", actor_uri, req.follow_activity, follower.inbox_url)

      # The store keeps one follow per pair. A local follower's request already
      # has a `pending` row, which becomes the accepted follow.
      %Follow{}
      |> Follow.changeset(%{
        ap_id: UndoMatch.activity_id(req.follow_activity),
        follower_uri: uri,
        follower_id: follower.id,
        followee_id: followee_id,
        state: "accepted"
      })
      |> SukhiFedi.Views.Upsert.put([:follower_uri, :followee_id], {:replace, [:state]})

      forget_request(req)

      # A block that landed after `still_allowed/2` ran `sever/2` before this
      # follow existed. Asking once more after the write closes that gap, as
      # the other follow paths do (`recheck_gate/3`).
      if RelationGate.follow(follower, followee, true) == :refuse do
        SukhiFedi.Social.sever(follower.id, followee.id)
        {:error, :blocked}
      else
        if remote? do
          maybe_enqueue_actor_update(actor_uri, follower.inbox_url)
          maybe_backfill_recent_notes(actor_uri, follower.inbox_url)
        end

        {:ok, uri}
      end
    else
      {:error, :blocked} = blocked -> blocked
      _ -> {:error, :not_found}
    end
  end

  # The owner said yes, so a locked account no longer holds the follow back
  # (`invited` true); a block either way still does. A request a block has
  # overtaken goes, with the Reject a remote follower is owed.
  defp still_allowed(follower, followee) do
    case RelationGate.follow(follower, followee, true) do
      :refuse ->
        SukhiFedi.Social.sever(follower.id, followee.id)
        {:error, :blocked}

      _ ->
        :ok
    end
  end

  @doc "Owner rejects the pending request from `follower_account_id`."
  def reject(followee_id, follower_account_id) when is_uuid(followee_id) do
    with %Account{} = follower <- Accounts.get(follower_account_id),
         %FollowRequest{} = req <- get_request(followee_id, follower.id),
         %Account{} = followee <- Accounts.get(followee_id) do
      uri = follower_uri_of(follower)
      refuse(followee, follower, req.follow_activity)
      forget_request(req)
      # A local follower's request also left a `pending` row behind.
      drop_pending_follow(uri, followee_id)
      {:ok, uri}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Tell the remote `follower` that its Follow of our `followee` is refused
  (a `Reject` whose object is that Follow). Nothing for a local follower,
  who has no inbox to be told in. Used when a request is rejected and when
  a block cuts a follow (`SukhiFedi.Social.sever/2`).
  """
  def refuse(%Account{username: username}, %Account{domain: d, inbox_url: inbox}, follow)
      when is_binary(d) and is_binary(inbox) and is_map(follow) do
    deliver_follow_reply("Reject", ActorJson.actor_uri(username), follow, inbox)
    :ok
  end

  def refuse(_followee, _follower, _follow), do: :ok

  @doc """
  Delete a follow request that may already be gone. A block's `sever/2` and
  the owner's answer can both reach for the same row; whichever comes second
  finds nothing, and must not stop there (`Repo.delete/1` would raise a stale
  entry and skip what follows it).
  """
  def forget_request(%FollowRequest{id: id}) do
    Repo.delete_all(from r in FollowRequest, where: r.id == ^id)
    :ok
  end

  defp drop_pending_follow(follower_uri, followee_id) do
    Repo.delete_all(
      from f in Follow,
        where:
          f.follower_uri == ^follower_uri and f.followee_id == ^followee_id and
            f.state == "pending"
    )
  end

  # The actor URI a follower account is known by: a remote's stored
  # `actor_uri`, or a local account's synthesized `/users/<u>` URL.
  defp follower_uri_of(%Account{actor_uri: uri}) when is_binary(uri) and uri != "", do: uri
  defp follower_uri_of(%Account{domain: nil, username: u}), do: ActorJson.actor_uri(u)

  defp get_request(followee_id, follower_id) do
    Repo.get_by(FollowRequest, followee_id: followee_id, follower_id: follower_id)
  end

  # Build an Accept/Reject whose object is the original Follow and hand it
  # to the delivery node (which signs it) for the follower's inbox.
  defp deliver_follow_reply(type, actor_uri, follow_activity, inbox_url) do
    domain = SukhiFedi.Config.domain!()

    reply = %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "https://#{domain}/activities/#{String.downcase(type)}/#{random_hex()}",
      "type" => type,
      "actor" => actor_uri,
      "object" => follow_activity
    }

    SukhiFedi.DeliveryQueue.insert!(
      Oban.Job.new(
        %{raw_json: reply, inbox_url: inbox_url, actor_uri: actor_uri},
        worker: @delivery_worker,
        queue: @delivery_queue
      )
    )
  end

  defp random_hex, do: :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)

  @doc """
  A relay's answer to the `Follow` we sent it. `Accept` opens the
  subscription, `Reject` closes it. `Relays.settle/3` decides whether the
  answer is to that Follow at all: it must come from a relay we asked, and
  its object must be our Follow (its id, or the activity echoed back), so a
  relay actor's answer to anything else leaves the subscription alone.
  """
  def maybe_handle_relay_reply(%{"type" => "Accept", "actor" => actor_uri} = activity)
      when is_binary(actor_uri) do
    Relays.settle(actor_uri, activity["object"], "accepted")
  end

  def maybe_handle_relay_reply(%{"type" => "Reject", "actor" => actor_uri} = activity)
      when is_binary(actor_uri) do
    Relays.settle(actor_uri, activity["object"], "rejected")
  end

  def maybe_handle_relay_reply(_), do: :ok

  @doc """
  Inbound Accept(Follow): the remote followee accepted our outbound
  Follow. Flip the local Follow row from `pending` → `accepted` so
  home-timeline visibility kicks in.

  We match on the inner Follow's `actor` (= our local actor URI) and
  `object` (= remote followee URI, which maps to a shadow Account).
  If the Accept carries only the Follow's id (a string), the clause below
  finds our row by it — the id is `https://<us>/follows/<row id>`.
  """
  def maybe_handle_follow_accept(%{
        "type" => "Accept",
        "object" => %{"type" => "Follow"} = inner
      }) do
    with follower_uri when is_binary(follower_uri) <- Extract.extract_uri(inner["actor"]),
         followee_uri when is_binary(followee_uri) <- Extract.extract_uri(inner["object"]),
         %Account{id: followee_id} <- Accounts.by_actor_uri(followee_uri) do
      from(f in Follow,
        where: f.follower_uri == ^follower_uri and f.followee_id == ^followee_id
      )
      |> Repo.update_all(set: [state: "accepted"])

      # 相手の過去投稿を引いてくる（signed fetch の outbox backfill）。
      # ここを抜けると、新しく follow した相手のプロフィールが「これから
      # 届く Create」だけの頁になる ── Mastodon は follow 時に引く。
      SukhiFedi.Federation.OutboxBackfill.enqueue(followee_uri)

      :ok
    else
      _ -> :ok
    end
  end

  # The Accept names our Follow only by the id we gave it
  # (`https://<us>/follows/<id>`, see `Handlers.Social.follow/2`) — some
  # servers echo the id, not the activity. We know the row, so rebuild the
  # embedded shape from it and take the clause above. Here the answer's own
  # `actor` must be the followee: the id alone proves nothing about who says it.
  def maybe_handle_follow_accept(%{"type" => "Accept", "object" => follow_id, "actor" => actor})
      when is_binary(follow_id) do
    prefix = "https://#{SukhiFedi.Config.domain!()}/follows/"

    with true <- String.starts_with?(follow_id, prefix),
         %Follow{id: id, followee_id: followee_id} <- follow_named(follow_id, prefix),
         %Account{actor_uri: followee_uri} when is_binary(followee_uri) <-
           Accounts.get(followee_id),
         ^followee_uri <- Extract.extract_uri(actor) do
      accept_checked(id, followee_uri)
    else
      _ -> :ok
    end
  end

  def maybe_handle_follow_accept(_), do: :ok

  @doc false
  # The Follow whose followee answered, and only while it is pending: one that was undone and made
  # again since is another Follow, which this answer is not for. The backfill is asked for only
  # when this Follow was the one settled.
  def accept_checked(id, followee_uri) do
    case from(f in Follow, where: f.id == ^id and f.state == "pending")
         |> Repo.update_all(set: [state: "accepted"]) do
      {n, _} when n > 0 -> SukhiFedi.Federation.OutboxBackfill.enqueue(followee_uri)
      _ -> :ok
    end

    :ok
  end

  # `https://<us>/follows/<uuid>`, or the address of a follow imported from before UUIDv7
  # (`.../follows/123`), which the Follow keeps as its `ap_id`.
  defp follow_named(follow_id, prefix) do
    case follow_id |> String.replace_prefix(prefix, "") |> SukhiFedi.Coercion.parse_uuid() do
      nil -> Repo.get_by(Follow, ap_id: follow_id)
      id -> Repo.get(Follow, id)
    end
  end

  @doc """
  Undo(Follow): drop the follow row and nudge the ex-follower's actor cache.
  Only the follow that Follow made: a newer Follow from the same actor keeps
  its row and its waiting accept (`UndoMatch`).
  """
  def undo_follow(actor_uri, inner) do
    followee_uri = Extract.extract_object_id(inner["object"])
    followee_id = followee_uri && Resolve.local_account_id_from_uri(followee_uri)

    # 板を追うのをやめた相手 ── accounts には居ないので、上の
    # `local_account_id_from_uri` は nil を返す。
    if is_binary(followee_uri) and SukhiFedi.Addon.Registry.enabled?(:deco) do
      SukhiFedi.Addons.Deco.drop_follow(followee_uri, actor_uri)
    end

    if followee_id do
      # A follow still waiting for its actor must not be accepted afterwards.
      FollowAcceptWorker.cancel(actor_uri, followee_id, UndoMatch.activity_id(inner))

      from(f in Follow,
        where: f.follower_uri == ^actor_uri and f.followee_id == ^followee_id
      )
      |> UndoMatch.scope(inner)
      |> Repo.delete_all()

      # Nudge the ex-follower to refresh our actor cache so its
      # follower count drops immediately instead of on the next
      # 24-hour TTL sweep. Heuristic inbox = `<actor>/inbox`;
      # works for Mastodon + fedify-based servers.
      maybe_enqueue_actor_update(followee_uri, actor_uri <> "/inbox")
    end

    :ok
  end

  defp local_followee(%{"followeeUri" => uri}) when is_binary(uri) do
    username = Extract.actor_username(uri)
    SukhiFedi.Accounts.by_local_username(username)
  end

  defp local_followee(%{"followee_username" => u}) when is_binary(u) do
    SukhiFedi.Accounts.by_local_username(u)
  end

  defp local_followee(_), do: nil

  defp maybe_enqueue_actor_update(followee_uri, inbox_url)
       when is_binary(followee_uri) and is_binary(inbox_url) do
    username =
      followee_uri
      |> URI.parse()
      |> Map.get(:path, "")
      |> String.split("/")
      |> List.last()

    case SukhiFedi.Accounts.by_local_username(username) do
      %Account{} = account ->
        update_json = SukhiFedi.AP.ActorJson.build_update(account)

        SukhiFedi.DeliveryQueue.insert!(
          Oban.Job.new(
            %{raw_json: update_json, inbox_url: inbox_url, actor_uri: followee_uri},
            worker: @delivery_worker,
            queue: @delivery_queue
          )
        )

      _ ->
        :ok
    end
  end

  defp maybe_enqueue_actor_update(_, _), do: :ok

  defp maybe_backfill_recent_notes(followee_uri, follower_inbox)
       when is_binary(followee_uri) and is_binary(follower_inbox) do
    username =
      followee_uri
      |> URI.parse()
      |> Map.get(:path, "")
      |> String.split("/")
      |> List.last()

    case SukhiFedi.Accounts.by_local_username(username) do
      %Account{id: account_id} ->
        from(n in Note,
          where: n.account_id == ^account_id and n.visibility == ^:public,
          order_by: [desc: n.id],
          limit: ^@backfill_limit,
          select: %{
            id: n.id,
            content: n.content,
            content_html: n.content_html,
            cw: n.cw,
            sensitive: n.sensitive,
            quote_of_ap_id: n.quote_of_ap_id,
            in_reply_to_ap_id: n.in_reply_to_ap_id,
            visibility: n.visibility,
            local_only: n.local_only
          }
        )
        |> Repo.all()
        # A note kept on this server is not sent to a new follower either. It is
        # dropped after the limit, so a follower may get a few fewer notes.
        |> Enum.filter(&SukhiFedi.Visibility.shown_to_peers?/1)
        |> Enum.each(fn n ->
          Outbox.enqueue(
            "sns.outbox.follow.backfill",
            "note",
            to_string(n.id),
            %{
              account_id: account_id,
              note_id: n.id,
              # What goes over the wire is HTML (AP `content`), so send the
              # rendered form — old rows have none and fall back as before.
              content: Note.html(n),
              cw: n.cw,
              sensitive: n.sensitive,
              quote_of_ap_id: n.quote_of_ap_id,
              in_reply_to_ap_id: n.in_reply_to_ap_id,
              follower_inbox: follower_inbox
            }
          )
        end)

      _ ->
        :ok
    end
  end

  defp maybe_backfill_recent_notes(_, _), do: :ok
end
