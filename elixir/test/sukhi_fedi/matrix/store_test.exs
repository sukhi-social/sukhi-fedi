# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.StoreTest do
  # Rooms, events and the current state, on an empty store per test.
  use SukhiFedi.ViewsCase, async: false

  alias SukhiFedi.Matrix.Store

  @room "!r:sukhi.social"
  @alice "@alice:sukhi.social"
  @bob "@bob:sukhi.social"

  defp ev(id, type, sender, content, opts \\ []) do
    %{
      "event_id" => id,
      "room_id" => @room,
      "type" => type,
      "sender" => sender,
      "content" => content,
      "depth" => Keyword.get(opts, :depth, 1),
      "origin_server_ts" => 1
    }
    |> then(&if(k = opts[:key], do: Map.put(&1, "state_key", k), else: &1))
  end

  defp member(id, user, membership, depth),
    do: ev(id, "m.room.member", user, %{"membership" => membership}, key: user, depth: depth)

  defp new_room! do
    :ok =
      Store.create_room(@room, "11", @alice, [
        ev("$create", "m.room.create", @alice, %{"room_version" => "11"}, key: ""),
        member("$ma", @alice, "join", 2),
        ev("$pl", "m.room.power_levels", @alice, %{"users" => %{@alice => 100}}, key: "", depth: 3)
      ])
  end

  test "a new room keeps its events and its state" do
    new_room!()

    assert %{version: "11", creator: @alice} = Store.room(@room)
    state = Store.state(@room)
    assert Map.keys(state) |> Enum.sort() ==
             [{"m.room.create", ""}, {"m.room.member", @alice}, {"m.room.power_levels", ""}]

    assert state[{"m.room.member", @alice}]["event_id"] == "$ma"
    assert Store.latest(@room)["event_id"] == "$pl"
    assert Store.joined_rooms(@alice) == [@room]
  end

  test "a room ID is taken once" do
    new_room!()

    assert {:error, :exists} =
             Store.create_room(@room, "11", @bob, [
               ev("$c2", "m.room.create", @bob, %{"room_version" => "11"}, key: "")
             ])
  end

  test "later events move the state; the last one for a key holds it" do
    new_room!()

    :ok =
      Store.append(@room, [
        member("$bj", @bob, "join", 4),
        ev("$m1", "m.room.message", @bob, %{"body" => "hi"}, depth: 5)
      ])

    assert Enum.sort(Store.joined_rooms(@bob)) == [@room]

    :ok = Store.append(@room, [member("$bl", @bob, "leave", 6), member("$bj2", @bob, "join", 7)])
    assert Store.state(@room)[{"m.room.member", @bob}]["event_id"] == "$bj2"

    :ok = Store.append(@room, [member("$bl2", @bob, "leave", 8)])
    assert Store.joined_rooms(@bob) == []
    assert Store.joined_rooms(@alice) == [@room]
    assert map_size(Store.state(@room)) == 4
  end

  test "the stream reads forwards from a cursor, and backwards for history" do
    new_room!()
    :ok = Store.append(@room, [ev("$m1", "m.room.message", @alice, %{"body" => "1"}, depth: 4)])
    :ok = Store.append(@room, [ev("$m2", "m.room.message", @alice, %{"body" => "2"}, depth: 5)])

    all = Store.events_after([@room], nil, 10)
    assert Enum.map(all, & &1.event_id) == ~w($create $ma $pl $m1 $m2)

    cursor = Enum.at(all, 2).id
    assert Enum.map(Store.events_after([@room], cursor, 10), & &1.event_id) == ~w($m1 $m2)
    assert Enum.map(Store.events_after([@room], cursor, 1), & &1.event_id) == ~w($m1)
    assert Store.events_after([], nil, 10) == []

    assert Enum.map(Store.events_before(@room, nil, 2), & &1.event_id) == ~w($m2 $m1)
    assert Enum.map(Store.events_before(@room, Enum.at(all, 3).id, 10), & &1.event_id) ==
             ~w($pl $ma $create)
  end

  test "a redaction replaces the kept event" do
    new_room!()
    :ok = Store.append(@room, [ev("$m1", "m.room.message", @alice, %{"body" => "oops"}, depth: 4)])

    redacted = Map.put(Store.event("$m1").pdu, "content", %{})
    assert :ok = Store.redact("$m1", redacted)
    assert Store.event("$m1").pdu["content"] == %{}
    assert {:error, :not_found} = Store.redact("$none", redacted)
  end
end
