# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.GroupMembershipTest do
  @moduledoc """
  Join / Leave a remote group (`Social.join_group/2`, `Social.leave_group/2`),
  the group's `Accept` / `Reject` coming back (`AP.Instructions.Memberships`),
  and how the Relationship shows it.
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import Ecto.Query

  alias SukhiFedi.{Repo, Social}
  alias SukhiFedi.AP.Instructions.{Boosts, Follows, Memberships}
  alias SukhiFedi.Schema.{Account, OutboxEvent}
  alias SukhiFedi.Views.GroupMembership
  alias SukhiFedi.Views.{Boost, Follow, Note}

  @group_uri "https://bonfire.test/pub/group/libs"

  describe "join_group/2" do
    test "stores a pending membership, follows the group, and enqueues the Join" do
      alice = account!("alice_jg")
      group = remote_group!("libs_jg")

      {:ok, m} = Social.join_group(alice, group.id)

      assert m.state == "pending"
      assert m.member_id == alice.id
      assert m.group_id == group.id

      # joining follows — Boosts only materialise from followed actors
      assert [%Follow{follower_uri: follower}] = follows_of(group.id)
      assert follower == local_uri("alice_jg")

      ev = event("sns.outbox.join.requested", m.id)
      assert ev.payload["membership_id"] == m.id
      assert ev.payload["member_uri"] == local_uri("alice_jg")
      assert ev.payload["group_id"] == group.id
    end

    test "is idempotent — a second join returns the same row and enqueues nothing more" do
      alice = account!("alice_jg2")
      group = remote_group!("libs_jg2")

      {:ok, m1} = Social.join_group(alice, group.id)
      {:ok, m2} = Social.join_group(alice, group.id)

      assert m1.id == m2.id
      assert count_events("sns.outbox.join.requested", m1.id) == 1
    end

    test "a local account has no Join to send" do
      alice = account!("alice_jg3")
      bob = account!("bob_jg3")

      assert {:error, :not_remote} = Social.join_group(alice, bob.id)
      assert Repo.all(GroupMembership) |> Enum.filter(&(&1.member_id == alice.id)) == []
    end

    test "an unknown group is :not_found" do
      alice = account!("alice_jg4")
      assert {:error, :not_found} = Social.join_group(alice, "019a0000-0000-7000-8000-0000ffffffff")
    end

    test "a known non-Group actor is not joined as a group" do
      alice = account!("alice_jg5")

      person =
        remote_group!("person_jg5")
        |> then(fn group ->
          group
          |> Account.changeset_remote(%{actor_type: "Person"})
          |> SukhiFedi.AccountRepo.update!()
        end)

      assert {:error, :not_group} = Social.join_group(alice, person.id)
    end

    test "an invite-only or join-closed Group is refused before Follow or Join" do
      alice = account!("alice_jg6")
      invite = remote_group!("invite_jg6", "bonfire.test", %{group_openness: "invite_only"})

      closed =
        remote_group!("closed_jg6", "bonfire.test", %{
          group_openness: nil,
          group_accepts_joins: false
        })

      assert {:error, :invite_only} = Social.join_group(alice, invite.id)
      assert {:error, :joins_closed} = Social.join_group(alice, closed.id)
      assert follows_of(invite.id) == []
      assert follows_of(closed.id) == []
    end
  end

  describe "join_group/2 — what the group declares" do
    test "a Group that says nothing about joining stays joinable" do
      alice = account!("alice_jg7")
      silent = remote_group!("silent_jg7", "bonfire.test", %{group_openness: nil, group_accepts_joins: nil})

      assert {:ok, %GroupMembership{state: "pending"}} = Social.join_group(alice, silent.id)
    end
  end

  # FEP-1b12: a post is the group's only on the group's word — its own
  # `audience` claim is not stored, the group's Announce of it is.
  describe "a Group's Announce" do
    test "stamps the note's audience with the group" do
      {alice, group, _m} = joined!("alice_an", "libs_an")
      accept_follow!(alice, group)
      note = remote_note!(group, "https://elsewhere.test/notes/an1")

      assert :created = announce(group, note)
      assert Repo.get!(Note, note.id).audience == group.actor_uri
    end

    test "keeps an audience the note already has" do
      {alice, group, _m} = joined!("alice_an2", "libs_an2")
      accept_follow!(alice, group)
      note = remote_note!(group, "https://elsewhere.test/notes/an2", audience: "https://sukhi.test/groups/x")

      assert :created = announce(group, note)
      assert Repo.get!(Note, note.id).audience == "https://sukhi.test/groups/x"
    end

    test "from an actor that is not a Group leaves the audience alone" do
      alice = account!("alice_an3")
      person = remote_group!("person_an3", "bonfire.test", %{actor_type: "Person"})
      {:ok, _} = Social.request_follow(alice, person.id)
      accept_follow!(alice, person)
      note = remote_note!(person, "https://elsewhere.test/notes/an3")

      assert :created = announce(person, note)
      assert Repo.get!(Note, note.id).audience == nil
    end

    # Anyone can forward "this group announced that note". A copy that is
    # not the group's own word is checked against the group's server first;
    # one that cannot even name an Announce there writes nothing.
    test "an unconfirmed copy credits no boost and stamps no audience" do
      {alice, group, _m} = joined!("alice_an4", "libs_an4")
      accept_follow!(alice, group)
      note = remote_note!(group, "https://elsewhere.test/notes/an4")

      forwarded = %{
        "type" => "Announce",
        "id" => "https://elsewhere.test/announces/an4",
        "actor" => group.actor_uri,
        "object" => note.ap_id
      }

      assert :unproven = Boosts.materialize_boost(forwarded, :unproven)
      assert :unproven = Boosts.materialize_boost(Map.delete(forwarded, "id"), :unproven)
      assert boosts_of(note) == []
      assert Repo.get!(Note, note.id).audience == nil
    end
  end

  # A boost is kept once per booster and note, so an Undo names the Announce
  # it reverses: an old one must not take a newer boost with it.
  describe "an Undo of a group's Announce" do
    test "removes only the boost that Announce made" do
      {alice, group, _m} = joined!("alice_un", "libs_un")
      accept_follow!(alice, group)
      note = remote_note!(group, "https://elsewhere.test/notes/un1")

      older = "#{group.actor_uri}/announces/1"
      newer = "#{group.actor_uri}/announces/2"
      assert :created = announce(group, note, older)
      assert :created = announce(group, note, newer)
      assert [%Boost{ap_id: ^newer}] = boosts_of(note)

      :ok = Boosts.undo_announce(group.actor_uri, undone(older, note))
      assert [%Boost{ap_id: ^newer}] = boosts_of(note)

      :ok = Boosts.undo_announce(group.actor_uri, undone(newer, note))
      assert boosts_of(note) == []
    end

    test "an older Announce sent again leaves the newer one, so its Undo still removes the boost" do
      {alice, group, _m} = joined!("alice_un3", "libs_un3")
      accept_follow!(alice, group)
      note = remote_note!(group, "https://elsewhere.test/notes/un3")

      older = "#{group.actor_uri}/announces/5"
      newer = "#{group.actor_uri}/announces/6"
      assert :created = announce(group, note, older)
      assert :created = announce(group, note, newer)
      assert :exists = announce(group, note, older)
      assert [%Boost{ap_id: ^newer}] = boosts_of(note)

      :ok = Boosts.undo_announce(group.actor_uri, undone(newer, note))
      assert boosts_of(note) == []
    end

    test "a newer Announce takes over a replayed one, whatever times they state" do
      {alice, group, _m} = joined!("alice_un4", "libs_un4")
      accept_follow!(alice, group)
      note = remote_note!(group, "https://elsewhere.test/notes/un4")

      archived = %{
        "type" => "Announce",
        "id" => "#{group.actor_uri}/announces/7",
        "actor" => group.actor_uri,
        "object" => note.ap_id
      }

      assert :created = Boosts.materialize_boost(archived, :proven, keep_existing: true)

      newer = "#{group.actor_uri}/announces/8"

      live = Map.merge(archived, %{"id" => newer, "published" => "2026-12-01T00:00:00Z"})

      assert :created = Boosts.materialize_boost(live, :proven)
      assert [%Boost{ap_id: ^newer}] = boosts_of(note)

      :ok = Boosts.undo_announce(group.actor_uri, undone(newer, note))
      assert boosts_of(note) == []
    end

    test "the archive's replay leaves a boost already there" do
      {alice, group, _m} = joined!("alice_un5", "libs_un5")
      accept_follow!(alice, group)
      note = remote_note!(group, "https://elsewhere.test/notes/un5")

      live = "#{group.actor_uri}/announces/10"
      assert :created = announce(group, note, live)

      archived = %{
        "type" => "Announce",
        "id" => "#{group.actor_uri}/announces/9",
        "actor" => group.actor_uri,
        "object" => note.ap_id
      }

      assert :exists = Boosts.materialize_boost(archived, :proven, keep_existing: true)
      assert [%Boost{ap_id: ^live}] = boosts_of(note)
    end

    test "that names no Announce removes the boost, as before" do
      {alice, group, _m} = joined!("alice_un2", "libs_un2")
      accept_follow!(alice, group)
      note = remote_note!(group, "https://elsewhere.test/notes/un2")

      assert :created = announce(group, note, "#{group.actor_uri}/announces/3")

      :ok = Boosts.undo_announce(group.actor_uri, %{"type" => "Announce", "object" => note.ap_id})
      assert boosts_of(note) == []
    end
  end

  describe "leave_group/2" do
    test "deletes the membership, enqueues the Leave, and keeps the follow" do
      alice = account!("alice_lg")
      group = remote_group!("libs_lg")
      {:ok, m} = Social.join_group(alice, group.id)

      assert {:ok, _} = Social.leave_group(alice, group.id)

      assert Repo.get(GroupMembership, m.id) == nil
      assert event("sns.outbox.join.undone", m.id).payload["group_id"] == group.id
      # leaving and unfollowing are two choices
      assert [%Follow{}] = follows_of(group.id)
    end

    test "without a membership there is nothing to leave" do
      alice = account!("alice_lg2")
      group = remote_group!("libs_lg2")

      assert {:error, :not_found} = Social.leave_group(alice, group.id)
    end
  end

  describe "the group's answer" do
    test "Accept with the Join embedded makes the member accepted" do
      {alice, group, m} = joined!("alice_ac", "libs_ac")

      reply(%{
        "type" => "Accept",
        "actor" => group.actor_uri,
        "object" => %{
          "type" => "Join",
          "actor" => local_uri(alice.username),
          "object" => group.actor_uri
        }
      })

      assert Repo.get!(GroupMembership, m.id).state == "accepted"
    end

    test "Accept naming the Join by the id we gave it makes the member accepted" do
      {_alice, group, m} = joined!("alice_ac2", "libs_ac2")

      reply(%{"type" => "Accept", "actor" => group.actor_uri, "object" => join_id(m)})

      assert Repo.get!(GroupMembership, m.id).state == "accepted"
    end

    test "Reject removes the membership" do
      {_alice, group, m} = joined!("alice_rj", "libs_rj")

      reply(%{"type" => "Reject", "actor" => group.actor_uri, "object" => join_id(m)})

      assert Repo.get(GroupMembership, m.id) == nil
    end

    test "someone other than the group can't answer for it" do
      {alice, group, m} = joined!("alice_imp", "libs_imp")
      other = remote_group!("other_imp", "elsewhere.test")

      reply(%{"type" => "Accept", "actor" => other.actor_uri, "object" => join_id(m)})

      reply(%{
        "type" => "Accept",
        "actor" => other.actor_uri,
        "object" => %{
          "type" => "Join",
          "actor" => local_uri(alice.username),
          "object" => group.actor_uri
        }
      })

      reply(%{"type" => "Reject", "actor" => other.actor_uri, "object" => join_id(m)})

      assert Repo.get!(GroupMembership, m.id).state == "pending"
    end

    test "an id that isn't one of our joins is ignored" do
      {_alice, group, m} = joined!("alice_junk", "libs_junk")

      reply(%{"type" => "Accept", "actor" => group.actor_uri, "object" => "https://elsewhere.test/joins/#{m.id}"})
      reply(%{"type" => "Accept", "actor" => group.actor_uri, "object" => "https://#{SukhiFedi.Config.domain!()}/joins/abc"})

      assert Repo.get!(GroupMembership, m.id).state == "pending"
    end
  end

  describe "Accept(Follow) naming our Follow by id" do
    test "the followee's Accept settles the follow" do
      alice = account!("alice_af")
      group = remote_group!("libs_af")
      {:ok, follow} = Social.request_follow(alice, group.id)

      manual(fn ->
        Follows.maybe_handle_follow_accept(%{
          "type" => "Accept",
          "actor" => group.actor_uri,
          "object" => "https://#{SukhiFedi.Config.domain!()}/follows/#{follow.id}"
        })
      end)

      assert Repo.get!(Follow, follow.id).state == "accepted"
    end

    test "an Accept from anyone but the followee leaves it pending" do
      alice = account!("alice_af2")
      group = remote_group!("libs_af2")
      other = remote_group!("other_af2", "elsewhere.test")
      {:ok, follow} = Social.request_follow(alice, group.id)

      manual(fn ->
        Follows.maybe_handle_follow_accept(%{
          "type" => "Accept",
          "actor" => other.actor_uri,
          "object" => "https://#{SukhiFedi.Config.domain!()}/follows/#{follow.id}"
        })
      end)

      assert Repo.get!(Follow, follow.id).state == "pending"
    end
  end

  describe "list_relationships/2" do
    test "group is absent without a membership, pending → not yet a member, accepted → member" do
      alice = account!("alice_rel")
      group = remote_group!("libs_rel")

      [none] = Social.list_relationships(alice, [group.id])
      assert none.group == nil
      refute none.requested

      {:ok, m} = Social.join_group(alice, group.id)
      [pending] = Social.list_relationships(alice, [group.id])
      assert pending.requested
      assert pending.group == %{member: false, role: nil}

      reply(%{"type" => "Accept", "actor" => group.actor_uri, "object" => join_id(m)})
      [accepted] = Social.list_relationships(alice, [group.id])
      assert accepted.group == %{member: true, role: "member"}
    end
  end

  # ── helpers ────────────────────────────────────────────────────────────

  defp joined!(username, group_name) do
    alice = account!(username)
    group = remote_group!(group_name)
    {:ok, m} = Social.join_group(alice, group.id)
    {alice, group, m}
  end

  defp announce(booster, note, id \\ nil) do
    %{"type" => "Announce", "actor" => booster.actor_uri, "object" => note.ap_id}
    |> then(&if(id, do: Map.put(&1, "id", id), else: &1))
    |> Boosts.materialize_boost(:proven)
  end

  defp undone(id, note), do: %{"type" => "Announce", "id" => id, "object" => note.ap_id}

  defp boosts_of(%Note{id: note_id}), do: Repo.all(from b in Boost, where: b.note_id == ^note_id)

  # `materialize_boost` only follows boosters a local user follows (accepted).
  defp accept_follow!(follower, followee) do
    [%Follow{} = f] =
      Enum.filter(follows_of(followee.id), &(&1.follower_uri == local_uri(follower.username)))

    f |> Ecto.Changeset.change(state: "accepted") |> Repo.update!()
  end

  defp remote_note!(author, ap_id, extra \\ []) do
    %Note{content: "hello", visibility: "public", account_id: author.id, ap_id: ap_id}
    |> struct(Map.new(extra))
    |> Repo.insert!()
  end

  # The inbox hands an Accept/Reject to this one function.
  defp reply(activity), do: Memberships.maybe_handle_join_reply(activity)

  defp join_id(%GroupMembership{id: id}), do: "https://#{SukhiFedi.Config.domain!()}/joins/#{id}"

  defp follows_of(followee_id), do: Repo.all(from f in Follow, where: f.followee_id == ^followee_id)

  defp event(subject, membership_id) do
    SukhiFedi.AccountRepo.one!(
      from e in OutboxEvent,
        where: e.subject == ^subject and e.aggregate_id == ^to_string(membership_id)
    )
  end

  defp count_events(subject, membership_id) do
    SukhiFedi.AccountRepo.aggregate(
      from(e in OutboxEvent, where: e.subject == ^subject and e.aggregate_id == ^to_string(membership_id)),
      :count,
      :id
    )
  end

  # Accept(Follow) enqueues an Oban job; the delivery worker lives on another
  # node and isn't loaded in the gateway test VM.
  defp manual(fun), do: Oban.Testing.with_testing_mode(:manual, fun)

  defp local_uri(username), do: "https://#{SukhiFedi.Config.domain!()}/users/#{username}"

  defp account!(username) do
    %Account{username: username, display_name: username, summary: ""}
    |> insert_account!()
  end

  defp remote_group!(username, domain \\ "bonfire.test", extra \\ %{}) do
    Map.merge(
      %{
        username: username,
        display_name: username,
        summary: "",
        domain: domain,
        actor_uri:
          if(domain == "bonfire.test",
            do: "#{@group_uri}-#{username}",
            else: "https://#{domain}/users/#{username}"
          ),
        inbox_url: "https://#{domain}/inbox",
        actor_type: "Group",
        group_openness: "open",
        group_accepts_joins: true,
        group_posting_restricted_to_mods: false
      },
      extra
    )
    |> then(&struct(Account, &1))
    |> insert_account!()
  end
end
