# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.ModerationTest do
  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  alias SukhiFedi.Addons.Moderation
  alias SukhiFedi.Schema.Account

  describe "blocks" do
    test "block then list_blocks hydrates the target's account row" do
      alice = create_account!("alice_mb")
      bob = create_account!("bob_mb")

      {:ok, _} = Moderation.block(alice.id, bob.id)
      assert Moderation.blocked?(alice.id, bob.id) == true

      [row] = Moderation.list_blocks(alice.id)
      assert row.id == bob.id
      assert row.username == "bob_mb"
    end

    test "unblock is idempotent" do
      alice = create_account!("alice_mb2")
      bob = create_account!("bob_mb2")

      {:ok, _} = Moderation.block(alice.id, bob.id)
      assert {1, _} = Moderation.unblock(alice.id, bob.id)
      assert {0, _} = Moderation.unblock(alice.id, bob.id)
      assert Moderation.blocked?(alice.id, bob.id) == false
    end
  end

  describe "mutes" do
    test "expired mutes are excluded from list_mutes" do
      alice = create_account!("alice_mm")
      bob = create_account!("bob_mm")
      carol = create_account!("carol_mm")

      {:ok, _} = Moderation.mute(alice.id, bob.id, nil)
      past = DateTime.utc_now() |> DateTime.add(-1, :hour) |> DateTime.truncate(:second)
      {:ok, _} = Moderation.mute(alice.id, carol.id, past)

      ids = Moderation.list_mutes(alice.id) |> Enum.map(& &1.id) |> Enum.sort()
      assert ids == [bob.id]
    end
  end

  describe "domain blocks of one's own" do
    test "a block hides that host's accounts from this viewer only" do
      alice = create_account!("udb_alice")
      carol = create_account!("udb_carol")
      noisy = create_remote_account!("noisy", "loud.example")
      quiet = create_remote_account!("quiet", "calm.example")

      assert {:ok, _} = Moderation.block_domain(alice.id, "Loud.Example")

      assert Moderation.hidden_author_ids(alice.id) == [noisy.id]
      assert Moderation.hidden_author_ids(carol.id) == []
      refute quiet.id in Moderation.hidden_author_ids(alice.id)
    end

    test "a host stored with capitals is the same host" do
      alice = create_account!("udb_alice_case")
      noisy = create_remote_account!("noisy", "Loud.Example")

      {:ok, _} = Moderation.block_domain(alice.id, "loud.example")

      assert Moderation.hidden_author_ids(alice.id) == [noisy.id]
    end

    test "it never reaches the server-wide block" do
      alice = create_account!("udb_alice2")
      create_remote_account!("noisy", "loud.example")

      {:ok, _} = Moderation.block_domain(alice.id, "loud.example")

      assert Moderation.instance_policy("loud.example") == :pass
      assert Moderation.silenced_author_ids() == []
      assert {:ok, {[], 0}} = Moderation.list_instance_blocks(%{offset: 0, limit: 10})
    end

    test "an admin's block stays when a user lifts the same host" do
      admin = create_account!("udb_admin")
      alice = create_account!("udb_alice3")

      {:ok, _} = Moderation.block_instance("evil.example", "suspend", "abuse", admin.id)
      {:ok, _} = Moderation.block_domain(alice.id, "evil.example")
      assert {:ok, 1} = Moderation.unblock_domain(alice.id, "evil.example")

      assert Moderation.instance_policy("evil.example") == :reject
    end

    test "blocking twice keeps one; the list is this viewer's, newest first" do
      alice = create_account!("udb_alice4")
      bob = create_account!("udb_bob4")

      {:ok, _} = Moderation.block_domain(alice.id, "a.example")
      {:ok, _} = Moderation.block_domain(alice.id, "a.example")
      {:ok, _} = Moderation.block_domain(alice.id, "b.example")
      {:ok, _} = Moderation.block_domain(bob.id, "other.example")

      assert {:ok, ["b.example", "a.example"]} = Moderation.list_domain_blocks(alice.id)
      assert {:ok, ["other.example"]} = Moderation.list_domain_blocks(bob.id)
    end

    test "unblocking is idempotent, and lifts it from the viewer's hidden set" do
      alice = create_account!("udb_alice5")
      noisy = create_remote_account!("noisy", "loud.example")

      {:ok, _} = Moderation.block_domain(alice.id, "loud.example")
      assert noisy.id in Moderation.hidden_author_ids(alice.id)

      assert {:ok, 1} = Moderation.unblock_domain(alice.id, "loud.example")
      assert {:ok, 0} = Moderation.unblock_domain(alice.id, "loud.example")
      assert Moderation.hidden_author_ids(alice.id) == []
    end

    test "a value that is not a bare host name is refused" do
      alice = create_account!("udb_alice6")

      for bad <- ["", "  ", "https://x.example", "x.example/path", "me@x.example", "x.example:8443", "a b", "x.example#top", "x.example?page=1"] do
        assert {:error, :invalid_domain} = Moderation.block_domain(alice.id, bad)
        assert {:error, :invalid_domain} = Moderation.unblock_domain(alice.id, bad)
      end

      assert {:ok, []} = Moderation.list_domain_blocks(alice.id)
    end
  end

  describe "reports" do
    test "create_report defaults to open status" do
      alice = create_account!("alice_rep")
      bob = create_account!("bob_rep")

      assert {:ok, r} =
               Moderation.create_report(%{
                 account_id: alice.id,
                 target_id: bob.id,
                 comment: "spam"
               })

      assert r.status == "open"
      assert r.target_id == bob.id
    end
  end

  describe "instance_policy/1" do
    test "maps stored severity to a federation decision; unblocked is :pass" do
      admin = create_account!("ip_admin")

      {:ok, _} = Moderation.block_instance("loud.example", "silence", "noisy", admin.id)
      {:ok, _} = Moderation.block_instance("evil.example", "suspend", "abuse", admin.id)

      assert Moderation.instance_policy("loud.example") == :silence
      assert Moderation.instance_policy("evil.example") == :reject
      assert Moderation.instance_policy("friendly.example") == :pass
      assert Moderation.instance_policy(nil) == :pass
    end

    test "Ingest.policy reads the actor the way the executor does" do
      admin = create_account!("ip_admin2")
      {:ok, _} = Moderation.block_instance("evil.example", "suspend", "abuse", admin.id)

      for actor <- [
            "https://evil.example/users/m",
            %{"id" => "https://evil.example/users/m"},
            %{"@id" => "https://evil.example/users/m"}
          ] do
        assert SukhiFedi.AP.Ingest.policy(%{"type" => "Like", "actor" => actor}) == :reject
      end

      assert SukhiFedi.AP.Ingest.policy(%{"type" => "Like"}) == :pass
    end

    test "silenced_author_ids/0 returns only accounts on :silence instances" do
      admin = create_account!("sa_admin")

      {:ok, _} = Moderation.block_instance("loud.example", "silence", nil, admin.id)
      {:ok, _} = Moderation.block_instance("evil.example", "suspend", nil, admin.id)

      silenced = create_remote_account!("noisy", "loud.example")
      _suspended = create_remote_account!("crook", "evil.example")
      _local = create_account!("homebody")

      assert Moderation.silenced_author_ids() == [silenced.id]
    end
  end

  describe "report_context/1" do
    test "gathers the other reports on the account and what admins did to it and its server" do
      admin = create_account!("rc_admin")
      reporter = create_account!("rc_reporter")
      crook = create_remote_account!("crook", "shady.example")
      bystander = create_remote_account!("someone", "elsewhere.example")

      {:ok, earlier} = Moderation.create_report(%{account_id: reporter.id, target_id: crook.id, comment: "first"})
      {:ok, _} = Moderation.resolve_report(earlier.id, admin.id)
      {:ok, _} = Moderation.create_report(%{account_id: reporter.id, target_id: crook.id, comment: "second"})
      {:ok, _} = Moderation.create_report(%{account_id: reporter.id, target_id: bystander.id})
      {:ok, this} = Moderation.create_report(%{account_id: reporter.id, target_id: crook.id, comment: "now"})

      {:ok, _} = Moderation.suspend_account(crook.id, admin.id, "spam")
      {:ok, _} = Moderation.block_instance("shady.example", "silence", "spam farm", admin.id)
      {:ok, _} = Moderation.block_instance("elsewhere.example", "silence", nil, admin.id)

      assert {:ok, context} = Moderation.report_context(this.id)

      assert context.reports.total == 2
      assert context.reports.open == 1
      assert context.reports.recent |> Enum.map(& &1.comment) |> Enum.sort() == ["first", "second"]
      refute Enum.any?(context.reports.recent, &(&1.id == this.id))

      assert context.actions |> Enum.map(& &1.action) |> Enum.sort() ==
               ["account_suspended", "instance_blocked", "report_resolved"]

      assert Enum.all?(context.actions, &(&1.admin_account_id == admin.id))
      refute Enum.any?(context.actions, &(&1.target_domain == "elsewhere.example"))
    end

    test "a first report has nothing beside it" do
      reporter = create_account!("rc_first_reporter")
      target = create_account!("rc_first_target")
      {:ok, report} = Moderation.create_report(%{account_id: reporter.id, target_id: target.id})

      assert {:ok, %{reports: %{open: 0, total: 0, recent: []}, actions: []}} =
               Moderation.report_context(report.id)
    end

    test "an unknown report is not found" do
      assert {:error, :not_found} = Moderation.report_context(Ecto.UUID.generate(version: 7))
    end
  end

  defp create_account!(username) do
    %Account{username: username, display_name: username, summary: ""}
    |> insert_account!()
  end

  defp create_remote_account!(username, domain) do
    %Account{
      username: username,
      domain: domain,
      display_name: username,
      summary: "",
      actor_uri: "https://#{domain}/users/#{username}"
    }
    |> insert_account!()
  end
end
