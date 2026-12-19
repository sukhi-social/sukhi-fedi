# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.DirectoryTest do
  # Room aliases and the room directory through the endpoints: the store is
  # empty for each test, as in SukhiFedi.Matrix.ClientTest.
  use SukhiFedi.ViewsCase, async: false

  alias SukhiFedi.Matrix.{Client, Room, ServerKeys}
  alias SukhiFedi.Matrix.Client.{Auth, Directory}

  @alice %Auth{user_id: "@alice:sukhi.social", device_id: "ALICEPHONE", account: %{display_name: "Alice"}}
  @bob %Auth{user_id: "@bob:sukhi.social", device_id: "BOBLAPTOP1", account: %{}}
  @carol %Auth{user_id: "@carol:sukhi.social", device_id: "CAROLPHONE", account: %{}}

  setup do
    prev = Application.get_env(:sukhi_fedi, :domain)
    Application.put_env(:sukhi_fedi, :domain, "sukhi.social")
    :persistent_term.put({ServerKeys, :keys}, %{current: ServerKeys.new_key(), old: []})

    on_exit(fn ->
      ServerKeys.forget()
      if prev, do: Application.put_env(:sukhi_fedi, :domain, prev), else: Application.delete_env(:sukhi_fedi, :domain)
    end)

    for child <- Room.children(), do: start_supervised!(child)
    :ok
  end

  defp room!(who, body) do
    assert {200, %{"room_id" => room_id}} = Client.create_room(who, body)
    room_id
  end

  # ── aliases ─────────────────────────────────────────────────────────────

  test "a room made with an alias is found and joined by it" do
    room_id = room!(@alice, %{"room_alias_name" => "tea", "preset" => "public_chat"})

    assert {200, %{"room_id" => ^room_id, "servers" => ["sukhi.social"]}} = Directory.resolve(@bob, "#tea:sukhi.social")
    assert {200, %{"alias" => "#tea:sukhi.social"}} = Client.state_event(@alice, room_id, "m.room.canonical_alias", "")

    assert {200, %{"room_id" => ^room_id}} = Client.join(@bob, "#tea:sukhi.social")
    assert {200, %{"aliases" => ["#tea:sukhi.social"]}} = Directory.aliases(@bob, room_id)

    # the same name again is in use
    assert {400, %{"errcode" => "M_ROOM_IN_USE"}} = Client.create_room(@carol, %{"room_alias_name" => "tea"})
    assert {404, %{"errcode" => "M_NOT_FOUND"}} = Client.join(@bob, "#coffee:sukhi.social")
  end

  test "a member names a room with a free name on this server" do
    room_id = room!(@alice, %{})

    assert {200, %{}} = Directory.put_alias(@alice, "#garden:sukhi.social", %{"room_id" => room_id})
    assert {409, %{"errcode" => "M_UNKNOWN"}} = Directory.put_alias(@alice, "#garden:sukhi.social", %{"room_id" => room_id})
    assert {403, %{"errcode" => "M_FORBIDDEN"}} = Directory.put_alias(@carol, "#shed:sukhi.social", %{"room_id" => room_id})
    assert {404, %{"errcode" => "M_NOT_FOUND"}} = Directory.put_alias(@alice, "#shed:sukhi.social", %{"room_id" => "!nope:sukhi.social"})

    for bad <- ["#garden:elsewhere.example", "garden:sukhi.social", "#:sukhi.social", "#a b:sukhi.social", "#a:b:sukhi.social"] do
      assert {400, %{"errcode" => "M_INVALID_PARAM"}} = Directory.put_alias(@alice, bad, %{"room_id" => room_id}), bad
    end

    assert {400, %{"errcode" => "M_INVALID_PARAM"}} = Client.create_room(@alice, %{"room_alias_name" => "a:b"})
    assert {403, %{"errcode" => "M_FORBIDDEN"}} = Directory.aliases(@carol, room_id)
  end

  test "a name is taken away by whoever made it, or by someone with the power to" do
    room_id = room!(@alice, %{"preset" => "public_chat"})
    assert {200, _} = Client.join(@bob, room_id)
    assert {200, _} = Client.join(@carol, room_id)

    assert {200, %{}} = Directory.put_alias(@bob, "#bobs:sukhi.social", %{"room_id" => room_id})
    assert {200, %{}} = Directory.put_alias(@bob, "#bobs2:sukhi.social", %{"room_id" => room_id})

    # carol has neither made it nor the power
    assert {403, %{"errcode" => "M_FORBIDDEN"}} = Directory.delete_alias(@carol, "#bobs:sukhi.social")
    # bob made it
    assert {200, %{}} = Directory.delete_alias(@bob, "#bobs:sukhi.social")
    # alice made the room: she is above any level
    assert {200, %{}} = Directory.delete_alias(@alice, "#bobs2:sukhi.social")

    assert {404, _} = Directory.resolve(@alice, "#bobs:sukhi.social")
    assert {404, _} = Directory.delete_alias(@alice, "#bobs:sukhi.social")
    assert {200, %{"aliases" => []}} = Directory.aliases(@alice, room_id)
  end

  # ── the directory ───────────────────────────────────────────────────────

  test "a room made public is in the directory, with what it shows of itself" do
    room_id = room!(@alice, %{"visibility" => "public", "name" => "Tea", "topic" => "茶の話", "room_alias_name" => "tea"})
    _private = room!(@alice, %{"name" => "Secret"})

    assert {200, %{"visibility" => "public"}} = Directory.visibility(@bob, room_id)

    assert {200, %{"chunk" => [entry], "total_room_count_estimate" => 1}} = Directory.public_rooms(@bob, %{})

    assert entry == %{
             "room_id" => room_id,
             "name" => "Tea",
             "topic" => "茶の話",
             "canonical_alias" => "#tea:sukhi.social",
             "num_joined_members" => 1,
             "join_rule" => "public",
             "world_readable" => false,
             "guest_can_join" => false
           }
  end

  test "listing a room takes the power to set its canonical alias" do
    room_id = room!(@alice, %{"preset" => "public_chat"})
    assert {200, _} = Client.join(@bob, room_id)

    assert {200, %{"visibility" => "private"}} = Directory.visibility(@bob, room_id)
    assert {403, %{"errcode" => "M_FORBIDDEN"}} = Directory.set_visibility(@bob, room_id, %{"visibility" => "public"})
    assert {403, %{"errcode" => "M_FORBIDDEN"}} = Directory.set_visibility(@carol, room_id, %{"visibility" => "public"})
    assert {400, %{"errcode" => "M_INVALID_PARAM"}} = Directory.set_visibility(@alice, room_id, %{"visibility" => "all"})

    assert {200, %{}} = Directory.set_visibility(@alice, room_id, %{"visibility" => "public"})
    assert {200, %{"visibility" => "public"}} = Directory.visibility(@bob, room_id)
    assert {200, %{"chunk" => [%{"room_id" => ^room_id, "num_joined_members" => 2}]}} = Directory.public_rooms(@carol, %{})

    assert {200, %{}} = Directory.set_visibility(@alice, room_id, %{"visibility" => "private"})
    assert {200, %{"chunk" => []}} = Directory.public_rooms(@carol, %{})
    assert {404, _} = Directory.visibility(@alice, "!nope:sukhi.social")
  end

  test "the directory reads in pages, the fullest rooms first, and can be searched" do
    big = room!(@alice, %{"visibility" => "public", "name" => "Big tea"})
    assert {200, _} = Client.join(@bob, big)
    small = room!(@alice, %{"visibility" => "public", "name" => "Small coffee", "topic" => "beans"})

    assert {200, %{"chunk" => [%{"room_id" => ^big}], "next_batch" => next} = first} = Directory.public_rooms(@carol, %{"limit" => "1"})
    refute Map.has_key?(first, "prev_batch")

    assert {200, %{"chunk" => [%{"room_id" => ^small}], "prev_batch" => "o0"} = second} =
             Directory.public_rooms(@carol, %{"limit" => 1, "since" => next})

    refute Map.has_key?(second, "next_batch")

    assert {200, %{"chunk" => [%{"room_id" => ^small}]}} =
             Directory.public_rooms(@carol, %{"filter" => %{"generic_search_term" => "BEANS"}})

    assert {404, %{"errcode" => "M_NOT_FOUND"}} = Directory.public_rooms(@carol, %{"server" => "elsewhere.example"})
    assert {400, %{"errcode" => "M_INVALID_PARAM"}} = Directory.public_rooms(@carol, %{"since" => "x"})
    assert {400, %{"errcode" => "M_INVALID_PARAM"}} = Directory.public_rooms(@carol, %{"limit" => "0"})
  end
end
