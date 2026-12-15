# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Legacy.ExportPgTest do
  @moduledoc """
  The lines `ExportPg` writes are the lines `Rows` reads. (Reading a real 0.4 database is the
  rehearsal's: test/integration/legacy_rehearsal_test.exs.)
  """
  use ExUnit.Case, async: true

  alias SukhiFedi.Legacy.{ExportPg, Rows}

  defp line(table, names, row), do: table |> ExportPg.edn_line(names, row) |> IO.iodata_to_binary()

  test "a row comes back as it went, NULL columns left out" do
    text = "ね \"こ\"\\ \n\ttab\r\b\f\u0001\u007f 😺 \u2028"

    row = %{
      "id" => 1,
      "username" => "nyan",
      "display_name" => text,
      "summary" => nil,
      "is_admin" => true,
      "locked" => false,
      "created_at" => 1_767_323_045_000_000,
      "birthday" => 719_527,
      "fields" => ~s([{"name": "n", "value": "v"}])
    }

    names = ~w(id username display_name summary is_admin locked created_at birthday fields)
    edn = line("accounts", names, row)

    refute edn =~ "\n"
    refute edn =~ "summary"
    assert Rows.parse!(edn, 1) == Map.delete(row, "summary")
  end

  test "a negative number (a date before 1970) is an integer" do
    assert Rows.parse!(line("accounts", ["birthday"], %{"birthday" => -3}), 1) == %{
             "birthday" => -3
           }
  end

  test "a row with every column NULL, or a value of another kind, is refused" do
    assert_raise RuntimeError, ~r/every column NULL/, fn -> line("t", ["a"], %{"a" => nil}) end
    assert_raise RuntimeError, ~r/t\.a: not an integer/, fn -> line("t", ["a"], %{"a" => 1.5}) end
  end

  test "each PostgreSQL type is read as the value rows.edn wants" do
    assert ExportPg.column_sql("id", "int8") == ~s("id")
    assert ExportPg.column_sql("ok", "bool") == ~s("ok")
    assert ExportPg.column_sql("t", "varchar") == ~s("t")
    assert ExportPg.column_sql("at", "timestamp") =~ "extract(epoch from \"at\") * 1000000"
    assert ExportPg.column_sql("at", "timestamptz") =~ "extract(epoch"
    assert ExportPg.column_sql("d", "date") =~ "719528"
    assert ExportPg.column_sql("b", "bytea") =~ "encode(\"b\", 'base64')"
    assert ExportPg.column_sql("j", "jsonb") == ~s("j"::text)
    assert ExportPg.column_sql("a", "_jsonb") == ~s(to_json("a")::text)
    assert ExportPg.column_sql("a", "_text") == ~s(to_json("a")::text)
    assert ExportPg.column_sql("n", "numeric") == ~s("n"::text)
    assert ExportPg.column_sql(~s(we"ird), "text") == ~s("we""ird")
  end

  test "the manifest sits next to rows.edn" do
    assert ExportPg.manifest_path("/import/rows.edn") == "/import/rows.manifest.json"
    assert ExportPg.manifest_path("/import/out") == "/import/out.manifest.json"
  end
end
