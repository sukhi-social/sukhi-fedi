# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.RelationGateTest do
  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import Ecto.Query

  alias SukhiFedi.AP.ActorJson
  alias SukhiFedi.AP.Instructions.Follows
  alias SukhiFedi.Addons.Moderation
  alias SukhiFedi.{AccountRepo, Repo, Social}
  alias SukhiFedi.Schema.{Account, OutboxEvent}
  alias SukhiFedi.Views.{Follow, FollowRequest}

  describe "a local follow of a locked local account" do
    test "waits as pending, with a request for the owner" do
      alice = local!("rg_alice", locked: true)
      bob = local!("rg_bob")

      assert {:ok, %Follow{state: "pending"}} = manual(fn -> Social.request_follow(bob, alice.id) end)

      bob_id = bob.id
      assert [%FollowRequest{follower_id: ^bob_id}] = requests(alice.id)
      assert [%Follow{state: "pending"}] = follows(alice.id)
    end

    test "authorize turns the pending follow into an accepted one" do
      alice = local!("rg_alice2", locked: true)
      bob = local!("rg_bob2")
      manual(fn -> Social.request_follow(bob, alice.id) end)

      assert {:ok, _} = manual(fn -> Follows.authorize(alice.id, bob.id) end)

      assert [%Follow{state: "accepted"}] = follows(alice.id)
      assert requests(alice.id) == []
    end

    test "reject leaves neither the follow nor the request" do
      alice = local!("rg_alice3", locked: true)
      bob = local!("rg_bob3")
      manual(fn -> Social.request_follow(bob, alice.id) end)

      assert {:ok, _} = manual(fn -> Follows.reject(alice.id, bob.id) end)

      assert follows(alice.id) == []
      assert requests(alice.id) == []
    end

    test "the owner is not followed by a request it has not authorized" do
      alice = local!("rg_alice4", locked: true)
      bob = local!("rg_bob4")
      manual(fn -> Social.request_follow(bob, alice.id) end)

      assert [%{followed_by: false}] = Social.list_relationships(alice, [bob.id])
    end

    test "authorizing a request a block has overtaken follows no one" do
      alice = local!("rg_alice6", locked: true)
      bob = local!("rg_bob6")
      manual(fn -> Social.request_follow(bob, alice.id) end)

      # the block lands between the request and the owner's yes, without
      # the cut `Moderation.block/2` makes, as when its sever ran too early
      {:ok, _} =
        %SukhiFedi.Views.Block{}
        |> SukhiFedi.Views.Block.changeset(%{account_id: alice.id, target_id: bob.id})
        |> SukhiFedi.Views.Upsert.put([:account_id, :target_id], :nothing)
        |> SukhiFedi.Views.Upsert.ok()

      assert {:error, :blocked} = manual(fn -> Follows.authorize(alice.id, bob.id) end)

      assert follows(alice.id) == []
      assert requests(alice.id) == []
    end

    test "a request already taken away is forgotten without a stale error" do
      alice = local!("rg_alice7", locked: true)
      bob = local!("rg_bob7")
      manual(fn -> Social.request_follow(bob, alice.id) end)
      [req] = requests(alice.id)

      # as when a block's sever and the owner's answer reach it together
      :ok = Follows.forget_request(req)

      assert :ok = Follows.forget_request(req)
      assert requests(alice.id) == []
    end

    test "unfollowing takes the request away too" do
      alice = local!("rg_alice5", locked: true)
      bob = local!("rg_bob5")
      manual(fn -> Social.request_follow(bob, alice.id) end)

      assert {:ok, _} = manual(fn -> Social.unfollow(bob, alice.id) end)

      assert follows(alice.id) == []
      assert requests(alice.id) == []
    end
  end

  describe "a local follow across a block" do
    test "is refused when the target blocked the follower" do
      alice = local!("rg_carol")
      bob = local!("rg_dave")
      {:ok, _} = Moderation.block(alice.id, bob.id)

      assert {:error, :blocked} = manual(fn -> Social.request_follow(bob, alice.id) end)
      assert follows(alice.id) == []
    end

    test "is refused when the follower blocked the target" do
      alice = local!("rg_carol2")
      bob = local!("rg_dave2")
      {:ok, _} = Moderation.block(bob.id, alice.id)

      assert {:error, :blocked} = manual(fn -> Social.request_follow(bob, alice.id) end)
    end

    test "is refused when the follower blocked the target's domain" do
      bob = local!("rg_dave3")
      rita = remote!("rg_rita", "https://blocked.test/users/rg_rita", "blocked.test")
      {:ok, _} = Moderation.block_domain(bob.id, "blocked.test")

      assert {:error, :blocked} = manual(fn -> Social.request_follow(bob, rita.id) end)
    end
  end

  describe "a block cuts follows, both ways" do
    test "between two local accounts" do
      alice = local!("rg_erin")
      bob = local!("rg_frank")
      manual(fn -> Social.request_follow(alice, bob.id) end)
      manual(fn -> Social.request_follow(bob, alice.id) end)

      {:ok, _} = manual(fn -> Moderation.block(alice.id, bob.id) end)

      assert follows(alice.id) == []
      assert follows(bob.id) == []
    end

    test "a remote follower is dropped and told with a Reject" do
      alice = local!("rg_gina")
      rita = remote!("rg_rita2", "https://remote.test/users/rg_rita2")
      handle_follow(alice, rita.actor_uri)
      assert [%Follow{state: "accepted"}] = follows(alice.id)

      {:ok, _} = manual(fn -> Moderation.block(alice.id, rita.id) end)

      assert follows(alice.id) == []
      assert [_] = replies("Reject", rita.inbox_url)
    end

    test "our follow of a remote account is undone" do
      alice = local!("rg_hana")
      rita = remote!("rg_rita3", "https://remote.test/users/rg_rita3")
      {:ok, follow} = manual(fn -> Social.request_follow(alice, rita.id) end)

      {:ok, _} = manual(fn -> Moderation.block(alice.id, rita.id) end)

      assert follows(rita.id) == []
      assert [_] = outbox("sns.outbox.follow.undone", follow.id)
    end

    test "a request still waiting goes too" do
      alice = local!("rg_ivy", locked: true)
      rita = remote!("rg_rita4", "https://remote.test/users/rg_rita4")
      handle_follow(alice, rita.actor_uri)
      assert [_] = requests(alice.id)

      {:ok, _} = manual(fn -> Moderation.block(alice.id, rita.id) end)

      assert requests(alice.id) == []
      assert [_] = replies("Reject", rita.inbox_url)
    end
  end

  describe "an inbound Follow" do
    test "from an account the followee blocked is refused with a Reject" do
      alice = local!("rg_judy")
      rita = remote!("rg_rita5", "https://remote.test/users/rg_rita5")
      {:ok, _} = Moderation.block(alice.id, rita.id)

      handle_follow(alice, rita.actor_uri)

      assert follows(alice.id) == []
      assert [_] = replies("Reject", rita.inbox_url)
      assert replies("Accept", rita.inbox_url) == []
    end

    test "from a host the followee blocked is refused, known account or not" do
      alice = local!("rg_kate")
      {:ok, _} = Moderation.block_domain(alice.id, "blocked.test")
      uri = "https://blocked.test/users/stranger"

      handle_follow(alice, uri)

      assert follows(alice.id) == []
      assert [_] = replies("Reject", "#{uri}/inbox")
      assert retries() == []
    end
  end

  # ── helpers ────────────────────────────────────────────────────────────

  defp handle_follow(followee, follower_uri) do
    followee_uri = ActorJson.actor_uri(followee.username)

    follow = %{
      "type" => "Follow",
      "id" => "#{follower_uri}/follows/1",
      "actor" => follower_uri,
      "object" => followee_uri
    }

    save = %{"follow" => follow, "followeeUri" => followee_uri}
    reply = %{"type" => "Accept", "actor" => followee_uri, "object" => follow}
    manual(fn -> Follows.handle_accepted_follow(save, reply, "#{follower_uri}/inbox") end)
  end

  # Accept / Reject deliveries queued for an inbox.
  defp replies(type, inbox_url) do
    jobs("SukhiDelivery.Delivery.Worker")
    |> Enum.filter(&(&1.args["inbox_url"] == inbox_url and &1.args["raw_json"]["type"] == type))
  end

  defp retries do
    jobs("SukhiFedi.AP.FollowAcceptWorker")
    |> Enum.filter(&(&1.state in ["available", "scheduled", "retryable"]))
  end

  defp jobs(worker) do
    SukhiFedi.Queue.repo().all(from j in Oban.Job, where: j.worker == ^worker)
  end

  defp outbox(subject, aggregate_id) do
    AccountRepo.all(
      from e in OutboxEvent,
        where: e.subject == ^subject and e.aggregate_id == ^to_string(aggregate_id)
    )
  end

  # Insert Oban jobs without running them inline — the delivery worker
  # lives on another node and isn't loaded in the gateway test VM.
  defp manual(fun), do: Oban.Testing.with_testing_mode(:manual, fun)

  defp requests(followee_id) do
    Repo.all(from r in FollowRequest, where: r.followee_id == ^followee_id)
  end

  defp follows(followee_id) do
    Repo.all(from f in Follow, where: f.followee_id == ^followee_id)
  end

  defp local!(username, opts \\ []) do
    %Account{
      username: username,
      display_name: username,
      summary: "",
      locked: Keyword.get(opts, :locked, false)
    }
    |> insert_account!()
  end

  defp remote!(username, actor_uri, domain \\ "remote.test") do
    %Account{
      username: username,
      display_name: username,
      summary: "",
      domain: domain,
      actor_uri: actor_uri,
      inbox_url: "#{actor_uri}/inbox"
    }
    |> insert_account!()
  end
end
