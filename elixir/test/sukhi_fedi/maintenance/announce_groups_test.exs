# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Maintenance.AnnounceGroupsTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.Maintenance.RebuildFromArchive

  @alice "https://remote.example/users/alice"
  @bob "https://remote.example/users/bob"
  @note "https://author.example/notes/1"
  @other_note "https://author.example/notes/2"

  defp at(minute), do: DateTime.new!(~D[2026-12-01], Time.new!(12, minute, 0), "Etc/UTC")

  defp announce(id, actor \\ @alice, note \\ @note),
    do: %{"type" => "Announce", "id" => id, "actor" => actor, "object" => note}

  test "one group per booster and note, ordered by their newest receipt" do
    a = announce("https://remote.example/a/1")
    b = announce("https://remote.example/b/1", @bob)
    c = announce("https://remote.example/a/9", @alice, @other_note)

    assert RebuildFromArchive.announce_groups([{at(3), c}, {at(2), b}, {at(1), a}]) ==
             [[a], [b], [c]]
  end

  test "a group's receipts come newest first, so an older one is tried when a newer is not served" do
    first = announce("https://remote.example/a/1")
    second = announce("https://remote.example/a/2")
    forged = announce("https://elsewhere.example/a/3")

    assert RebuildFromArchive.announce_groups([{at(1), first}, {at(5), forged}, {at(3), second}]) ==
             [[forged, second, first]]
  end

  test "a receipt with no actor or no note is dropped" do
    a = announce("https://remote.example/a/1")

    assert RebuildFromArchive.announce_groups([
             {at(1), a},
             {at(2), Map.delete(a, "actor")},
             {at(3), Map.delete(a, "object")}
           ]) == [[a]]
  end

  test "a receipt whose object the boost handler cannot read is not in the group" do
    genuine = announce("https://remote.example/a/1")
    odd = %{announce("https://elsewhere.example/a/2") | "object" => %{"@id" => @note}}

    assert RebuildFromArchive.announce_groups([{at(1), genuine}, {at(2), odd}]) == [[genuine]]
  end
end
