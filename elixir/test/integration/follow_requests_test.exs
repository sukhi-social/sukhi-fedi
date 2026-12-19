# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.FollowRequestsTest do
  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import Ecto.Query

  alias SukhiFedi.AP.ActorJson
  alias SukhiFedi.AP.Instructions.Follows
  alias SukhiFedi.FollowInvites
  alias SukhiFedi.Repo
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.FollowRequest
  alias SukhiFedi.Views.Follow

  describe "inbound follow to a locked account" do
    test "waits as a request instead of becoming an accepted follow" do
      alice = locked_account!("alice_fr")
      bob = remote_follower!("bob_fr", "https://remote.test/users/bob_fr")

      handle_follow(alice, "https://remote.test/users/bob_fr")

      bob_id = bob.id
      assert [%FollowRequest{follower_id: ^bob_id}] = requests(alice.id)
      assert follows(alice.id) == []
    end

    test "authorize turns the request into an accepted follow and clears it" do
      alice = locked_account!("alice_fr2")
      bob = remote_follower!("bob_fr2", "https://remote.test/users/bob_fr2")
      handle_follow(alice, bob.actor_uri)

      assert {:ok, _} = manual(fn -> Follows.authorize(alice.id, bob.id) end)

      assert [%Follow{state: "accepted"}] = follows(alice.id)
      assert requests(alice.id) == []
    end

    test "reject clears the request without creating a follow" do
      alice = locked_account!("alice_fr3")
      bob = remote_follower!("bob_fr3", "https://remote.test/users/bob_fr3")
      handle_follow(alice, bob.actor_uri)

      assert {:ok, _} = manual(fn -> Follows.reject(alice.id, bob.id) end)

      assert requests(alice.id) == []
      assert follows(alice.id) == []
    end
  end

  describe "inbound follow with an invite (FEP-bebd)" do
    test "a valid invite skips the queue even when the account is locked" do
      alice = locked_account!("alice_inv")
      bob = remote_follower!("bob_inv", "https://remote.test/users/bob_inv")
      {:ok, invite} = FollowInvites.mint(alice.id)
      invite_uri = "#{ActorJson.actor_uri(alice.username)}/invites/#{invite.code}"

      handle_follow(alice, bob.actor_uri, invite_uri)

      assert requests(alice.id) == []
      assert [%Follow{state: "accepted"}] = follows(alice.id)
    end

    test "a bogus invite still lands in the queue" do
      alice = locked_account!("alice_inv2")
      bob = remote_follower!("bob_inv2", "https://remote.test/users/bob_inv2")
      bogus = "#{ActorJson.actor_uri(alice.username)}/invites/not-a-real-code"

      handle_follow(alice, bob.actor_uri, bogus)

      assert [%FollowRequest{}] = requests(alice.id)
      assert follows(alice.id) == []
    end
  end

  describe "inbound follow to an unlocked account" do
    test "is accepted immediately (no request queued)" do
      carol = unlocked_account!("carol_fr")
      _dave = remote_follower!("dave_fr", "https://remote.test/users/dave_fr")

      handle_follow(carol, "https://remote.test/users/dave_fr")

      assert requests(carol.id) == []
      assert [%Follow{state: "accepted"}] = follows(carol.id)
    end
  end

  describe "the follower is resolved before the follow is saved" do
    test "an accepted follow keeps the follower's account id" do
      carol = unlocked_account!("carol_id")
      dave = remote_follower!("dave_id", "https://remote.test/users/dave_id")

      handle_follow(carol, dave.actor_uri)

      dave_id = dave.id
      assert [%Follow{follower_id: ^dave_id}] = follows(carol.id)
    end

    test "an authorized request keeps the follower's account id" do
      alice = locked_account!("alice_id")
      bob = remote_follower!("bob_id", "https://remote.test/users/bob_id")
      handle_follow(alice, bob.actor_uri)

      assert {:ok, _} = manual(fn -> Follows.authorize(alice.id, bob.id) end)

      bob_id = bob.id
      assert [%Follow{follower_id: ^bob_id}] = follows(alice.id)
    end

    test "a local follow keeps the follower's account id" do
      erin = unlocked_account!("erin_id")
      frank = unlocked_account!("frank_id")

      assert {:ok, _} = manual(fn -> SukhiFedi.Social.request_follow(erin, frank.id) end)

      erin_id = erin.id
      assert [%Follow{follower_id: ^erin_id}] = follows(frank.id)
    end

    test "an unknown actor is neither saved nor accepted yet; a job retries" do
      carol = unlocked_account!("carol_wait")
      uri = "https://unreachable.invalid/users/gina"

      handle_follow(carol, uri)

      assert follows(carol.id) == []
      assert accepts(uri) == []
      assert [%{args: %{"follower_uri" => ^uri}}] = retries()
    end

    test "the job saves and accepts the follow once the actor resolves" do
      carol = unlocked_account!("carol_later")
      uri = "https://unreachable.invalid/users/hana"
      handle_follow(carol, uri)
      [job] = retries()

      assert {:error, :ingest_failed} = manual(fn -> perform(job) end)
      assert follows(carol.id) == []

      hana = remote_follower!("hana", uri)
      assert :ok = manual(fn -> perform(job) end)

      hana_id = hana.id
      assert [%Follow{follower_id: ^hana_id, state: "accepted"}] = follows(carol.id)
      assert [_] = accepts(uri)
    end

    test "the job accepts nothing for an account closed in the meantime" do
      carol = unlocked_account!("carol_closed")
      uri = "https://unreachable.invalid/users/judy"
      handle_follow(carol, uri)
      [job] = retries()

      carol
      |> Ecto.Changeset.change(%{deleted_at: DateTime.utc_now() |> DateTime.truncate(:second)})
      |> SukhiFedi.AccountRepo.update!()

      remote_follower!("judy", uri)
      assert :ok = manual(fn -> perform(job) end)

      assert follows(carol.id) == []
      assert accepts(uri) == []
    end

    test "an Undo before the actor resolves cancels the retry" do
      carol = unlocked_account!("carol_undo")
      uri = "https://unreachable.invalid/users/ivan"
      handle_follow(carol, uri)

      inner = %{"type" => "Follow", "actor" => uri, "object" => ActorJson.actor_uri(carol.username)}
      assert :ok = manual(fn -> Follows.undo_follow(uri, inner) end)

      assert retries() == []
    end

    test "an Undo of an older Follow leaves the newer one" do
      carol = unlocked_account!("carol_refollow")
      bob = remote_follower!("bob_refollow", "https://remote.test/users/bob_refollow")
      older = "#{bob.actor_uri}/follows/1"
      newer = "#{bob.actor_uri}/follows/2"

      handle_follow(carol, bob.actor_uri)
      handle_follow(carol, bob.actor_uri, nil, newer)
      assert [%Follow{ap_id: ^newer}] = follows(carol.id)

      followee = ActorJson.actor_uri(carol.username)
      inner = fn id -> %{"type" => "Follow", "id" => id, "actor" => bob.actor_uri, "object" => followee} end

      assert :ok = manual(fn -> Follows.undo_follow(bob.actor_uri, inner.(older)) end)
      assert [%Follow{ap_id: ^newer}] = follows(carol.id)

      assert :ok = manual(fn -> Follows.undo_follow(bob.actor_uri, inner.(newer)) end)
      assert follows(carol.id) == []
    end

    test "an older Follow sent again leaves the newer one, so its Undo still removes the follow" do
      carol = unlocked_account!("carol_resent")
      bob = remote_follower!("bob_resent", "https://remote.test/users/bob_resent")
      older = "#{bob.actor_uri}/follows/1"
      newer = "#{bob.actor_uri}/follows/2"

      handle_follow(carol, bob.actor_uri, nil, older)
      handle_follow(carol, bob.actor_uri, nil, newer)
      handle_follow(carol, bob.actor_uri, nil, older)
      assert [%Follow{ap_id: ^newer}] = follows(carol.id)

      followee = ActorJson.actor_uri(carol.username)
      inner = %{"type" => "Follow", "id" => newer, "actor" => bob.actor_uri, "object" => followee}
      assert :ok = manual(fn -> Follows.undo_follow(bob.actor_uri, inner) end)
      assert follows(carol.id) == []
    end

    test "a Follow accepted directly retires an older Follow's waiting retry" do
      carol = unlocked_account!("carol_retire")
      uri = "https://unreachable.invalid/users/pia"
      handle_follow(carol, uri, nil, "#{uri}/follows/1")
      assert [_] = retries()

      remote_follower!("pia", uri)
      newer = "#{uri}/follows/2"
      handle_follow(carol, uri, nil, newer)
      assert [%Follow{ap_id: ^newer}] = follows(carol.id)
      assert retries() == []

      followee = ActorJson.actor_uri(carol.username)
      inner = %{"type" => "Follow", "id" => newer, "actor" => uri, "object" => followee}
      assert :ok = manual(fn -> Follows.undo_follow(uri, inner) end)
      assert follows(carol.id) == []
      assert retries() == []
    end

    test "an Undo of an older Follow keeps the newer Follow's waiting accept" do
      carol = unlocked_account!("carol_undo_old")
      uri = "https://unreachable.invalid/users/olga"
      handle_follow(carol, uri)
      assert [_] = retries()

      followee = ActorJson.actor_uri(carol.username)
      inner = %{"type" => "Follow", "id" => "#{uri}/follows/0", "actor" => uri, "object" => followee}

      assert :ok = manual(fn -> Follows.undo_follow(uri, inner) end)
      assert [_] = retries()

      assert :ok = manual(fn -> Follows.undo_follow(uri, %{inner | "id" => "#{uri}/follows/1"}) end)
      assert retries() == []
    end
  end

  # ── helpers ────────────────────────────────────────────────────────────

  @retry_worker "SukhiFedi.AP.FollowAcceptWorker"

  # Retries still waiting to run (a cancelled one is not).
  defp retries do
    jobs(@retry_worker) |> Enum.filter(&(&1.state in ["available", "scheduled", "retryable"]))
  end

  # Accept deliveries queued for the follower's inbox.
  defp accepts(follower_uri) do
    jobs("SukhiDelivery.Delivery.Worker")
    |> Enum.filter(
      &(&1.args["inbox_url"] == "#{follower_uri}/inbox" and &1.args["raw_json"]["type"] == "Accept")
    )
  end

  defp jobs(worker) do
    SukhiFedi.Queue.repo().all(from j in Oban.Job, where: j.worker == ^worker)
  end

  defp perform(job), do: SukhiFedi.AP.FollowAcceptWorker.perform(job)

  defp handle_follow(followee, follower_uri, instrument \\ nil, id \\ nil) do
    followee_uri = ActorJson.actor_uri(followee.username)

    follow =
      %{
        "type" => "Follow",
        "id" => id || "#{follower_uri}/follows/1",
        "actor" => follower_uri,
        "object" => followee_uri
      }
      |> maybe_put_instrument(instrument)

    save = %{"follow" => follow, "followeeUri" => followee_uri}
    reply = %{"type" => "Accept", "actor" => followee_uri, "object" => follow}
    manual(fn -> Follows.handle_accepted_follow(save, reply, "#{follower_uri}/inbox") end)
  end

  defp maybe_put_instrument(follow, nil), do: follow
  defp maybe_put_instrument(follow, uri), do: Map.put(follow, "instrument", uri)

  # Insert Oban jobs without running them inline — the delivery worker
  # lives on another node and isn't loaded in the gateway test VM.
  defp manual(fun), do: Oban.Testing.with_testing_mode(:manual, fun)

  defp requests(followee_id) do
    Repo.all(from r in FollowRequest, where: r.followee_id == ^followee_id)
  end

  defp follows(followee_id) do
    Repo.all(from f in Follow, where: f.followee_id == ^followee_id)
  end

  defp locked_account!(username), do: account!(username, locked: true)
  defp unlocked_account!(username), do: account!(username, locked: false)

  defp account!(username, locked: locked) do
    %Account{username: username, display_name: username, summary: "", locked: locked}
    |> insert_account!()
  end

  defp remote_follower!(username, actor_uri) do
    %Account{
      username: username,
      display_name: username,
      summary: "",
      domain: "remote.test",
      actor_uri: actor_uri,
      inbox_url: "#{actor_uri}/inbox"
    }
    |> insert_account!()
  end
end
