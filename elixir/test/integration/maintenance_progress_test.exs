# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.MaintenanceProgressTest do
  use SukhiFedi.IntegrationCase, async: false

  alias SukhiFedi.AccountRepo

  import Ecto.Query

  @moduletag :integration

  alias SukhiFedi.Maintenance.Progress
  alias SukhiFedi.Schema.MaintenanceRun
  alias SukhiFedi.ServerActivity

  defp row(%Progress{id: id}), do: AccountRepo.get!(MaintenanceRun, id)

  test "start → map → finish が行に残る" do
    run = Progress.start("refetch_actors", :execute, 3, "fetching")
    assert %{state: "running", total: 3, done: 0, stage: "fetching"} = row(run)

    {results, run} =
      Progress.map(run, [:refetched, :skipped, :error], fn r -> r end)

    assert results == [:refetched, :skipped, :error]
    Progress.finish(run, %{refetched: 1, mode: :execute})

    assert %{state: "done", done: 3, failed: 1, finished_at: %DateTime{}} = row(run)
    assert row(run).summary == %{"refetched" => 1, "mode" => "execute"}
  end

  test "書き込みは間引かれ、finish で必ず最終値が入る" do
    run = Progress.start("x", :execute, 1000)
    run = Enum.reduce(1..500, run, fn _, run -> Progress.step(run, :ok) end)
    # 1 秒以内の連打では、行はまだ初期値のまま
    assert row(run).done == 0
    Progress.finish(run)
    assert row(run).done == 500
  end

  test "stage は直ちに書き、件数を数え直す" do
    run = Progress.start("x", :execute, 5, "one")
    run = Progress.step(run, :ok)
    run = Progress.stage(run, "two", 9)
    assert %{stage: "two", total: 9, done: 0} = row(run)
  end

  test "track は例外で failed にして再送出する" do
    assert_raise RuntimeError, "boom", fn ->
      Progress.track("x", :execute, 1, nil, fn _run -> raise "boom" end)
    end

    assert %{state: "failed", last_error: "boom"} = hd(Progress.recent(1))
  end

  test "start は 90 日より古い終了済みの行だけを掃除する" do
    old = DateTime.add(DateTime.utc_now(), -91 * 86_400, :second) |> DateTime.truncate(:second)
    gone = Progress.start("old", :execute, 1)
    Progress.finish(gone)
    kept_running = Progress.start("old_running", :execute, 1)
    AccountRepo.update_all(MaintenanceRun, set: [finished_at: old, started_at: old])
    # 古くても running のままの行は、掃除の対象にならない
    AccountRepo.update_all(from(r in MaintenanceRun, where: r.id == ^kept_running.id),
      set: [finished_at: nil]
    )

    _ = Progress.start("new", :execute, 1)

    names = AccountRepo.all(from(r in MaintenanceRun, select: r.name)) |> Enum.sort()
    assert names == ["new", "old_running"]
  end

  test "ServerActivity.snapshot: 動いている run と終わった run を分ける" do
    run = Progress.start("wipe_remote", :execute, 10, "deleting")
    done = Progress.start("refetch_actors", :execute, 1)
    Progress.finish(done)

    snap = ServerActivity.snapshot()
    assert [%{name: "wipe_remote", stale?: false}] = snap.maintenance.running
    assert [%{name: "refetch_actors"}] = snap.maintenance.ended
    refute ServerActivity.quiet?(snap)

    Progress.finish(run)
    assert ServerActivity.quiet?(ServerActivity.snapshot())
  end

  test "ServerActivity.work: 走っているものは進み具合、終わったものは一日だけ" do
    run = Progress.start("wipe_remote", :execute, 10, "deleting")
    {_, run} = Progress.map(run, 1..5, fn _ -> :ok end)
    _ = Progress.stage(run, "deleting", 10)

    broken = Progress.start("refetch_actors", :execute, 2)
    Progress.fail(broken, "boom")

    work = ServerActivity.work()

    assert [%{name: "wipe_remote", stage: "deleting", stale: false, total: 10} = r] = work.running
    assert r.percent in 0..100
    assert [%{name: "refetch_actors", state: "failed", last_error: "boom"} = e] = work.ended
    assert e.rerun_command =~ "RefetchActors"

    Progress.finish(run)
    assert %{running: []} = ServerActivity.work()

    later = DateTime.add(DateTime.utc_now(), 2 * 86_400, :second)
    assert %{ended: []} = ServerActivity.work(later)
  end

  test "ServerActivity.snapshot: キュー・outbox・失敗を読める" do
    snap = ServerActivity.snapshot()
    assert is_list(snap.queues)
    assert %{pending: 0, failed: 0} = snap.outbox
    assert snap.failures == []
  end

  test "更新の途絶えた run は stale? になる" do
    run = Progress.start("x", :execute, 1)
    old = DateTime.add(DateTime.utc_now(), -1000, :second) |> DateTime.truncate(:second)
    AccountRepo.update_all(MaintenanceRun, set: [updated_at: old])

    assert [%{stale?: true}] = ServerActivity.snapshot().maintenance.running
    _ = run
  end
end
