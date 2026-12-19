# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Social do
  @moduledoc """
  Follow / unfollow / relationship queries. Reachable from the api
  plugin node via `SukhiApi.GatewayRpc.call(SukhiFedi.Social, :fun, [args])`.
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  import Ecto.Query

  alias SukhiFedi.Accounts
  alias SukhiFedi.AP.Instructions.Follows
  alias Ecto.Multi
  alias SukhiFedi.{Outbox, AccountRepo, RelationGate, Repo}
  alias SukhiFedi.Addons.Moderation
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.{AccountNote, Follow, FollowRequest, GroupMembership}

  # ── reads ─────────────────────────────────────────────────────────────────

  @doc """
  Followers of `account_id`, resolved to account projections.

  `follows` stores the follower side as a bare `follower_uri` — it may
  point at a remote actor (or a local user) and never carried a FK. We
  resolve each URI back to its `accounts` row so the Mastodon view can
  render a real profile (correct `acct`, avatar, …) instead of leaking
  the raw URI: local rows by username, remote shadow rows by
  `actor_uri`. A URI with no matching row falls through as
  `%{actor_uri: uri}` for the caller to render minimally.
  """
  def list_followers(account_id, _opts \\ []) do
    from(f in Follow,
      where: f.followee_id == ^account_id and f.state == "accepted",
      select: f.follower_uri
    )
    |> Repo.all()
    |> resolve_follower_uris()
  end

  defp resolve_follower_uris([]), do: []

  defp resolve_follower_uris(uris) do
    local_prefix = "https://#{SukhiFedi.Config.domain!()}/users/"

    {local_uris, remote_uris} =
      Enum.split_with(uris, &String.starts_with?(&1, local_prefix))

    local_usernames = Enum.map(local_uris, &String.replace_prefix(&1, local_prefix, ""))

    projection =
      from(a in Account,
        select: %{
          id: a.id,
          username: a.username,
          domain: a.domain,
          display_name: a.display_name,
          summary: a.summary,
          emojis: a.emojis,
          actor_uri: a.actor_uri,
          avatar_url: a.avatar_url,
          banner_url: a.banner_url,
          avatar_decorations: a.avatar_decorations,
          locked: a.locked,
          is_bot: a.is_bot,
          is_admin: a.is_admin,
          roles: a.roles,
          created_at: a.created_at
        }
      )

    # One query per side; an empty side runs none.
    accounts =
      local_accounts(local_usernames, projection) ++ remote_accounts(remote_uris, projection)

    by_uri = Map.new(accounts, fn a -> {canonical_actor_uri(a, local_prefix), a} end)

    Enum.map(uris, fn uri -> Map.get(by_uri, uri, %{actor_uri: uri}) end)
  end

  defp local_accounts([], _projection), do: []

  defp local_accounts(usernames, projection) do
    projection
    |> where([a], is_nil(a.domain) and a.username in ^usernames)
    |> AccountRepo.all()
  end

  defp remote_accounts([], _projection), do: []

  defp remote_accounts(uris, projection) do
    projection
    |> where([a], a.actor_uri in ^uris)
    |> AccountRepo.all()
  end

  defp canonical_actor_uri(%{domain: nil, username: username}, local_prefix),
    do: local_prefix <> username

  defp canonical_actor_uri(%{actor_uri: actor_uri}, _local_prefix), do: actor_uri

  # What the follow lists show of an account. Public-safe only (no key material).
  # `domain` + `actor_uri` are what let the Mastodon account view render a remote
  # followee as "user@host" with its real URL; without them it falls back to a
  # bare local handle and the profile link 404s.
  @following_fields ~w(id username domain display_name summary emojis actor_uri avatar_url
                       banner_url avatar_decorations locked is_bot is_admin roles created_at)a

  @doc """
  Returns a compact projection of the accounts the caller follows — two
  reads, no N+1. Public-safe fields only (no key material).
  """
  def list_following(follower_uri, _opts \\ []) do
    from(f in Follow,
      where: f.follower_uri == ^follower_uri and f.state == "accepted",
      select: f.followee_id
    )
    |> Repo.all()
    |> followees()
    |> Enum.map(&Map.take(&1, @following_fields))
  end

  # The accounts behind these followee ids, in the order of the ids.
  defp followees(ids) do
    accounts = Accounts.map_by_ids(ids)
    for id <- ids, a <- List.wrap(accounts[id]), do: a
  end

  @doc """
  Actor URIs whose Follow of `account_id` is still pending — the inbound
  side of FEP-4ccd's pendingFollowers (a locked account's unanswered
  follow requests). Just the URIs; the caller wraps each in a minimal
  Follow activity.
  """
  def list_pending_follower_uris(account_id) do
    from(f in Follow,
      where: f.followee_id == ^account_id and f.state == "pending",
      select: f.follower_uri
    )
    |> Repo.all()
  end

  @doc """
  Canonical actor URIs that `follower_uri` has asked to follow but which
  haven't sent an Accept yet — the outbound side (FEP-4ccd
  pendingFollowing).
  """
  def list_pending_followee_uris(follower_uri) do
    local_prefix = "https://#{SukhiFedi.Config.domain!()}/users/"

    from(f in Follow,
      where: f.follower_uri == ^follower_uri and f.state == "pending",
      select: f.followee_id
    )
    |> Repo.all()
    |> followees()
    |> Enum.map(&canonical_actor_uri(&1, local_prefix))
  end

  # ── follow / unfollow ────────────────────────────────────────────────────

  @doc """
  Local user `follower` requests to follow account id `target_id`.

  Whether it may happen at all is `SukhiFedi.RelationGate`'s to say: a block
  either way, or a domain block, refuses it (`{:error, :blocked}`).

  Local target ⇒ no federation round-trip, no outbox event. An unlocked
  target is followed `accepted` at once; a locked one gets a `pending`
  row and a `FollowRequest` for its owner to authorize or reject, the same
  queue a remote follower waits in. Remote target ⇒ inserted as `pending`
  and `sns.outbox.follow.requested` is enqueued; the row flips to
  `accepted` when the remote's `Accept(Follow)` arrives through the
  inbox (`SukhiFedi.AP.Instructions.maybe_handle_follow_accept/1`).

  Idempotent: a duplicate follow returns the existing row.
  """
  @spec request_follow(Account.t(), String.t()) ::
          {:ok, Follow.t()} | {:error, :self_follow | :not_found | :blocked | term()}
  def request_follow(%Account{id: same}, target_id) when same == target_id,
    do: {:error, :self_follow}

  def request_follow(%Account{} = follower, target_id) when is_uuid(target_id) do
    case Accounts.get(target_id) do
      nil ->
        {:error, :not_found}

      %Account{} = target ->
        case RelationGate.follow(follower, target) do
          :refuse ->
            {:error, :blocked}

          decision ->
            actor_uri = local_actor_uri(follower)

            case existing_follow(actor_uri, target_id) do
              nil ->
                follower
                |> insert_follow_with_outbox(actor_uri, target, decision)
                |> recheck_gate(follower, target)

              %Follow{} = f ->
                {:ok, f}
            end
        end
    end
  end

  # The gate read the block state before our insert. A block that committed
  # in between ran `sever/2` before our row existed, and found nothing to cut.
  # Asking once more after our own commit closes that gap: `block/2` writes
  # then severs, we write then ask, so whichever commits last sees the other.
  defp recheck_gate({:ok, _} = ok, follower, target) do
    case RelationGate.follow(follower, target) do
      :refuse ->
        sever(follower.id, target.id)
        {:error, :blocked}

      _ ->
        ok
    end
  end

  defp recheck_gate(other, _follower, _target), do: other

  defp insert_follow_with_outbox(
         %Account{id: follower_id},
         actor_uri,
         %Account{} = target,
         decision
       ) do
    # Local target ⇒ no federation round-trip needed, no outbox event.
    # Unlocked ⇒ `accepted` at once, so home-timeline visibility kicks in
    # immediately. Locked ⇒ `pending`, with a FollowRequest for the owner
    # (`AP.Instructions.Follows.authorize/2` / `reject/2`).
    # Remote target ⇒ start in `pending` and wait for the remote's
    # Accept(Follow) (handled by `AP.Instructions.maybe_handle_follow_accept/1`);
    # whether it is locked is the remote's to decide.
    local_target? = is_nil(target.domain)
    waits? = local_target? and decision == :pending

    multi =
      Multi.new()
      |> Multi.insert(
        :follow,
        %Follow{}
        |> Follow.changeset(%{
          follower_uri: actor_uri,
          follower_id: follower_id,
          followee_id: target.id,
          state: if(local_target? and not waits?, do: "accepted", else: "pending")
        })
      )

    multi =
      cond do
        waits? ->
          Multi.insert(
            multi,
            :request,
            FollowRequest.changeset(%FollowRequest{}, %{
              follower_id: follower_id,
              followee_id: target.id
            })
          )

        local_target? ->
          multi

        true ->
          Outbox.enqueue_multi(
            multi,
            :outbox_event,
            "sns.outbox.follow.requested",
            "follow",
            & &1.follow.id,
            fn %{follow: f} ->
              %{
                follow_id: f.id,
                follower_uri: f.follower_uri,
                followee_id: f.followee_id,
                followee_username: target.username
              }
            end
          )
      end

    multi
    |> Repo.transaction()
    |> case do
      {:ok, %{follow: f}} ->
        if local_target? do
          SukhiFedi.Notifications.create(%{
            account_id: target.id,
            from_account_id: follower_id,
            kind: if(waits?, do: "follow_request", else: "follow")
          })
        end

        {:ok, f}

      {:error, _step, reason, _} ->
        {:error, reason}
    end
  end

  @doc """
  Local user `follower` unfollows account id `target_id`.

  Returns `{:ok, follow}` (the deleted row) on success, or
  `{:error, :not_found}` if no follow existed.

  Emits `sns.outbox.follow.undone` so the delivery node can later send
  an outbound `Undo(Follow)` activity.
  """
  @spec unfollow(Account.t(), String.t()) :: {:ok, Follow.t()} | {:error, :not_found | term()}
  def unfollow(%Account{} = follower, target_id) when is_uuid(target_id) do
    actor_uri = local_actor_uri(follower)

    case existing_follow(actor_uri, target_id) do
      nil ->
        {:error, :not_found}

      %Follow{} = f ->
        target = Accounts.get(target_id)
        local_target? = match?(%Account{domain: nil}, target)

        multi = Multi.new() |> Multi.delete(:follow, f)

        multi =
          if local_target? do
            # A locked account of ours may still hold the request: it goes
            # with the follow, or `authorize/2` would bring the follow back.
            Multi.delete_all(
              multi,
              :request,
              from(r in FollowRequest,
                where: r.followee_id == ^target_id and r.follower_id == ^follower.id
              )
            )
          else
            Outbox.enqueue_multi(
              multi,
              :outbox_event,
              "sns.outbox.follow.undone",
              "follow",
              & &1.follow.id,
              fn %{follow: f} ->
                %{
                  follow_id: f.id,
                  ap_id: f.ap_id,
                  follower_uri: f.follower_uri,
                  followee_id: f.followee_id
                }
              end
            )
          end

        multi
        |> Repo.transaction()
        |> case do
          {:ok, %{follow: f}} ->
            {:ok, f}

          {:error, _step, reason, _} ->
            {:error, reason}
        end
    end
  end

  @doc """
  Cut every follow between two accounts, both ways, with any request still
  waiting either way. This is what a block does to follows
  (`SukhiFedi.Addons.Moderation.block/2`).

  No `Block` activity goes out (as Bonfire does). A remote account still
  hears what changed for its follows: an `Undo(Follow)` for our follow of
  it, and a `Reject(Follow)` for its follow of us. Between two remote
  accounts there is nothing of ours to cut.
  """
  @spec sever(String.t(), String.t()) :: :ok
  def sever(a_id, b_id) when is_uuid(a_id) and is_uuid(b_id) do
    with %Account{} = a <- Accounts.get(a_id),
         %Account{} = b <- Accounts.get(b_id) do
      drop_follow(a, b)
      drop_follow(b, a)
    end

    :ok
  end

  # `follower` stops following `followee`, as far as it is ours to stop.
  defp drop_follow(%Account{domain: nil} = follower, %Account{} = followee) do
    # Our own follow: `unfollow/2` sends the Undo when the followee is remote.
    _ = unfollow(follower, followee.id)
    drop_request(follower, followee)
  end

  defp drop_follow(%Account{} = follower, %Account{domain: nil} = followee) do
    uri = follower.actor_uri

    with true <- is_binary(uri),
         %Follow{} = f <- existing_follow(uri, followee.id) do
      Repo.delete(f)

      follow =
        %{"type" => "Follow", "actor" => uri, "object" => local_actor_uri(followee)}
        |> then(&if(is_binary(f.ap_id), do: Map.put(&1, "id", f.ap_id), else: &1))

      Follows.refuse(followee, follower, follow)
    end

    drop_request(follower, followee)
  end

  defp drop_follow(_follower, _followee), do: :ok

  # A follow still waiting for a locked account of ours to say yes.
  defp drop_request(%Account{} = follower, %Account{domain: nil} = followee) do
    case Repo.get_by(FollowRequest, followee_id: followee.id, follower_id: follower.id) do
      nil ->
        :ok

      %FollowRequest{} = req ->
        Follows.forget_request(req)
        Follows.refuse(followee, follower, req.follow_activity)
    end
  end

  defp drop_request(_follower, _followee), do: :ok

  # ── join / leave a group ─────────────────────────────────────────────────

  @doc """
  Local user `member` asks to join the remote group account `group_id`.

  Joining also follows, as Bonfire's own API does: a member who can't see
  the group's posts has little to be a member of. The follow goes first
  (`request_follow/2`, idempotent); then the membership is stored
  `pending` and `sns.outbox.join.requested` is enqueued. The row flips to
  `accepted` when the group's `Accept(Join)` arrives through the inbox
  (`AP.Instructions.Memberships`), or is deleted on `Reject`.

  A local account has no `Join` to send, so it is refused (`:not_remote`).
  Idempotent: a duplicate join returns the existing row.
  """
  @spec join_group(Account.t(), String.t()) ::
          {:ok, GroupMembership.t()} | {:error, :not_found | :not_remote | term()}
  def join_group(%Account{} = member, group_id) when is_uuid(group_id) do
    case Accounts.get(group_id) do
      nil ->
        {:error, :not_found}

      %Account{domain: nil} ->
        {:error, :not_remote}

      %Account{} = group ->
        with :ok <- joinable_group(group),
             {:ok, _follow} <- request_follow(member, group.id) do
          case existing_membership(member.id, group.id) do
            nil -> insert_membership_with_outbox(member, group)
            %GroupMembership{} = m -> {:ok, m}
          end
        end
    end
  end

  # Rows mirrored before actor types were stored carry no type: keep the
  # historical join path open for them. Once the actor is known to be a
  # Group, only what it declares closes the door: invite-only, or joins
  # switched off. A Group that says nothing about joining stays joinable, as
  # it was before we kept these fields.
  defp joinable_group(%Account{actor_type: nil}), do: :ok
  defp joinable_group(%Account{actor_type: type}) when type != "Group", do: {:error, :not_group}
  defp joinable_group(%Account{group_openness: "invite_only"}), do: {:error, :invite_only}
  defp joinable_group(%Account{group_accepts_joins: false}), do: {:error, :joins_closed}
  defp joinable_group(%Account{}), do: :ok

  defp insert_membership_with_outbox(%Account{} = member, %Account{id: group_id}) do
    Multi.new()
    |> Multi.insert(
      :membership,
      GroupMembership.changeset(%GroupMembership{}, %{
        member_id: member.id,
        group_id: group_id,
        state: "pending"
      })
    )
    |> Outbox.enqueue_multi(
      :outbox_event,
      "sns.outbox.join.requested",
      "group_membership",
      & &1.membership.id,
      &membership_payload(&1, member)
    )
    |> Repo.transaction()
    |> case do
      {:ok, %{membership: m}} -> {:ok, m}
      {:error, _step, reason, _} -> {:error, reason}
    end
  end

  @doc """
  Local user `member` leaves the group `group_id` (or cancels a join the
  group hasn't answered). Deletes the membership and emits
  `sns.outbox.join.undone`, which the delivery node sends as `Leave`.

  The follow is left alone: leaving and unfollowing are two choices, and
  `unfollow/2` is the second.
  """
  @spec leave_group(Account.t(), String.t()) ::
          {:ok, GroupMembership.t()} | {:error, :not_found | term()}
  def leave_group(%Account{} = member, group_id) when is_uuid(group_id) do
    case existing_membership(member.id, group_id) do
      nil ->
        {:error, :not_found}

      %GroupMembership{} = m ->
        Multi.new()
        |> Multi.delete(:membership, m)
        |> Outbox.enqueue_multi(
          :outbox_event,
          "sns.outbox.join.undone",
          "group_membership",
          & &1.membership.id,
          &membership_payload(&1, member)
        )
        |> Repo.transaction()
        |> case do
          {:ok, %{membership: deleted}} -> {:ok, deleted}
          {:error, _step, reason, _} -> {:error, reason}
        end
    end
  end

  # The delivery node names the member by its actor URI in the `Join`.
  defp membership_payload(%{membership: m}, member),
    do: %{membership_id: m.id, member_uri: local_actor_uri(member), group_id: m.group_id}

  # ── relationships ────────────────────────────────────────────────────────

  @doc """
  Compute Mastodon Relationship rows for `viewer` × `target_ids`.

  Single query: pulls every relevant Follow row in one shot. Block /
  mute / domain_block dimensions are wired to the `:moderation` addon
  if loaded; absent there, they default to `false` (no false positives,
  no false negatives — the addon is the source of truth).

  Returns a list shaped for `SukhiApi.Views.MastodonRelationship`.
  """
  @spec list_relationships(Account.t(), [String.t()]) :: [map()]
  def list_relationships(%Account{} = viewer, target_ids) when is_list(target_ids) do
    target_ids = target_ids |> Enum.map(&SukhiFedi.Coercion.parse_uuid/1) |> Enum.reject(&is_nil/1)

    if target_ids == [] do
      []
    else
      actor_uri = local_actor_uri(viewer)

      # The store refuses a reference to an id it does not hold: it is asked only about the ids
      # that are accounts. The answer still has one entry per requested id.
      uri_pairs = load_target_uris(target_ids)
      known_ids = Enum.map(uri_pairs, fn {id, _uri} -> id end)

      following_set =
        from(f in Follow,
          where: f.follower_uri == ^actor_uri and f.followee_id in ^known_ids,
          select: {f.followee_id, f.state}
        )
        |> Repo.all()
        |> Map.new()

      followed_by_set =
        case uri_pairs do
          [] ->
            MapSet.new()

          uri_pairs ->
            uris = Enum.map(uri_pairs, fn {_id, uri} -> uri end)

            uris_following_viewer =
              from(f in Follow,
                where:
                  f.follower_uri in ^uris and f.followee_id == ^viewer.id and
                    f.state == "accepted",
                select: f.follower_uri
              )
              |> Repo.all()
              |> MapSet.new()

            uri_pairs
            |> Enum.filter(fn {_id, uri} -> MapSet.member?(uris_following_viewer, uri) end)
            |> Enum.map(fn {id, _uri} -> id end)
            |> MapSet.new()
        end

      # Real moderation state, so the client reflects what actually took
      # effect (the block POST response renders this very map).
      blocking_set = MapSet.new(Moderation.blocked_target_ids(viewer.id))
      muting_set = MapSet.new(Moderation.muted_target_ids(viewer.id))
      blocked_by_block_set = MapSet.new(Moderation.blocked_by_ids(viewer.id, known_ids))

      blocked_domains =
        from(a in Account, where: a.id in ^target_ids and not is_nil(a.domain), select: a.domain)
        |> AccountRepo.all()
        |> Enum.uniq()
        |> Enum.filter(&Moderation.instance_blocked?/1)
        |> MapSet.new()

      target_domain =
        from(a in Account, where: a.id in ^target_ids, select: {a.id, a.domain})
        |> AccountRepo.all()
        |> Map.new()

      # The viewer's private memo about each target (local-only, never
      # federated). One query, id-keyed, so the render stays a map lookup.
      note_map = account_notes_for(viewer.id, known_ids)

      # Group membership beside following: one query for the whole batch.
      membership_set =
        from(m in GroupMembership,
          where: m.member_id == ^viewer.id and m.group_id in ^known_ids,
          select: {m.group_id, m.state}
        )
        |> Repo.all()
        |> Map.new()

      Enum.map(target_ids, fn id ->
        state = Map.get(following_set, id)
        membership = Map.get(membership_set, id)
        muting? = MapSet.member?(muting_set, id)
        domain = Map.get(target_domain, id)

        %{
          id: id,
          following: state == "accepted",
          # A join the group hasn't answered is a request, like a follow's.
          requested: state == "pending" or membership == "pending",
          group: group_relationship(membership),
          followed_by: MapSet.member?(followed_by_set, id),
          showing_reblogs: true,
          notifying: false,
          blocking: MapSet.member?(blocking_set, id),
          blocked_by: MapSet.member?(blocked_by_block_set, id),
          muting: muting?,
          muting_notifications: muting?,
          domain_blocking: is_binary(domain) and MapSet.member?(blocked_domains, domain),
          endorsed: false,
          note: Map.get(note_map, id, "")
        }
      end)
    end
  end

  @doc """
  Set (or clear) the viewer's private note about `target_id`.

  Local-only and never federated: a label the author keeps about another
  account, shown only to them alongside the target's real name. An empty
  string clears it. Upsert on the (author, target) pair so there is at
  most one note per target. Returns `{:ok, note}` or `{:error, reason}`.
  """
  @spec set_account_note(Account.t(), String.t(), String.t()) ::
          {:ok, AccountNote.t()} | {:error, :not_found | term()}
  def set_account_note(%Account{id: author_id}, target_id, comment)
      when is_uuid(target_id) and is_binary(comment) do
    if AccountRepo.exists?(from(a in Account, where: a.id == ^target_id)) do
      %AccountNote{}
      |> AccountNote.changeset(%{
        account_id: author_id,
        target_id: target_id,
        comment: comment
      })
      |> SukhiFedi.Views.Upsert.put([:account_id, :target_id], {:replace, [:comment]})
    else
      {:error, :not_found}
    end
  end

  defp account_notes_for(author_id, target_ids) do
    from(n in AccountNote,
      where: n.account_id == ^author_id and n.target_id in ^target_ids,
      select: {n.target_id, n.comment}
    )
    |> Repo.all()
    |> Map.new()
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp existing_follow(actor_uri, target_id) do
    Repo.get_by(Follow, follower_uri: actor_uri, followee_id: target_id)
  end

  defp existing_membership(member_id, group_id) do
    Repo.get_by(GroupMembership, member_id: member_id, group_id: group_id)
  end

  # Bonfire's Relationship carries `group: {member, role}` for a group; ours
  # only appears once there is a membership row to report on. A pending join
  # is not yet a member (`requested` says it is waiting).
  defp group_relationship(nil), do: nil
  defp group_relationship("accepted"), do: %{member: true, role: "member"}
  defp group_relationship(_pending), do: %{member: false, role: nil}

  defp load_target_uris(target_ids) do
    domain = SukhiFedi.Config.domain!()

    from(a in Account,
      where: a.id in ^target_ids,
      select: {a.id, a.username, a.actor_uri}
    )
    |> AccountRepo.all()
    |> Enum.map(fn
      {id, _u, actor_uri} when is_binary(actor_uri) -> {id, actor_uri}
      {id, username, _} -> {id, "https://#{domain}/users/#{username}"}
    end)
  end

  defp local_actor_uri(%Account{username: u}) do
    domain = SukhiFedi.Config.domain!()
    "https://#{domain}/users/#{u}"
  end
end
