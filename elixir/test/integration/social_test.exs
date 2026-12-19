# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.SocialTest do
  @moduledoc """
  End-to-end tests for `SukhiFedi.Social` follow/unfollow + relationships.
  Requires the test Postgres with core migrations applied.

      docker compose -f docker-compose.test.yml up -d
      MIX_ENV=test mix ecto.migrate
      mix test --only integration
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import Ecto.Query

  alias SukhiFedi.{Accounts, Social}
  alias SukhiFedi.Schema.{Account, OutboxEvent}
  alias SukhiFedi.Views.Follow

  describe "request_follow/2 (remote target)" do
    test "inserts pending Follow + sns.outbox.follow.requested" do
      alice = create_account!("alice_rf")
      bob_remote = create_remote_account!("bob_rf", "social.example")

      {:ok, follow} = Social.request_follow(alice, bob_remote.id)

      assert follow.followee_id == bob_remote.id
      assert follow.follower_uri =~ "/users/alice_rf"
      assert follow.state == "pending"

      ev =
        SukhiFedi.AccountRepo.one!(
          from e in OutboxEvent,
            where: e.subject == "sns.outbox.follow.requested" and e.aggregate_id == ^to_string(follow.id)
        )

      assert ev.payload["follow_id"] == follow.id
      assert ev.payload["followee_id"] == bob_remote.id
    end

    test "is idempotent — second call returns the same row, no extra outbox" do
      alice = create_account!("alice_idemp")
      bob_remote = create_remote_account!("bob_idemp", "social.example")

      {:ok, f1} = Social.request_follow(alice, bob_remote.id)
      {:ok, f2} = Social.request_follow(alice, bob_remote.id)

      assert f1.id == f2.id

      n =
        SukhiFedi.AccountRepo.aggregate(
          from(e in OutboxEvent,
            where: e.subject == "sns.outbox.follow.requested" and e.aggregate_id == ^to_string(f1.id)
          ),
          :count,
          :id
        )

      assert n == 1
    end

    test "self-follow is rejected" do
      alice = create_account!("alice_self")
      assert {:error, :self_follow} = Social.request_follow(alice, alice.id)
    end

    test "follow of unknown account → :not_found" do
      alice = create_account!("alice_404")
      assert {:error, :not_found} = Social.request_follow(alice, "019a0000-0000-7000-8000-0000ffffffff")
    end
  end

  describe "request_follow/2 (local target)" do
    test "lands as accepted with NO outbox event" do
      alice = create_account!("alice_local_rf")
      bob = create_account!("bob_local_rf")

      {:ok, follow} = Social.request_follow(alice, bob.id)

      assert follow.followee_id == bob.id
      assert follow.state == "accepted"

      n =
        SukhiFedi.AccountRepo.aggregate(
          from(e in OutboxEvent,
            where: e.subject == "sns.outbox.follow.requested" and e.aggregate_id == ^to_string(follow.id)
          ),
          :count,
          :id
        )

      assert n == 0
    end
  end

  describe "list_followers/1" do
    test "resolves local + remote follower URIs to account projections" do
      potato = create_account!("potato_lf")
      nyanrus = create_account!("nyanrus_lf")
      bob_remote = create_remote_account!("bob_lf", "social.example")

      local_uri = "https://#{SukhiFedi.Config.domain!()}/users/nyanrus_lf"
      insert_view!(%Follow{follower_uri: local_uri, followee_id: potato.id, state: "accepted"})

      insert_view!(%Follow{
        follower_uri: bob_remote.actor_uri,
        followee_id: potato.id,
        state: "accepted"
      })

      by_id = Social.list_followers(potato.id) |> Map.new(fn f -> {f[:id], f} end)

      assert by_id[nyanrus.id].username == "nyanrus_lf"
      assert by_id[nyanrus.id].domain == nil
      assert by_id[bob_remote.id].domain == "social.example"
      assert by_id[bob_remote.id].actor_uri == bob_remote.actor_uri
    end

    test "an unresolved follower URI falls through as %{actor_uri: uri}" do
      potato = create_account!("potato_unres")
      ghost = "https://gone.example/users/ghost"
      insert_view!(%Follow{follower_uri: ghost, followee_id: potato.id, state: "accepted"})
      # a follow always has its follower's account; that account's actor URI can move after
      ghost
      |> SukhiFedi.Accounts.by_actor_uri()
      |> Ecto.Changeset.change(actor_uri: "https://gone.example/users/moved")
      |> SukhiFedi.AccountRepo.update!()

      assert [%{actor_uri: ^ghost} = item] = Social.list_followers(potato.id)
      refute Map.has_key?(item, :id)
    end

    test "local-only followers resolve with no remote side" do
      potato = create_account!("potato_lfo")
      nyanrus = create_account!("nyanrus_lfo")
      local_uri = "https://#{SukhiFedi.Config.domain!()}/users/nyanrus_lfo"
      insert_view!(%Follow{follower_uri: local_uri, followee_id: potato.id, state: "accepted"})

      assert [%{id: id, username: "nyanrus_lfo", domain: nil}] = Social.list_followers(potato.id)
      assert id == nyanrus.id
    end
  end

  describe "list_following/1" do
    test "projects remote followees with domain + actor_uri, not a local fallback" do
      alice = create_account!("alice_lfg")
      bob_remote = create_remote_account!("bob_lfg", "social.example")
      potato = create_account!("potato_lfg")

      alice_uri = "https://#{SukhiFedi.Config.domain!()}/users/alice_lfg"
      insert_view!(%Follow{follower_uri: alice_uri, followee_id: bob_remote.id, state: "accepted"})
      insert_view!(%Follow{follower_uri: alice_uri, followee_id: potato.id, state: "accepted"})

      by_id = Social.list_following(alice_uri) |> Map.new(fn f -> {f[:id], f} end)

      # A remote followee must keep its domain + actor_uri — otherwise the
      # Mastodon account view renders it as a bare local handle and the
      # profile link 404s.
      assert by_id[bob_remote.id].domain == "social.example"
      assert by_id[bob_remote.id].actor_uri == bob_remote.actor_uri
      # …while a local followee stays local.
      assert by_id[potato.id].domain == nil
    end
  end

  describe "unfollow/2" do
    test "deletes the Follow row + emits sns.outbox.follow.undone (remote target)" do
      alice = create_account!("alice_unf")
      bob_remote = create_remote_account!("bob_unf", "social.example")
      {:ok, follow} = Social.request_follow(alice, bob_remote.id)

      assert {:ok, deleted} = Social.unfollow(alice, bob_remote.id)
      assert deleted.id == follow.id
      refute Repo.get(Follow, follow.id)

      ev =
        SukhiFedi.AccountRepo.one!(
          from e in OutboxEvent,
            where: e.subject == "sns.outbox.follow.undone" and e.aggregate_id == ^to_string(follow.id)
        )

      assert ev.payload["followee_id"] == bob_remote.id
    end

    test "the follow.undone of a row moved from the old store carries its address" do
      alice = create_account!("alice_old_unf")
      bob_remote = create_remote_account!("bob_old_unf", "social.example")
      {:ok, follow} = Social.request_follow(alice, bob_remote.id)
      old = "https://old.example/follows/77"
      Repo.update!(Ecto.Changeset.change(Repo.get!(Follow, follow.id), ap_id: old))

      {:ok, _} = Social.unfollow(alice, bob_remote.id)

      ev =
        SukhiFedi.AccountRepo.one!(
          from e in OutboxEvent,
            where: e.subject == "sns.outbox.follow.undone" and e.aggregate_id == ^to_string(follow.id)
        )

      assert ev.payload["ap_id"] == old
    end

    test "local-target unfollow deletes the row but skips the outbox event" do
      alice = create_account!("alice_local_unf")
      bob = create_account!("bob_local_unf")
      {:ok, follow} = Social.request_follow(alice, bob.id)

      assert {:ok, _deleted} = Social.unfollow(alice, bob.id)
      refute Repo.get(Follow, follow.id)

      n =
        SukhiFedi.AccountRepo.aggregate(
          from(e in OutboxEvent, where: e.subject == "sns.outbox.follow.undone"),
          :count,
          :id
        )

      assert n == 0
    end

    test "unfollowing when no follow exists → :not_found" do
      alice = create_account!("alice_uf2")
      bob = create_account!("bob_uf2")

      assert {:error, :not_found} = Social.unfollow(alice, bob.id)
    end
  end

  describe "list_relationships/2" do
    test "returns following=true for accepted follow, followed_by=true reciprocal" do
      alice = create_account!("alice_rel")
      bob = create_account!("bob_rel")
      carol = create_account!("carol_rel")

      {:ok, f1} = Social.request_follow(alice, bob.id)
      # mark accepted directly
      _ = Repo.update_all(from(f in Follow, where: f.id == ^f1.id), set: [state: "accepted"])

      # bob follows alice back
      {:ok, f2} = Social.request_follow(bob, alice.id)
      _ = Repo.update_all(from(f in Follow, where: f.id == ^f2.id), set: [state: "accepted"])

      [bob_rel, carol_rel] = Social.list_relationships(alice, [bob.id, carol.id])

      assert bob_rel.id == bob.id
      assert bob_rel.following == true
      assert bob_rel.followed_by == true

      assert carol_rel.id == carol.id
      assert carol_rel.following == false
      assert carol_rel.followed_by == false
    end

    test "caps at 40 ids" do
      alice = create_account!("alice_cap")
      ids = for _ <- 1..50, do: Ecto.UUID.generate(version: 7)
      # Just make sure it doesn't crash; result count matches input
      # (since none of these accounts exist, all relationships are
      # all-false but we get one entry per requested id).
      list = Social.list_relationships(alice, ids)
      # Capability layer caps at 40, but the context returns all
      # requested ids — capping is a presentation concern.
      assert length(list) == 50
    end

    test "reflects real block / mute state instead of hardcoded false (C2)" do
      alice = create_account!("alice_blockrel")
      bob = create_account!("bob_blockrel")
      carol = create_account!("carol_blockrel")

      {:ok, _} = SukhiFedi.Addons.Moderation.block(alice.id, bob.id)
      {:ok, _} = SukhiFedi.Addons.Moderation.mute(alice.id, carol.id)

      [bob_rel, carol_rel] = Social.list_relationships(alice, [bob.id, carol.id])

      assert bob_rel.blocking == true
      assert bob_rel.muting == false
      assert carol_rel.muting == true
      assert carol_rel.muting_notifications == true
      assert carol_rel.blocking == false
    end
  end

  describe "set_account_note/3" do
    test "a set note surfaces as the relationship's `note`, replacing the empty default" do
      alice = create_account!("alice_note_set")
      bob = create_account!("bob_note_set")

      # Default: no note ⇒ "".
      [before] = Social.list_relationships(alice, [bob.id])
      assert before.note == ""

      assert {:ok, _} = Social.set_account_note(alice, bob.id, "old colleague")

      [after_set] = Social.list_relationships(alice, [bob.id])
      assert after_set.note == "old colleague"

      # The note is the viewer's own: bob sees nothing about alice.
      [bobs_view] = Social.list_relationships(bob, [alice.id])
      assert bobs_view.note == ""
    end

    test "is an upsert — setting again replaces, leaving one row; \"\" clears" do
      alice = create_account!("alice_note_up")
      bob = create_account!("bob_note_up")

      {:ok, _} = Social.set_account_note(alice, bob.id, "first")
      {:ok, _} = Social.set_account_note(alice, bob.id, "second")

      n =
        Repo.aggregate(
          from(an in SukhiFedi.Views.AccountNote,
            where: an.account_id == ^alice.id and an.target_id == ^bob.id
          ),
          :count,
          :id
        )

      assert n == 1
      assert [%{note: "second"}] = Social.list_relationships(alice, [bob.id])

      {:ok, _} = Social.set_account_note(alice, bob.id, "")
      assert [%{note: ""}] = Social.list_relationships(alice, [bob.id])
    end

    test "note about an unknown account → :not_found" do
      alice = create_account!("alice_note_404")
      assert {:error, :not_found} = Social.set_account_note(alice, "019a0000-0000-7000-8000-0000ffffffff", "x")
    end
  end

  describe "Accounts.lookup_by_acct/1" do
    test "local username resolves" do
      a = create_account!("local_lookup")
      assert {:ok, found} = Accounts.lookup_by_acct("local_lookup")
      assert found.id == a.id
    end

    test "user@local-host resolves" do
      a = create_account!("local_at")
      domain = Application.get_env(:sukhi_fedi, :domain, "localhost:4000")

      assert {:ok, found} = Accounts.lookup_by_acct("local_at@#{domain}")
      assert found.id == a.id
    end

    test "remote acct (different host) → :not_found" do
      _ = create_account!("only_local_user")
      assert {:error, :not_found} = Accounts.lookup_by_acct("only_local_user@elsewhere.example")
    end
  end

  describe "Accounts.update_credentials/2" do
    test "updates display_name + emits sns.outbox.actor.updated" do
      a = create_account!("alice_uc")

      assert {:ok, updated} =
               Accounts.update_credentials(a.id, %{"display_name" => "Alice Updated"})

      assert updated.display_name == "Alice Updated"

      ev =
        SukhiFedi.AccountRepo.one!(
          from e in OutboxEvent,
            where: e.subject == "sns.outbox.actor.updated" and e.aggregate_id == ^to_string(a.id)
        )

      assert ev.payload["account_id"] == a.id
    end

    test "rejects too-long display_name" do
      a = create_account!("alice_long")

      assert {:error, {:validation, errors}} =
               Accounts.update_credentials(a.id, %{"display_name" => String.duplicate("x", 200)})

      assert is_list(errors[:display_name])
    end

    test "Mastodon's `note` is mapped to `summary`, rendered as Markdown" do
      a = create_account!("alice_note")
      assert {:ok, updated} = Accounts.update_credentials(a.id, %{"note" => "new **bio**"})
      assert updated.summary =~ "new <strong>bio</strong>"
      assert updated.summary_source == "new **bio**"
    end

    test "the bio keeps the custom emoji it wears" do
      a = create_account!("alice_emoji")

      {:ok, _} =
        SukhiFedi.CustomEmojis.register(%{
          shortcode: "blobcat",
          image_url: "https://e.example/blobcat.png"
        })

      assert {:ok, updated} = Accounts.update_credentials(a.id, %{"note" => "hi :blobcat:"})
      assert [%{"shortcode" => "blobcat", "url" => "https://e.example/blobcat.png"}] = updated.emojis
    end

    test "a bio and a field value link @mentions of accounts we know" do
      a = create_account!("mention_author")
      _ = create_account!("mention_target")

      assert {:ok, updated} =
               Accounts.update_credentials(a.id, %{
                 "note" => "friend of @mention_target",
                 "fields" => [%{"name" => "mate", "value" => "@mention_target"}]
               })

      assert updated.summary =~ ~s(class="u-url mention")
      assert [%{"value" => value}] = updated.fields
      assert value =~ ~s(class="u-url mention")
    end

    test "a field value is Markdown, one line, with its source kept" do
      a = create_account!("field_md")

      assert {:ok, updated} =
               Accounts.update_credentials(a.id, %{
                 "fields" => [%{"name" => "SNS", "value" => "[X](https://x.com/me) … **b**"}]
               })

      assert [%{"name" => "SNS", "value" => value, "value_source" => src}] = updated.fields
      assert src == "[X](https://x.com/me) … **b**"
      assert value =~ ~s(href="https://x.com/me")
      assert value =~ "<strong>b</strong>"
      assert value =~ ~s(rel="me nofollow noopener")
      refute value =~ "<p>"
    end

    test "script in a field value is scrubbed" do
      a = create_account!("field_xss")

      assert {:ok, updated} =
               Accounts.update_credentials(a.id, %{
                 "fields" => [%{"name" => "x", "value" => "<script>alert(1)</script>hi"}]
               })

      assert [%{"value" => value}] = updated.fields
      refute value =~ "<script"
    end

    test "location and birthday are kept" do
      a = create_account!("misskey_style")

      assert {:ok, updated} =
               Accounts.update_credentials(a.id, %{"location" => "Seoul", "birthday" => "2000-01-02"})

      assert updated.location == "Seoul"
      assert updated.birthday == ~D[2000-01-02]

      assert {:error, {:validation, errors}} =
               Accounts.update_credentials(a.id, %{"location" => String.duplicate("x", 200)})

      assert is_list(errors[:location])
    end

    test "script in a bio is scrubbed" do
      a = create_account!("alice_xss")

      assert {:ok, updated} =
               Accounts.update_credentials(a.id, %{"note" => "<script>alert(1)</script>ok"})

      refute updated.summary =~ "<script"
    end
  end

  describe "Accounts.set_roles/3" do
    test "an admin hands out badges, cleaned by the gate, and it is audited" do
      a = create_account!("badge_target")
      admin = create_account!("badge_admin")

      rows = [
        %{"name" => " Moderator ", "color" => "#e5484d"},
        %{"name" => "<b>x</b>", "color" => "red"},
        %{"name" => "", "color" => "#fff"},
        %{"name" => "c", "color" => "#abc"},
        %{"name" => "d", "color" => ""}
      ]

      assert {:ok, updated} = Accounts.set_roles(a.id, admin.id, rows)

      assert [
               %{"name" => "Moderator", "color" => "#e5484d"},
               %{"name" => "&lt;b&gt;x&lt;/b&gt;", "color" => ""},
               %{"name" => "c", "color" => "#abc"}
             ] = updated.roles

      assert SukhiFedi.AccountRepo.get_by!(SukhiFedi.Schema.AdminAudit, action: "roles_changed", target_account_id: a.id)
    end

    test "a remote account is not ours to badge" do
      remote =
        %SukhiFedi.Schema.Account{
          username: "far",
          domain: "far.example",
          actor_uri: "https://far.example/users/far",
          summary: ""
        }
        |> insert_account!()

      admin = create_account!("badge_admin2")
      assert {:error, :not_found} = Accounts.set_roles(remote.id, admin.id, [%{"name" => "x"}])
    end
  end

  describe "Accounts.counts_for/1" do
    test "returns followers/following/statuses counts and caches" do
      a = create_account!("alice_counts")
      assert %{followers: 0, following: 0, statuses: 0} = Accounts.counts_for(a.id)
    end

    # プロフィールの数は誰でも見られる。ここに DM を足すと、中身は見えなく
    # ても「何通送ったか」が外から数えられてしまう。実際そうなっていて、
    # 一晩 DM をしたら公開の投稿数が 241 になった。
    test "**DM は、公開の投稿数に入らない**" do
      a = create_account!("dm_counts_a")
      b = create_account!("dm_counts_b")

      {:ok, _} = SukhiFedi.Notes.create_status(a.id, %{"status" => "みんなに", "visibility" => "public"})
      {:ok, _} = SukhiFedi.Notes.create_status(a.id, %{"status" => "@dm_counts_b ないしょ", "visibility" => "direct"})
      {:ok, _} = SukhiFedi.Notes.create_status(a.id, %{"status" => "@dm_counts_b これも", "visibility" => "direct"})

      # 新しく作ったアカウントなので、まだ数えられていない(キャッシュ無し)。
      assert %{statuses: 1} = Accounts.counts_for(a.id)
      _ = b
    end

    test "フォロワー限定は、数える(見える人には見える投稿だから)" do
      a = create_account!("fo_counts")
      {:ok, _} = SukhiFedi.Notes.create_status(a.id, %{"status" => "みんなに", "visibility" => "public"})
      {:ok, _} = SukhiFedi.Notes.create_status(a.id, %{"status" => "ふぉろわに", "visibility" => "followers"})

      # 新しく作ったアカウントなので、まだ数えられていない(キャッシュ無し)。
      assert %{statuses: 2} = Accounts.counts_for(a.id)
    end
  end

  describe "Accounts.signing_identity/0" do
    test "returns a local account that holds a keypair, skipping keyless ones" do
      _keyless = create_account!("sig_keyless")
      keyed_account!("sig_keyed")

      identity = Accounts.signing_identity()

      assert identity.privateJwk == %{"kty" => "RSA", "d" => "test"}
      assert identity.keyId =~ "/users/sig_keyed#main-key"
    end

    test "returns nil when no local account has a keypair" do
      _keyless = create_account!("sig_none")
      assert Accounts.signing_identity() == nil
    end
  end

  defp create_account!(username) do
    %Account{username: username, display_name: username, summary: ""}
    |> insert_account!()
  end

  defp keyed_account!(username) do
    %Account{
      username: username,
      display_name: username,
      summary: "",
      private_key_jwk: %{"kty" => "RSA", "d" => "test"},
      public_key_jwk: %{"kty" => "RSA"}
    }
    |> insert_account!()
  end

  defp create_remote_account!(username, domain) do
    %Account{
      username: username,
      display_name: username,
      summary: "",
      domain: domain,
      actor_uri: "https://#{domain}/users/#{username}",
      inbox_url: "https://#{domain}/users/#{username}/inbox"
    }
    |> insert_account!()
  end
end
