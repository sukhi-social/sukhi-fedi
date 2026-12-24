# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.SystemMetrics do
  @moduledoc """
  Host-OS resource snapshot — CPU utilisation, system memory, load
  average, and disk usage — plus this OS process's memory, split into
  what the BEAM accounts for and what it does not.

  The split matters because the BEAM is not the whole of sukhi-fedi:
  hosigraph (GHC, via the libhosi NIF) and its khana (Rust, when
  `HOSI_RACKET` is set) live in the same OS process, and the BEAM's
  `:erlang.memory/0` never sees their heaps. `process.rss` is what the
  kernel charges the container for; `process.outside_beam` is the part
  the BEAM cannot explain (GHC, the khana, other NIFs, and the slack in the
  BEAM's own allocator carriers).

  The single home for "how loaded is this box". Backed by `:os_mon`
  (`:cpu_sup` / `:memsup` / `:disksup`), which on Linux reads `/proc`
  and `statvfs`. Both the public NodeInfo viewer's stats stream
  (`SukhiFedi.Web.StatsController`) and the `/admin/system` page read
  through here so the two never describe the box differently.

  `:cpu_sup.util/0` reports utilisation *since the previous call*, so
  the first reading after a quiet period covers a long window — prime it
  once (call and discard) before sampling on an interval.

  Note for containers: these are host-OS figures from the kernel, not
  cgroup limits, so on a shared box they describe the whole machine.
  """

  @doc "One full host snapshot: cpu, memory, load, disk, beam, process."
  def snapshot do
    beam = beam_memory()

    %{
      cpu: cpu_util(),
      memory: memory(),
      load: load_avg(),
      disk: disk(),
      beam: beam,
      process: process_memory(beam)
    }
  end

  @doc "CPU utilisation percent since the previous call (0.0 on error)."
  def cpu_util do
    case :cpu_sup.util() do
      n when is_number(n) -> n * 1.0
      _ -> 0.0
    end
  end

  @doc "System memory in bytes: total / used / available, swap, and the rest."
  def memory do
    data = :memsup.get_system_memory_data() |> Enum.into(%{})
    total = Map.get(data, :system_total_memory, 0)
    available = Map.get(data, :available_memory) || Map.get(data, :free_memory, 0)
    used = max(total - available, 0)

    %{
      total: total,
      used: used,
      available: available,
      free: Map.get(data, :free_memory, 0),
      buffered: Map.get(data, :buffered_memory, 0),
      cached: Map.get(data, :cached_memory, 0),
      swap_total: Map.get(data, :total_swap, 0),
      swap_free: Map.get(data, :free_swap, 0)
    }
  end

  @doc "Load averages over 1 / 5 / 15 minutes (nil per slot on error)."
  def load_avg do
    %{"1m" => load(:avg1), "5m" => load(:avg5), "15m" => load(:avg15)}
  end

  defp load(fun) do
    case apply(:cpu_sup, fun, []) do
      n when is_integer(n) -> n / 256
      _ -> nil
    end
  end

  @doc """
  Disk usage per mounted filesystem (sizes in bytes).

  `:disksup.get_disk_data/0` yields `{mount_charlist, total_kb,
  percent_used}`; the placeholder `{~c"none", 0, 0}` shows before the
  first scan finishes, so drop it. disksup rescans on a timer
  (`:disk_space_check_interval`), so these refresh slower than CPU/mem.
  """
  def disk do
    :disksup.get_disk_data()
    |> Enum.reject(fn {id, total, _pct} -> id == ~c"none" or total == 0 end)
    |> Enum.map(fn {id, total_kb, percent} ->
      %{mount: to_string(id), total: total_kb * 1024, used_percent: percent}
    end)
  end

  @doc """
  What the BEAM's allocators hand out, in bytes. Not the whole of
  sukhi-fedi: GHC and Racket in the same OS process are outside it —
  see `process_memory/1`.
  """
  def beam_memory do
    %{
      total: :erlang.memory(:total),
      processes: :erlang.memory(:processes),
      binary: :erlang.memory(:binary)
    }
  end

  @doc """
  This OS process's memory in bytes, from `/proc/self/status`:

    * `:rss` — resident now (`VmRSS`), what the container is charged for
    * `:hwm` — the highest RSS since the process started (`VmHWM`)
    * `:outside_beam` — `rss` minus the BEAM's `total`, floored at 0

  `nil` where `/proc` is not there (macOS in development).
  """
  def process_memory(beam \\ beam_memory()) do
    with {:ok, status} <- File.read("/proc/self/status"),
         %{rss: rss} = mem when is_integer(rss) <- parse_proc_status(status) do
      Map.put(mem, :outside_beam, max(rss - beam.total, 0))
    else
      _ -> nil
    end
  end

  @doc """
  Pull `VmRSS` and `VmHWM` out of a `/proc/<pid>/status` text, in bytes.
  A line that is missing or unreadable comes back `nil`.
  """
  def parse_proc_status(text) when is_binary(text) do
    fields =
      for line <- String.split(text, "\n"),
          [key, rest] <- [String.split(line, ":", parts: 2)],
          key in ["VmRSS", "VmHWM"],
          into: %{},
          do: {key, kib_to_bytes(rest)}

    %{rss: fields["VmRSS"], hwm: fields["VmHWM"]}
  end

  defp kib_to_bytes(rest) do
    case rest |> String.trim() |> String.split() do
      [n, "kB"] ->
        case Integer.parse(n) do
          {kib, ""} -> kib * 1024
          _ -> nil
        end

      _ ->
        nil
    end
  end
end
