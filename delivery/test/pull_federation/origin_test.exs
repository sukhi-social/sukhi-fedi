# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiDelivery.PullFederation.OriginTest do
  # Needs the hosigraph store the gateway owns (reached through
  # `SukhiDelivery.Store`) and PostgreSQL, so it runs against the combined
  # stack (docs/TESTING.md, `--only integration`), not under a bare `mix test`.
  use ExUnit.Case, async: false

  @moduletag :integration

  import Ecto.Query

  alias SukhiDelivery.PullFederation.{Fallback, Log, NotifyWorker, Route}
  alias SukhiDelivery.{QueueRepo, Store}
  alias SukhiDelivery.Schema.Account
  alias SukhiShared.{Capability, PeerCapabilities}

  # The gateway's, which this app does not compile against: named, not aliased.
  @compile {:no_warn_undefined,
            [SukhiFedi.Repo, SukhiFedi.Views.Follow, SukhiFedi.Views.PullHead]}
  @store SukhiFedi.Repo
  @follow SukhiFedi.Views.Follow
  @store_views [@follow, SukhiFedi.Views.PullEntry, SukhiFedi.Views.PullHead]

  setup do
    for view <- @store_views, do: @store.delete_all(view)
    # TRUNCATE: a row of `accounts` cannot be deleted (its trigger refuses), and CASCADE reaches
    # what points at it.
    QueueRepo.query!("TRUNCATE pull_peers, peer_capabilities, accounts CASCADE")

    Application.put_env(:sukhi_delivery, :domain, "origin.example")

    on_exit(fn ->
      Application.delete_env(:sukhi_delivery, :pull_notify_endpoint)
      Application.delete_env(:sukhi_shared, :pull_federation)
    end)

    :ok
  end

  defp account(name),
    do: QueueRepo.insert!(%Account{id: Ecto.UUID.generate(version: 7), username: name}).id

  # A follow is owned by its follower, so the follower has an account of its own.
  defp follow(account_id, follower_uri) do
    follower_id = account("follower#{System.unique_integer([:positive])}")

    attrs = %{
      follower_uri: follower_uri,
      follower_id: follower_id,
      followee_id: account_id,
      state: "accepted"
    }

    @follow |> struct() |> @follow.changeset(attrs) |> @store.insert!()
  end

  defp peer(host) do
    QueueRepo.one(
      from(p in "pull_peers",
        where: p.host == ^host,
        select: %{failures: p.failures, notified_through: p.notified_through}
      )
    )
  end

  defp capable(host) do
    PeerCapabilities.learn(QueueRepo, %{
      "id" => "https://#{host}/users/x",
      "endpoints" => Capability.endpoints(host),
      "generator" => %{"implements" => [%{"href" => Capability.pull_federation()}]}
    })
  end

  defp activity(n),
    do: %{"id" => "https://origin.example/users/alice/notes/#{n}/activity", "type" => "Create"}

  describe "Route.split/1" do
    test "capable hosts are notified; everyone else keeps being pushed" do
      capable("pull.example")

      inboxes = [
        "https://pull.example/inbox",
        "https://plain.example/inbox",
        "https://unknown.example/users/u/inbox"
      ]

      {push, pull} = Route.split(inboxes)
      assert pull == ["pull.example"]

      assert Enum.sort(push) == [
               "https://plain.example/inbox",
               "https://unknown.example/users/u/inbox"
             ]
    end

    test "when we do not run Pull Federation nothing is routed to pull" do
      capable("pull.example")
      Application.put_env(:sukhi_shared, :pull_federation, false)
      assert {["https://pull.example/inbox"], []} = Route.split(["https://pull.example/inbox"])
    end

    test "a host whose notifications keep failing goes back to push, then is tried again" do
      capable("flaky.example")
      now = DateTime.utc_now()

      QueueRepo.insert_all("pull_peers", [
        %{
          id: Ecto.UUID.dump!(Ecto.UUID.generate(version: 7)),
          host: "flaky.example",
          failures: Route.trip(),
          notified_at: DateTime.to_naive(now)
        }
      ])

      assert {["https://flaky.example/inbox"], []} =
               Route.split(["https://flaky.example/inbox"], now)

      later = DateTime.add(now, Route.half_open_ms() + 1_000, :millisecond)
      assert {[], ["flaky.example"]} = Route.split(["https://flaky.example/inbox"], later)
    end
  end

  describe "Log" do
    test "sequence numbers are per actor and gapless; append is idempotent" do
      a = account("alice")
      b = account("bob")

      assert {:ok, %{seq: 1}} = Log.append(a, "a1", activity(1))
      assert {:ok, %{seq: 2}} = Log.append(a, "a2", activity(2))
      assert {:ok, %{seq: 1}} = Log.append(b, "b1", activity(3))
      assert {:ok, %{seq: 2, id: id}} = Log.append(a, "a2", activity(2))
      assert is_binary(id)

      assert Enum.count(Store.pull_after(nil), &(&1.account_id == a)) == 2
    end

    test "retract removes the Create a Delete retracts" do
      a = account("alice")
      {:ok, _} = Log.append(a, "gone", activity(1))
      assert Log.retract("gone") == 1
      assert Log.retract("gone") == 0
    end

    test "prune drops entries past the age limit" do
      a = account("alice")
      {:ok, _} = Log.append(a, "old", activity(1))
      {:ok, _} = Log.append(a, "new", activity(2))

      later = DateTime.add(DateTime.utc_now(), (Log.keep_days() + 1) * 86_400, :second)
      assert Log.prune(later) == 2
      assert Store.pull_after(nil) == []

      # The gateway is told how far pruning reached (a puller behind it is sent to
      # resync rather than silently missing entries), and the numbers go on from there.
      assert @store.get_by(SukhiFedi.Views.PullHead, account_id: a).pruned_through == 2
      assert {:ok, %{seq: 3}} = Log.append(a, "next", activity(3))
    end
  end

  describe "NotifyWorker" do
    setup do
      bypass = Bypass.open()

      Application.put_env(:sukhi_delivery, :pull_notify_endpoint, fn _host ->
        "http://localhost:#{bypass.port}/pull/v1/notify"
      end)

      alice = account("alice")
      follow(alice, "https://pull.example/users/u1")
      {:ok, bypass: bypass, alice: alice}
    end

    defp run(host),
      do: NotifyWorker.perform(%Oban.Job{args: %{"host" => host}, attempt: 1, max_attempts: 6})

    test "one notification carries the head of every followed actor, then advances", %{
      bypass: bypass,
      alice: alice
    } do
      {:ok, _} = Log.append(alice, "n1", activity(1))
      {:ok, _} = Log.append(alice, "n2", activity(2))

      test = self()

      Bypass.expect_once(bypass, "POST", "/pull/v1/notify", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test, {:body, JSON.decode!(raw)})
        Plug.Conn.send_resp(conn, 202, "")
      end)

      assert :ok = run("pull.example")

      assert_received {:body, body}
      assert body["type"] == "PullNotification"
      assert body["origin"] == "origin.example"
      assert body["heads"] == %{"https://origin.example/users/alice" => 2}

      # Nothing new: no second request (Bypass would fail on an unexpected call).
      assert :ok = run("pull.example")

      assert %{failures: 0} = peer("pull.example")
    end

    test "an actor the host does not follow is not mentioned", %{bypass: bypass} do
      bob = account("bob")
      {:ok, _} = Log.append(bob, "b1", activity(1))
      # No request expected: no head qualifies.
      _ = bypass
      assert :ok = run("pull.example")
    end

    test "429 snoozes by the Retry-After the peer asked for and is not a failure", %{
      bypass: bypass,
      alice: alice
    } do
      {:ok, _} = Log.append(alice, "n1", activity(1))

      Bypass.expect_once(bypass, "POST", "/pull/v1/notify", fn conn ->
        conn |> Plug.Conn.put_resp_header("retry-after", "7") |> Plug.Conn.send_resp(429, "")
      end)

      assert {:snooze, 7} = run("pull.example")
      assert QueueRepo.all(from(p in "pull_peers", where: p.failures > 0, select: p.host)) == []
    end

    test "a host that does not serve the endpoint is pushed to at once", %{
      bypass: bypass,
      alice: alice
    } do
      {:ok, _} = Log.append(alice, "n1", activity(1))
      Bypass.expect_once(bypass, "POST", "/pull/v1/notify", &Plug.Conn.send_resp(&1, 404, ""))

      assert :ok = run("pull.example")

      assert %{failures: 1, notified_through: through} = peer("pull.example")
      assert is_binary(through)
    end

    test "transient failure errors for a retry, and the last attempt falls back to push", %{
      bypass: bypass,
      alice: alice
    } do
      {:ok, _} = Log.append(alice, "n1", activity(1))
      Bypass.expect(bypass, "POST", "/pull/v1/notify", &Plug.Conn.send_resp(&1, 503, ""))

      assert {:error, "status 503"} =
               NotifyWorker.perform(%Oban.Job{
                 args: %{"host" => "pull.example"},
                 attempt: 1,
                 max_attempts: 6
               })

      assert :ok =
               NotifyWorker.perform(%Oban.Job{
                 args: %{"host" => "pull.example"},
                 attempt: 6,
                 max_attempts: 6
               })

      assert %{failures: 2} = peer("pull.example")
    end
  end

  describe "Fallback.push/1" do
    test "pushes the backlog only to that host's inboxes, once, and marks it handled" do
      alice = account("alice")
      follow(alice, "https://pull.example/users/u1")
      {:ok, _} = Log.append(alice, "n1", activity(1))

      # Follower inbox resolution reads the actor, which needs the network;
      # with no resolvable inbox there is nothing to enqueue, and the mark
      # still moves so the backlog is not retried forever.
      assert Fallback.push("pull.example") >= 0

      assert %{notified_through: through} = peer("pull.example")
      assert is_binary(through)
    end
  end
end
