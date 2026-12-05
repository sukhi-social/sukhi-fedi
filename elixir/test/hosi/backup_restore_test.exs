# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Hosi.BackupRestoreTest do
  # Back up a live store, restore it somewhere else, count what came back.
  use ExUnit.Case, async: false

  import Ecto.Query
  import SukhiFedi.HosiCase, only: [account!: 0]
  alias SukhiFedi.Repo
  alias SukhiFedi.Views.Note
  alias SukhiFedi.Maintenance.Backup
  alias SukhiFedi.Store.Config

  @moduletag :hosi
  @moduletag timeout: 120_000

  setup do
    {:ok, _} = Application.ensure_all_started(:ecto)
    tmp = Path.join(System.tmp_dir!(), "sukhi_restore_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)

    {:ok, tmp: tmp, java: System.get_env("HOSI_JAVA", "java"), jar: System.fetch_env!("HOSI_JAR")}
  end

  # The store as the application opens it: `<DATALEVIN_DIR>/ecto_hosi`.
  defp open!(data_dir, ctx) do
    start_supervised!(
      {Repo,
       dir: Path.join(data_dir, "ecto_hosi"), open: %{config: %{khana: [:jvm, ctx.java, ctx.jar]}}}
    )
  end

  defp close!, do: :ok = stop_supervised!(Repo)

  defp note!(author, content) do
    %Note{}
    |> Note.changeset(%{account_id: author.id, content: content})
    |> Repo.insert!()
  end

  # Restore as docs/OPS_DRAIN_BACKUP.ja.md §6 says: the copy's `datalevin/` becomes DATALEVIN_DIR.
  defp restore!(backup, to, ctx) do
    File.cp_r!(Path.join(backup, "datalevin"), to)
    open!(to, ctx)
  end

  defp backup!(data, tmp, opts \\ []) do
    assert {:ok, %{dir: dir}} =
             Backup.run(
               [
                 root: Path.join(tmp, "backups"),
                 config: %Config{dir: data},
                 manifest: &File.write(&1, "{}")
               ] ++ opts
             )

    dir
  end

  test "a backup of a running store restores every record", %{tmp: tmp} = ctx do
    data = Path.join(tmp, "data")
    open!(data, ctx)
    author = account!()
    notes = for i <- 1..20, do: note!(author, "note #{i}")
    Repo.delete!(hd(notes))

    backup = backup!(data, tmp)
    note!(author, "after the backup")
    close!()

    restore!(backup, Path.join(tmp, "restored"), ctx)

    assert Repo.aggregate(Note, :count) == 19
    assert Repo.get(Note, hd(notes).id) == nil
    assert Repo.get!(Note, List.last(notes).id).content == "note 20"
    assert note!(author, "new").id > List.last(notes).id
    close!()
  end

  # More events than one tail holds (10,000), written while the copy is taken.
  test "writes go on during a backup, and the copy holds a prefix of them", %{tmp: tmp} = ctx do
    data = Path.join(tmp, "data")
    open!(data, ctx)
    author = account!()
    for i <- 1..2_500, do: note!(author, "old #{i}")

    writer =
      Task.async(fn ->
        for i <- 1..1_500, do: note!(author, "during #{i}").id
      end)

    backups =
      for second <- 1..5 do
        backup!(data, tmp,
          keep: nil,
          now: fn -> DateTime.add(~U[2026-01-01 00:00:00Z], second) end
        )
      end

    during = Task.await(writer, 60_000)
    close!()

    for {backup, n} <- Enum.with_index(backups) do
      restore!(backup, Path.join(tmp, "restored#{n}"), ctx)
      ids = MapSet.new(Repo.all(from(note in Note, select: note.id)))
      here = Enum.take_while(during, &MapSet.member?(ids, &1))

      assert MapSet.size(ids) == 2_500 + length(here)
      assert Hosi.verify(Repo.Conn) == {:ok, []}
      close!()
    end
  end
end
