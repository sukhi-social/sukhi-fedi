# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Maintenance.BackupTest do
  # Not async: it reads the intake state for the info file.
  use ExUnit.Case, async: false

  alias SukhiFedi.Store.Config
  alias SukhiFedi.Maintenance.Backup

  setup do
    tmp = Path.join(System.tmp_dir!(), "backup-#{System.unique_integer([:positive])}")
    data = Path.join(tmp, "data")
    File.mkdir_p!(data)
    File.write!(Path.join(data, "data.mdb"), String.duplicate("x", 2048))
    File.write!(Path.join(data, ".sukhi-store.json"), ~s({"format":1}))
    on_exit(fn -> File.rm_rf!(tmp) end)

    # The store's own copy: it makes the directory and reports what it wrote.
    {:ok, calls} = Agent.start_link(fn -> [] end)

    copy = fn dir ->
      Agent.update(calls, &[dir | &1])
      File.mkdir_p!(Path.join(dir, "events"))
      File.write!(Path.join(dir, "events/tail.log"), "copied")
      {:ok, %{generation: 1, chunks: 0, bytes: 6, "last-seq": 42}}
    end

    base = [
      root: Path.join(tmp, "backups"),
      config: %Config{dir: data},
      copy: copy,
      source: fn -> data end,
      free_bytes: fn _ -> :unknown end,
      manifest: fn path -> File.write(path, ~s({"format":1})) end,
      now: fn -> ~U[2026-11-05 10:20:30Z] end
    ]

    {:ok, tmp: tmp, data: data, base: base, calls: calls}
  end

  defp calls(agent), do: agent |> Agent.get(& &1) |> Enum.reverse()

  describe "run/1" do
    test "has the store copy itself, and names the backup by its time", %{
      tmp: tmp,
      base: base,
      calls: calls
    } do
      assert {:ok, %{dir: dir, items: [item], bytes: 6}} = Backup.run(base)

      assert dir == Path.join([tmp, "backups", "20261105T102030Z"])
      assert item == %{kind: :datalevin, path: "datalevin", bytes: 6}
      assert File.read!(Path.join(dir, "datalevin/ecto_hosi/events/tail.log")) == "copied"
      assert File.read!(Path.join(dir, "datalevin/.sukhi-store.json")) == ~s({"format":1})

      # the copy is built under .partial; the rename comes last
      assert calls(calls) == [Path.join(dir <> ".partial", "datalevin/ecto_hosi")]

      info = dir |> Path.join("backup-info.json") |> File.read!() |> JSON.decode!()
      assert %{"store" => "hosi", "last_seq" => 42, "items" => [%{"kind" => "datalevin"}]} = info
      assert File.regular?(Path.join(dir, "backup-manifest.json"))

      # complete means renamed: nothing is left half-built
      assert File.ls!(Path.join(tmp, "backups")) == ["20261105T102030Z"]
    end

    test "a copy that fails leaves nothing that looks like a backup", %{tmp: tmp, base: base} do
      failing = Keyword.put(base, :copy, fn _ -> {:error, :disk_full} end)

      assert {:error, {:store_backup, :disk_full}} = Backup.run(failing)
      assert File.ls!(Path.join(tmp, "backups")) == []
    end

    test "refuses when the volume cannot hold it, before copying anything", %{
      base: base,
      calls: calls
    } do
      small = Keyword.put(base, :free_bytes, fn _ -> 100 end)

      assert {:error, {:no_space, %{need: need, free: 100}}} = Backup.run(small)
      assert need > 2048
      assert calls(calls) == []
    end

    test "a volume that cannot be read does not stop the backup", %{base: base} do
      assert {:ok, _} = Backup.run(Keyword.put(base, :free_bytes, fn _ -> :unknown end))
    end

    test "a second backup in the same second does not overwrite the first", %{base: base} do
      assert {:ok, %{dir: dir}} = Backup.run(base)
      assert {:error, {:exists, ^dir}} = Backup.run(base)
      assert File.dir?(dir)
    end

    test "only one at a time", %{base: base} do
      parent = self()

      copy = fn dir ->
        # a different process asks while this one is inside
        inner = Task.async(fn -> Backup.run(Keyword.put(base, :root, base[:root] <> "-2")) end)
        send(parent, {:inner, Task.await(inner)})
        base[:copy].(dir)
      end

      assert {:ok, _} = Backup.run(Keyword.put(base, :copy, copy))
      assert_received {:inner, {:error, :already_running}}
    end
  end

  describe "prune/2" do
    test "keeps the newest complete ones, and touches nothing that is not ours", %{tmp: tmp} do
      root = Path.join(tmp, "keep")

      for stamp <- ~w(20261101T000000Z 20261102T000000Z 20261103T000000Z 20261104T000000Z) do
        File.mkdir_p!(Path.join(root, stamp))
        File.write!(Path.join([root, stamp, "backup-info.json"]), "{}")
      end

      # not ours: a stamp-shaped directory without our info file, and other names
      File.mkdir_p!(Path.join(root, "20261001T000000Z"))
      File.mkdir_p!(Path.join(root, "photos"))
      File.write!(Path.join(root, "notes.txt"), "hi")
      # a crashed run's leftover
      File.mkdir_p!(Path.join(root, "20261105T000000Z.partial"))

      removed = Backup.prune(root, 2)

      assert Enum.sort(removed) ==
               ["20261101T000000Z", "20261102T000000Z", "20261105T000000Z.partial"]

      assert root |> File.ls!() |> Enum.sort() ==
               ["20261001T000000Z", "20261103T000000Z", "20261104T000000Z", "notes.txt", "photos"]
    end

    test "keep: nil keeps every complete backup", %{tmp: tmp} do
      root = Path.join(tmp, "all")
      File.mkdir_p!(Path.join(root, "20261101T000000Z"))
      File.write!(Path.join([root, "20261101T000000Z", "backup-info.json"]), "{}")

      assert Backup.prune(root, nil) == []
    end

    test "a root that does not exist is nothing to prune", %{tmp: tmp} do
      assert Backup.prune(Path.join(tmp, "nope"), 3) == []
    end

    test "run/1 prunes after a good backup and reports what it removed", %{tmp: tmp, base: base} do
      root = base[:root]

      for stamp <- ~w(20261101T000000Z 20261102T000000Z) do
        File.mkdir_p!(Path.join(root, stamp))
        File.write!(Path.join([root, stamp, "backup-info.json"]), "{}")
      end

      assert {:ok, %{pruned: ["20261101T000000Z"]}} = Backup.run(Keyword.put(base, :keep, 2))
      assert File.ls!(root) |> Enum.sort() == ["20261102T000000Z", "20261105T102030Z"]
      assert tmp
    end
  end
end
