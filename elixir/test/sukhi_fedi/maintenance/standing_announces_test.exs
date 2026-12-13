# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Maintenance.StandingAnnouncesTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.Maintenance.RebuildFromArchive

  @alice "https://remote.example/users/alice"
  @bob "https://remote.example/users/bob"
  @note "https://author.example/notes/1"

  defp at(minute), do: DateTime.new!(~D[2026-12-01], Time.new!(12, minute, 0), "Etc/UTC")

  defp announce(id, actor \\ @alice, note \\ @note),
    do: %{"type" => "Announce", "id" => id, "actor" => actor, "object" => note}

  defp undo(object, actor \\ @alice), do: %{"type" => "Undo", "actor" => actor, "object" => object}

  test "with no Undo, each boost stands, oldest first" do
    a = announce("https://remote.example/a/1")
    b = announce("https://remote.example/b/1", @bob)

    assert RebuildFromArchive.standing_announces([{at(2), b}, {at(1), a}], []) == [a, b]
  end

  test "a later Undo naming the Announce removes it" do
    a = announce("https://remote.example/a/1")

    assert RebuildFromArchive.standing_announces([{at(1), a}], [{at(2), undo(a)}]) == []
    assert RebuildFromArchive.standing_announces([{at(1), a}], [{at(2), undo(a["id"])}]) == []
  end

  test "an Undo that names no Announce id removes the boost of the same note" do
    a = announce("https://remote.example/a/1")
    inner = %{"type" => "Announce", "object" => @note}

    assert RebuildFromArchive.standing_announces([{at(1), a}], [{at(2), undo(inner)}]) == []
  end

  test "an Undo of an older Announce leaves a newer one" do
    old = announce("https://remote.example/a/1")
    new = announce("https://remote.example/a/2")

    assert RebuildFromArchive.standing_announces(
             [{at(1), old}, {at(3), new}],
             [{at(2), undo(old)}]
           ) == [new]
  end

  test "an Undo received before the Announce, or by someone else, does not count" do
    a = announce("https://remote.example/a/1")

    assert RebuildFromArchive.standing_announces([{at(2), a}], [{at(1), undo(a)}]) == [a]
    assert RebuildFromArchive.standing_announces([{at(1), a}], [{at(2), undo(a, @bob)}]) == [a]
  end

  test "of several Announces of one note by one actor only the newest stands" do
    first = announce("https://remote.example/a/1")
    second = announce("https://remote.example/a/2")

    assert RebuildFromArchive.standing_announces([{at(3), second}, {at(1), first}], []) == [second]
  end

  test "Undos of other things are ignored" do
    a = announce("https://remote.example/a/1")
    like = %{"type" => "Like", "id" => "https://remote.example/likes/1", "object" => @note}

    assert RebuildFromArchive.standing_announces([{at(1), a}], [{at(2), undo(like)}]) == [a]
  end
end
