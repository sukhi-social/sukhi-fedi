# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Legacy.ImportTablesTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.Legacy.Import

  @moduletag :tmp_dir

  defp rows(dir, lines) do
    path = Path.join(dir, "rows.edn")
    File.write!(path, Enum.join(lines, "\n") <> "\n")
    path
  end

  test "a table that has rows and is neither moved nor left is named", %{tmp_dir: dir} do
    path =
      rows(dir, [
        ~S({:accounts/id 1 :accounts/username "a"}),
        ~S({:outbox/id 1 :outbox/status "published"}),
        ~S({:scheduled_statuses/id 9 :scheduled_statuses/params "{}"}),
        ~S({:instance_blocks/id 2 :instance_blocks/domain "x.example"})
      ])

    assert Import.unknown_tables(path) == ~w(instance_blocks scheduled_statuses)
  end

  test "moved tables and left tables are known", %{tmp_dir: dir} do
    path =
      rows(dir, [
        ~S({:accounts/id 1 :accounts/username "a"}),
        ~S({:inbound_events/id 5 :inbound_events/body "{}"}),
        ~S({:oban_jobs/id 3 :oban_jobs/state "completed"})
      ])

    assert Import.unknown_tables(path) == []
  end
end
