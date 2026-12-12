# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Legacy.RowsTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.Legacy.Rows

  test "a row is read as its columns, with Clojure's string escapes undone" do
    line = ~S({:notes/id 10 :notes/content "a \"b\"\\c\nd\té" :notes/sensitive false :notes/n -3})

    assert Rows.parse!(line, 1) == %{
             "id" => 10,
             "content" => "a \"b\"\\c\nd\té",
             "sensitive" => false,
             "n" => -3
           }
  end

  test "a value of another kind, or a broken string, is refused" do
    assert_raise ArgumentError, ~r/line 7/, fn -> Rows.parse!(~S({:notes/x :kw}), 7) end
    assert_raise ArgumentError, ~r/unterminated/, fn -> Rows.parse!(~S({:notes/x "ab), 1) end
    assert_raise ArgumentError, ~r/escape/, fn -> Rows.parse!(~S({:notes/x "a\q"}), 1) end
  end

  @tag :tmp_dir
  test "only the tables asked for are read, in file order", %{tmp_dir: dir} do
    path = Path.join(dir, "rows.edn")

    File.write!(path, """
    {:accounts/id 1 :accounts/username "a"}
    {:inbound_events/id 5 :inbound_events/body "{}"}
    {:notes/id 2 :notes/account_id 1}
    """)

    assert path |> Rows.stream(~w(accounts notes)) |> Enum.to_list() == [
             {"accounts", %{"id" => 1, "username" => "a"}},
             {"notes", %{"id" => 2, "account_id" => 1}}
           ]

    File.write!(path, "not a row\n")
    assert_raise ArgumentError, fn -> path |> Rows.stream(~w(notes)) |> Enum.to_list() end
  end

  @tag :tmp_dir
  test "the tables that have a row are named, whether or not they are read", %{tmp_dir: dir} do
    path = Path.join(dir, "rows.edn")

    File.write!(path, """
    {:accounts/id 1 :accounts/username "a"}
    {:scheduled_statuses/id 9 :scheduled_statuses/params "{}"}
    {:accounts/id 2 :accounts/username "b"}
    """)

    assert Rows.tables(path) == MapSet.new(~w(accounts scheduled_statuses))

    File.write!(path, "not a row\n")
    assert_raise ArgumentError, ~r/line 1/, fn -> Rows.tables(path) end
  end

  test "a column of another table in a row is refused, with the line" do
    assert_raise ArgumentError, ~r/line 3.*accounts.*notes/, fn ->
      Rows.parse!(~S({:notes/id 10 :accounts/id 20}), 3)
    end
  end
end
