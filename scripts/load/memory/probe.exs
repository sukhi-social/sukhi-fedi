# SPDX-License-Identifier: AGPL-3.0-or-later
#
# One line of JSON: where this node's memory is now, in MiB. Run inside the
# node (`rpc`, not `eval`), by memory.sh.
#
# `ghc` is exact (GHC reserves its heap at 0x4200000000), `beam_carriers` is
# what the BEAM's allocators hold from the system (more than
# `:erlang.memory/0` says: the slack is in it). What is left, `other_anon`,
# is Racket, redb's page cache, malloc and the thread stacks: the kernel does
# not tell those apart, so compare two runs that differ in one of them.
label = System.get_env("PROBE_LABEL") || "probe"
mib = fn b -> Float.round(b / 1_048_576, 1) end

status =
  File.read!("/proc/self/status")
  |> String.split("\n")
  |> Enum.flat_map(fn l ->
    case Regex.run(~r/^(VmRSS|VmHWM|RssAnon|RssFile|Threads|VmSwap):\s+(\d+)/, l) do
      [_, k, "" <> n] -> [{k, String.to_integer(n)}]
      _ -> []
    end
  end)
  |> Map.new()

# smaps: {start address, path, rss kB, anonymous kB}
maps =
  File.read!("/proc/self/smaps")
  |> String.split("\n", trim: true)
  |> Enum.reduce([], fn line, acc ->
    case Regex.run(~r/^([0-9a-f]+)-[0-9a-f]+ \S+ \S+ \S+ \S+\s*(.*)$/, line) do
      [_, from, path] ->
        [{String.to_integer(from, 16), path, 0, 0} | acc]

      nil ->
        [{a, p, r, n} | t] = acc

        case Regex.run(~r/^(Rss|Anonymous):\s+(\d+) kB/, line) do
          [_, "Rss", v] -> [{a, p, String.to_integer(v), n} | t]
          [_, "Anonymous", v] -> [{a, p, r, String.to_integer(v)} | t]
          nil -> acc
        end
    end
  end)

ghc? = fn a -> a >= 0x4200000000 and a < 0x14200000000 end
kb = fn list, i -> list |> Enum.map(&elem(&1, i)) |> Enum.sum() |> Kernel.*(1024) end
{ghc, rest} = Enum.split_with(maps, &ghc?.(elem(&1, 0)))
{files, anon} = Enum.split_with(rest, &String.starts_with?(elem(&1, 1), "/"))

carriers =
  for a <- :erlang.system_info(:alloc_util_allocators), reduce: 0 do
    sum ->
      case :erlang.system_info({:allocator_sizes, a}) do
        l when is_list(l) ->
          Enum.reduce(l, sum, fn {:instance, _, kinds}, s ->
            Enum.reduce(kinds, s, fn
              {k, props}, s when k in [:mbcs, :sbcs, :mbcs_pool] ->
                case List.keyfind(props, :carriers_size, 0) do
                  nil -> s
                  t -> s + elem(t, 1)
                end

              _, s ->
                s
            end)
          end)

        _ ->
          sum
      end
  end

mem = Map.new(:erlang.memory())
w = :erlang.system_info(:wordsize)

ets =
  for t <- :ets.all(), n = :ets.info(t, :memory), is_integer(n) do
    {inspect(:ets.info(t, :name)), n * w, :ets.info(t, :size)}
  end
  |> Enum.sort_by(&elem(&1, 1), :desc)
  |> Enum.take(6)
  |> Enum.map(fn {n, b, c} -> [n, mib.(b), c] end)

procs =
  for p <- Process.list(), i = Process.info(p, [:memory, :registered_name, :initial_call, :dictionary]) do
    name = if i[:registered_name] in [[], nil], do: i[:dictionary][:"$initial_call"] || i[:initial_call], else: i[:registered_name]
    {inspect(name), i[:memory]}
  end
  |> Enum.sort_by(&elem(&1, 1), :desc)
  |> Enum.take(5)
  |> Enum.map(fn {n, b} -> [n, mib.(b)] end)

rss = status["VmRSS"] * 1024
ghc_b = kb.(ghc, 3)
anon_b = kb.(rest, 3)

cg = fn f -> case File.read("/sys/fs/cgroup/" <> f) do {:ok, s} -> s; _ -> "" end end
stat = for l <- String.split(cg.("memory.stat"), "\n"), [k, v] <- [String.split(l, " ")], k in ["anon", "file", "kernel"], into: %{}, do: {"cg_" <> k, mib.(String.to_integer(v))}

%{
  label: label,
  rss: mib.(rss),
  hwm: mib.(status["VmHWM"] * 1024),
  rss_file: mib.(status["RssFile"] * 1024),
  threads: status["Threads"],
  beam_total: mib.(mem.total),
  beam_carriers: mib.(carriers),
  beam: Map.new(mem, fn {k, v} -> {k, mib.(v)} end),
  ghc: mib.(ghc_b),
  other_anon: mib.(max(anon_b - carriers, 0)),
  files: files |> Enum.group_by(&Path.basename(elem(&1, 1)), &elem(&1, 2)) |> Enum.map(fn {k, v} -> [k, mib.(Enum.sum(v) * 1024)] end) |> Enum.sort_by(&List.last/1, :desc) |> Enum.take(5),
  anon_top: anon |> Enum.sort_by(&elem(&1, 3), :desc) |> Enum.take(6) |> Enum.map(fn {a, p, _, n} -> [Integer.to_string(a, 16), p, mib.(n * 1024)] end),
  ets: ets,
  procs: procs
}
|> Map.merge(stat)
|> JSON.encode!()
|> then(&IO.puts("PROBE " <> &1))
