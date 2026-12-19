# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.EphemeralTest do
  # Typing, receipts and the read marker through the endpoints, and what
  # /sync says of them: the store is empty for each test, as in
  # SukhiFedi.Matrix.ClientTest.
  use SukhiFedi.ViewsCase, async: false

  alias SukhiFedi.Matrix.{Client, Room, ServerKeys}
  alias SukhiFedi.Matrix.Client.{AccountData, Auth, Ephemeral}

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

  # ── helpers ─────────────────────────────────────────────────────────────

  defp room!(who, invite) do
    body = if invite == [], do: %{}, else: %{"invite" => Enum.map(invite, & &1.user_id)}
    assert {200, %{"room_id" => room_id}} = Client.create_room(who, body)
    for guest <- invite, do: assert({200, _} = Client.join(guest, room_id))
    room_id
  end

  defp say!(who, room_id, text) do
    txn = "t" <> Integer.to_string(System.unique_integer([:positive]))
    assert {200, %{"event_id" => event_id}} = Client.send_event(who, room_id, "m.room.message", txn, %{"msgtype" => "m.text", "body" => text})
    event_id
  end

  defp sync!(who, since \\ nil) do
    assert {200, body} = Client.sync(who, if(since, do: %{"since" => since}, else: %{}))
    body
  end

  defp ephemeral(body, room_id), do: get_in(body, ["rooms", "join", room_id, "ephemeral", "events"])

  defp typing(body, room_id) do
    for %{"type" => "m.typing", "content" => %{"user_ids" => users}} <- ephemeral(body, room_id) || [], do: users
  end

  defp receipts(body, room_id) do
    for %{"type" => "m.receipt", "content" => content} <- ephemeral(body, room_id) || [], do: content
  end

  # ── typing ──────────────────────────────────────────────────────────────

  test "who is typing comes to the room's members, and that they stopped" do
    room_id = room!(@alice, [@bob])
    first = sync!(@bob)
    assert typing(first, room_id) == []

    assert {200, %{}} = Ephemeral.typing(@alice, room_id, @alice.user_id, %{"typing" => true, "timeout" => 30_000})
    second = sync!(@bob, first["next_batch"])
    assert typing(second, room_id) == [[@alice.user_id]]
    # a first sync shows who is typing now
    assert typing(sync!(@bob), room_id) == [[@alice.user_id]]

    # nothing changed since: the room does not come again
    assert typing(sync!(@bob, second["next_batch"]), room_id) == []

    assert {200, %{}} = Ephemeral.typing(@alice, room_id, @alice.user_id, %{"typing" => false})
    third = sync!(@bob, second["next_batch"])
    assert typing(third, room_id) == [[]]
  end

  test "a typing notice that ran out comes as stopped" do
    room_id = room!(@alice, [@bob])
    first = sync!(@bob)

    assert {200, %{}} = Ephemeral.typing(@alice, room_id, @alice.user_id, %{"typing" => true, "timeout" => 50})
    second = sync!(@bob, first["next_batch"])
    assert typing(second, room_id) == [[@alice.user_id]]

    Process.sleep(80)
    assert typing(sync!(@bob, second["next_batch"]), room_id) == [[]]
  end

  test "one says only that they themselves are typing, in a room they are in" do
    room_id = room!(@alice, [@bob])

    assert {403, %{"errcode" => "M_FORBIDDEN"}} = Ephemeral.typing(@alice, room_id, @bob.user_id, %{"typing" => true})
    assert {403, %{"errcode" => "M_FORBIDDEN"}} = Ephemeral.typing(@carol, room_id, @carol.user_id, %{"typing" => true})
    assert {404, %{"errcode" => "M_NOT_FOUND"}} = Ephemeral.typing(@alice, "!nope:sukhi.social", @alice.user_id, %{"typing" => true})
    assert {400, %{"errcode" => "M_BAD_JSON"}} = Ephemeral.typing(@alice, room_id, @alice.user_id, %{"typing" => "yes"})

    assert {400, %{"errcode" => "M_INVALID_PARAM"}} =
             Ephemeral.typing(@alice, room_id, @alice.user_id, %{"typing" => true, "timeout" => -1})
  end

  test "a waiting sync is woken by someone typing" do
    room_id = room!(@alice, [@bob])
    first = sync!(@bob)
    me = self()

    waiting =
      Task.async(fn ->
        send(me, :waiting)
        Client.sync(@bob, %{"since" => first["next_batch"], "timeout" => "5000"})
      end)

    assert_receive :waiting
    Process.sleep(100)
    assert {200, _} = Ephemeral.typing(@alice, room_id, @alice.user_id, %{"typing" => true})

    assert {200, body} = Task.await(waiting, 6000)
    assert typing(body, room_id) == [[@alice.user_id]]
  end

  # ── receipts ────────────────────────────────────────────────────────────

  test "a read receipt comes to the room's members, and only moves forward" do
    room_id = room!(@alice, [@bob])
    one = say!(@bob, room_id, "one")
    two = say!(@bob, room_id, "two")
    first = sync!(@bob)

    assert {200, %{}} = Ephemeral.receipt(@alice, room_id, "m.read", two, %{})
    second = sync!(@bob, first["next_batch"])
    assert [%{^two => %{"m.read" => %{"@alice:sukhi.social" => %{"ts" => ts}}}}] = receipts(second, room_id)
    assert is_integer(ts)

    # an earlier event is behind the receipt kept: nothing changes
    assert {200, %{}} = Ephemeral.receipt(@alice, room_id, "m.read", one, %{})
    assert receipts(sync!(@bob, second["next_batch"]), room_id) == []

    # and a first sync shows the receipts as they stand
    assert [%{^two => %{"m.read" => %{"@alice:sukhi.social" => _}}}] = receipts(sync!(@bob), room_id)
  end

  test "a receipt in a thread is kept apart from the room's" do
    room_id = room!(@alice, [@bob])
    one = say!(@bob, room_id, "one")
    two = say!(@bob, room_id, "two")

    assert {200, %{}} = Ephemeral.receipt(@alice, room_id, "m.read", two, %{})
    assert {200, %{}} = Ephemeral.receipt(@alice, room_id, "m.read", one, %{"thread_id" => "main"})

    assert [content] = receipts(sync!(@bob), room_id)
    assert %{"ts" => _} = read_two = content[two]["m.read"][@alice.user_id]
    refute Map.has_key?(read_two, "thread_id")
    assert %{"thread_id" => "main"} = content[one]["m.read"][@alice.user_id]
  end

  test "a private receipt comes only to its owner" do
    room_id = room!(@alice, [@bob])
    one = say!(@bob, room_id, "one")
    bob_first = sync!(@bob)
    alice_first = sync!(@alice)

    assert {200, %{}} = Ephemeral.receipt(@alice, room_id, "m.read.private", one, %{})

    assert receipts(sync!(@bob, bob_first["next_batch"]), room_id) == []
    assert receipts(sync!(@bob), room_id) == []

    assert [%{^one => %{"m.read.private" => %{"@alice:sukhi.social" => _}}}] =
             receipts(sync!(@alice, alice_first["next_batch"]), room_id)
  end

  test "a receipt is for an event of a room one is in" do
    room_id = room!(@alice, [@bob])
    other = room!(@carol, [])
    one = say!(@bob, room_id, "one")
    elsewhere = say!(@carol, other, "elsewhere")

    assert {404, %{"errcode" => "M_NOT_FOUND"}} = Ephemeral.receipt(@alice, room_id, "m.read", elsewhere, %{})
    assert {404, %{"errcode" => "M_NOT_FOUND"}} = Ephemeral.receipt(@alice, room_id, "m.read", "$nope", %{})
    assert {403, %{"errcode" => "M_FORBIDDEN"}} = Ephemeral.receipt(@carol, room_id, "m.read", one, %{})
    assert {400, %{"errcode" => "M_INVALID_PARAM"}} = Ephemeral.receipt(@alice, room_id, "m.seen", one, %{})

    assert {400, %{"errcode" => "M_INVALID_PARAM"}} =
             Ephemeral.receipt(@alice, room_id, "m.read", one, %{"thread_id" => "elsewhere"})

    assert {400, %{"errcode" => "M_INVALID_PARAM"}} =
             Ephemeral.receipt(@alice, room_id, "m.fully_read", one, %{"thread_id" => "main"})
  end

  test "a room one joins comes with the receipts made before" do
    room_id = room!(@alice, [])
    one = say!(@alice, room_id, "one")
    assert {200, %{}} = Ephemeral.receipt(@alice, room_id, "m.read", one, %{})

    first = sync!(@bob)
    assert {200, _} = Client.invite(@alice, room_id, %{"user_id" => @bob.user_id})
    assert {200, _} = Client.join(@bob, room_id)

    assert [%{^one => %{"m.read" => %{"@alice:sukhi.social" => _}}}] = receipts(sync!(@bob, first["next_batch"]), room_id)
  end

  # ── the read marker ─────────────────────────────────────────────────────

  test "read markers: the marker is room account data, the receipts are receipts" do
    room_id = room!(@alice, [@bob])
    one = say!(@bob, room_id, "one")
    two = say!(@bob, room_id, "two")
    first = sync!(@alice)

    assert {200, %{}} = Ephemeral.read_markers(@alice, room_id, %{"m.fully_read" => one, "m.read" => two})
    assert {200, %{"event_id" => ^one}} = AccountData.get(@alice, @alice.user_id, room_id, "m.fully_read")

    next = sync!(@alice, first["next_batch"])

    assert [%{"type" => "m.fully_read", "content" => %{"event_id" => ^one}}] =
             next["rooms"]["join"][room_id]["account_data"]["events"]

    assert [%{^two => %{"m.read" => %{"@alice:sukhi.social" => _}}}] = receipts(next, room_id)

    # the marker by itself, through the receipt endpoint
    assert {200, %{}} = Ephemeral.receipt(@alice, room_id, "m.fully_read", two, %{})
    assert {200, %{"event_id" => ^two}} = AccountData.get(@alice, @alice.user_id, room_id, "m.fully_read")
  end

  test "read markers: one that is not right keeps none" do
    room_id = room!(@alice, [@bob])
    one = say!(@bob, room_id, "one")

    assert {404, %{"errcode" => "M_NOT_FOUND"}} =
             Ephemeral.read_markers(@alice, room_id, %{"m.fully_read" => one, "m.read" => "$nope"})

    assert {404, _} = AccountData.get(@alice, @alice.user_id, room_id, "m.fully_read")
    assert receipts(sync!(@bob), room_id) == []

    assert {400, %{"errcode" => "M_INVALID_PARAM"}} = Ephemeral.read_markers(@alice, room_id, %{"m.read" => 1})
  end
end
