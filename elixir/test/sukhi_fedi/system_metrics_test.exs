# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.SystemMetricsTest do
  use ExUnit.Case, async: true

  # Run under the `--only integration` harness like the other unit tests;
  # it boots the app (and so `:os_mon`) which these readings need.
  @moduletag :integration

  alias SukhiFedi.SystemMetrics
  alias SukhiFedi.Web.Admin.Render

  # A synthetic snapshot exercising the awkward branches: a nil load slot
  # and an empty disk list (before disksup's first scan).
  @metrics %{
    cpu: 42.5,
    memory: %{total: 8_589_934_592, used: 4_294_967_296, available: 4_294_967_296},
    load: %{"1m" => 1.25, "5m" => nil, "15m" => 0.5},
    disk: [%{mount: "/", total: 107_374_182_400, used_percent: 73}],
    beam: %{total: 268_435_456, processes: 134_217_728, binary: 33_554_432},
    process: %{rss: 536_870_912, hwm: 805_306_368, outside_beam: 268_435_456}
  }

  test "snapshot/0 returns the four host sections plus the BEAM and process footprints" do
    snap = SystemMetrics.snapshot()
    assert Map.keys(snap) |> Enum.sort() == [:beam, :cpu, :disk, :load, :memory, :process]
  end

  test "process_memory/1 reads RSS from /proc and puts what the BEAM can't explain beside it" do
    case SystemMetrics.process_memory(%{total: 1024}) do
      nil ->
        refute File.exists?("/proc/self/status")

      p ->
        assert p.rss > 0
        assert p.hwm >= p.rss
        assert p.outside_beam == p.rss - 1024
    end
  end

  test "process_memory/1 floors outside_beam at zero" do
    if File.exists?("/proc/self/status") do
      assert %{outside_beam: 0} = SystemMetrics.process_memory(%{total: 1_125_899_906_842_624})
    end
  end

  test "parse_proc_status/1 reads VmRSS and VmHWM in bytes and tolerates gaps" do
    status = "Name:\tbeam.smp\nVmHWM:\t  204800 kB\nVmRSS:\t  102400 kB\nThreads:\t42\n"
    assert SystemMetrics.parse_proc_status(status) == %{rss: 104_857_600, hwm: 209_715_200}
    assert SystemMetrics.parse_proc_status("VmRSS:\tlots\n") == %{rss: nil, hwm: nil}
    assert SystemMetrics.parse_proc_status("") == %{rss: nil, hwm: nil}
  end

  test "cpu_util/0 is a non-negative float" do
    cpu = SystemMetrics.cpu_util()
    assert is_float(cpu)
    assert cpu >= 0.0
  end

  test "memory/0 reports total/used/available with used never above total" do
    mem = SystemMetrics.memory()
    assert mem.total > 0
    assert mem.used >= 0
    assert mem.used <= mem.total
  end

  test "load_avg/0 keys the three windows" do
    assert %{"1m" => _, "5m" => _, "15m" => _} = SystemMetrics.load_avg()
  end

  test "disk/0 drops the disksup 'none' placeholder and exposes byte sizes" do
    for d <- SystemMetrics.disk() do
      assert is_binary(d.mount)
      assert d.mount != "none"
      assert d.total > 0
      assert d.used_percent >= 0
    end
  end

  test "the sample template renders the snapshot, nil load slot, and disk row" do
    html = Render.render_template("system/sample.html.eex", metrics: @metrics, wt_relay: nil)

    assert html =~ "42.5"
    # memory 4096 / 8192 MiB at 50%
    assert html =~ "4096 / 8192 MiB"
    # the nil 5m load slot degrades to an em dash, not a crash
    assert html =~ "5m —"
    # disk row: GiB size and used percent
    assert html =~ "100.0 GiB"
    assert html =~ "73%"
    # process RSS card: 512 MiB resident, 256 outside the BEAM, 768 at peak
    assert html =~ "outside BEAM 256"
    assert html =~ "peak 768 MiB"
  end

  test "the sample template degrades when there is no /proc" do
    html =
      Render.render_template("system/sample.html.eex",
        metrics: Map.put(@metrics, :process, nil),
        wt_relay: nil
      )

    assert html =~ "no /proc on this host"
  end

  test "the index template embeds the live sample and the polling hook" do
    html = Render.render_template("system/index.html.eex", update: nil, metrics: @metrics, wt_relay: nil)

    assert html =~ ~s(hx-get="/admin/system/sample")
    assert html =~ "every 2s"
    # the inlined initial snapshot is present
    assert html =~ "42.5"
  end
end
