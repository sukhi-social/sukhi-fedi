# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.ClientTest do
  # The Client-Server API endpoints, called as SukhiFedi.Matrix.Plug calls
  # them once SukhiFedi.Matrix.Client.Auth has said who is calling. Rooms
  # live in a store that is empty for each test; the server key is a fresh
  # one held in memory, as ServerKeys holds it after its first read.
  use SukhiFedi.ViewsCase, async: false

  alias SukhiFedi.Matrix.{Client, Room, ServerKeys}
  alias SukhiFedi.Matrix.Client.Auth

  @alice %Auth{user_id: "@alice:sukhi.social", device_id: "ALICEPHONE", account: %{display_name: "Alice"}}
  @bob %Auth{user_id: "@bob:sukhi.social", device_id: "BOBLAPTOP1", account: %{display_name: nil}}
  @carol %Auth{user_id: "@carol:sukhi.social", device_id: "CAROLDESK1", account: %{}}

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

  defp room!(who, body \\ %{}) do
    assert {200, %{"room_id" => room_id}} = Client.create_room(who, body)
    room_id
  end

  defp say(who, room_id, text, txn) do
    Client.send_event(who, room_id, "m.room.message", txn, %{"msgtype" => "m.text", "body" => text})
  end

  defp bodies(events), do: for(%{"type" => "m.room.message", "content" => %{"body" => b}} <- events, do: b)

  test "whoami and versions say who and what" do
    assert {200, %{"user_id" => "@alice:sukhi.social", "device_id" => "ALICEPHONE"}} = Client.whoami(@alice)
    assert {200, %{"versions" => versions}} = Client.versions()
    assert "v1.1" in versions and "v1.15" in versions
  end

  test "auth_metadata points at sukhi's OAuth, and at registration" do
    assert {200, meta} = Client.auth_metadata()
    assert meta["issuer"] == "https://sukhi.social/"
    assert meta["authorization_endpoint"] == "https://sukhi.social/oauth/authorize"
    assert meta["registration_endpoint"] == "https://sukhi.social" <> Client.registration_path()
    assert meta["code_challenge_methods_supported"] == ["S256"]
    assert "fragment" in meta["response_modes_supported"]
  end

  test "a room is made, an invited user sees the invite, joins and talks" do
    room_id = room!(@alice, %{"name" => "お茶会", "invite" => [@bob.user_id]})

    assert {200, %{"joined_rooms" => [^room_id]}} = Client.joined_rooms(@alice)

    assert {200, sync} = Client.sync(@bob, %{})
    assert %{^room_id => %{"invite_state" => %{"events" => stripped}}} = sync["rooms"]["invite"]
    assert Enum.any?(stripped, &(&1["type"] == "m.room.name" and &1["content"]["name"] == "お茶会"))
    assert sync["rooms"]["join"] == %{}

    assert {200, %{"room_id" => ^room_id}} = Client.join(@bob, room_id)
    assert {200, %{"event_id" => "$" <> _}} = say(@bob, room_id, "こんにちは", "t1")

    assert {200, %{"joined" => joined}} = Client.joined_members(@alice, room_id)
    assert Map.keys(joined) |> Enum.sort() == [@alice.user_id, @bob.user_id]
    assert joined[@alice.user_id]["display_name"] == "Alice"
  end

  test "the same transaction sent again is the same event" do
    room_id = room!(@alice)

    assert {200, %{"event_id" => first}} = say(@alice, room_id, "一度だけ", "txn-1")
    assert {200, %{"event_id" => ^first}} = say(@alice, room_id, "一度だけ", "txn-1")

    # another device of the same user has its own transactions
    other_device = %{@alice | device_id: "ALICETABLT"}
    assert {200, %{"event_id" => second}} = say(other_device, room_id, "一度だけ", "txn-1")
    refute second == first

    assert {200, %{"chunk" => chunk}} = Client.messages(@alice, room_id, %{})
    assert bodies(chunk) == ["一度だけ", "一度だけ"]

    # the sending device learns which of its sends it was; no one else does
    mine = Enum.find(chunk, &(&1["event_id"] == first))
    assert mine["unsigned"]["transaction_id"] == "txn-1"
    theirs = Enum.find(chunk, &(&1["event_id"] == second))
    refute Map.has_key?(theirs["unsigned"], "transaction_id")
    refute Map.has_key?(mine, "hashes") or Map.has_key?(mine, "prev_events")
  end

  test "rooms are read only by their members; the rules refuse a stranger" do
    room_id = room!(@alice)

    assert {403, %{"errcode" => "M_FORBIDDEN"}} = Client.state(@carol, room_id)
    assert {403, %{"errcode" => "M_FORBIDDEN"}} = Client.messages(@carol, room_id, %{})
    assert {403, %{"errcode" => "M_FORBIDDEN"}} = say(@carol, room_id, "入れて", "t1")
    # a private room is joined only on an invite
    assert {403, %{"errcode" => "M_FORBIDDEN"}} = Client.join(@carol, room_id)
    assert {404, %{"errcode" => "M_NOT_FOUND"}} = Client.state(@alice, "!nosuchroom:sukhi.social")
  end

  test "a public room may be joined by anyone of this server" do
    room_id = room!(@alice, %{"preset" => "public_chat"})
    assert {200, _} = Client.join(@carol, room_id)
    assert {200, _} = Client.put_state(@alice, room_id, "m.room.name", "", %{"name" => "公開"})
    assert {200, %{"name" => "公開"}} = Client.state_event(@carol, room_id, "m.room.name", "")
    assert {404, _} = Client.state_event(@carol, room_id, "m.room.topic", "")
  end

  test "only users of this server can be invited, and room aliases are not served" do
    assert {403, _} = Client.create_room(@alice, %{"invite" => ["@dave:elsewhere.example"]})
    assert {400, %{"errcode" => "M_INVALID_PARAM"}} = Client.create_room(@alice, %{"invite" => "@bob:sukhi.social"})
    assert {400, %{"errcode" => "M_UNSUPPORTED_ROOM_VERSION"}} = Client.create_room(@alice, %{"room_version" => "1"})

    room_id = room!(@alice)
    assert {403, _} = Client.invite(@alice, room_id, %{"user_id" => "@dave:elsewhere.example"})
    assert {404, %{"errcode" => "M_NOT_FOUND"}} = Client.join(@alice, "#tea:sukhi.social")
  end

  test "a redaction takes the content out" do
    room_id = room!(@alice)
    {200, %{"event_id" => said}} = say(@alice, room_id, "消す", "t1")

    assert {200, %{"event_id" => _}} = Client.redact(@alice, room_id, said, "t2", %{"reason" => "まちがい"})
    assert {200, %{"chunk" => chunk}} = Client.messages(@alice, room_id, %{})
    assert %{"content" => content} = Enum.find(chunk, &(&1["event_id"] == said))
    assert content == %{}
  end

  test "messages read backwards in pages, and forwards from a page's start" do
    room_id = room!(@alice)
    for n <- 1..5, do: {200, _} = say(@alice, room_id, "m#{n}", "t#{n}")

    assert {200, %{"chunk" => page1, "end" => end1}} = Client.messages(@alice, room_id, %{"limit" => "2"})
    assert bodies(page1) == ["m5", "m4"]
    assert {200, %{"chunk" => page2}} = Client.messages(@alice, room_id, %{"limit" => "2", "from" => end1})
    assert bodies(page2) == ["m3", "m2"]

    assert {200, %{"chunk" => forward}} =
             Client.messages(@alice, room_id, %{"dir" => "f", "from" => end1, "limit" => "10"})

    assert bodies(forward) == ["m5"]

    assert {400, _} = Client.messages(@alice, room_id, %{"dir" => "x"})
    assert {400, _} = Client.messages(@alice, room_id, %{"limit" => "-1"})
    assert {400, _} = Client.messages(@alice, room_id, %{"from" => "not-a-token"})
  end

  test "sync: the first gives the rooms, the next only what came after" do
    room_id = room!(@alice)
    {200, _} = say(@alice, room_id, "はじめ", "t1")

    assert {200, first} = Client.sync(@alice, %{})
    assert %{^room_id => joined} = first["rooms"]["join"]
    assert bodies(joined["timeline"]["events"]) == ["はじめ"]
    assert joined["timeline"]["limited"] == false
    since = first["next_batch"]

    assert {200, nothing} = Client.sync(@alice, %{"since" => since})
    assert nothing["rooms"]["join"] == %{}
    assert nothing["next_batch"] == since

    {200, _} = say(@alice, room_id, "つぎ", "t2")
    assert {200, next} = Client.sync(@alice, %{"since" => since})
    assert bodies(next["rooms"]["join"][room_id]["timeline"]["events"]) == ["つぎ"]
    assert next["rooms"]["join"][room_id]["state"]["events"] == []
    assert next["next_batch"] > since
  end

  test "a long first timeline is cut, and says so" do
    room_id = room!(@alice)
    for n <- 1..25, do: {200, _} = say(@alice, room_id, "m#{n}", "t#{n}")

    assert {200, sync} = Client.sync(@alice, %{})
    timeline = sync["rooms"]["join"][room_id]["timeline"]
    assert timeline["limited"] == true
    assert length(timeline["events"]) == 20
    assert is_binary(timeline["prev_batch"])
    # the room's state is still all there, outside the timeline
    state_types = for e <- sync["rooms"]["join"][room_id]["state"]["events"], do: e["type"]
    assert "m.room.create" in state_types
  end

  test "an invite, a join and a leave each reach the next sync" do
    room_id = room!(@alice)
    {200, %{"next_batch" => since}} = Client.sync(@bob, %{})

    {200, _} = Client.invite(@alice, room_id, %{"user_id" => @bob.user_id})
    assert {200, s1} = Client.sync(@bob, %{"since" => since})
    assert Map.has_key?(s1["rooms"]["invite"], room_id)

    {200, _} = Client.join(@bob, room_id)
    assert {200, s2} = Client.sync(@bob, %{"since" => s1["next_batch"]})
    joined = s2["rooms"]["join"][room_id]
    # newly joined: the whole state comes along
    assert Enum.any?(joined["state"]["events"], &(&1["type"] == "m.room.create"))
    assert s2["rooms"]["invite"] == %{}

    {200, _} = Client.leave(@bob, room_id)
    assert {200, s3} = Client.sync(@bob, %{"since" => s2["next_batch"]})
    assert Map.has_key?(s3["rooms"]["leave"], room_id)

    assert {200, s4} = Client.sync(@bob, %{"since" => s3["next_batch"]})
    assert s4["rooms"]["leave"] == %{} and s4["rooms"]["join"] == %{}
  end

  test "a sync with nothing new waits, and wakes when the room speaks" do
    room_id = room!(@alice, %{"invite" => [@bob.user_id]})
    {200, _} = Client.join(@bob, room_id)
    {200, %{"next_batch" => since}} = Client.sync(@bob, %{})

    waiting = Task.async(fn -> Client.sync(@bob, %{"since" => since, "timeout" => "10000"}) end)
    Process.sleep(100)
    {200, _} = say(@alice, room_id, "起きて", "t1")

    assert {200, woke} = Task.await(waiting, 5_000)
    assert bodies(woke["rooms"]["join"][room_id]["timeline"]["events"]) == ["起きて"]
  end

  test "a sync with nothing new and no timeout answers at once" do
    room_id = room!(@alice)
    {200, %{"next_batch" => since}} = Client.sync(@alice, %{})
    {micros, {200, _}} = :timer.tc(fn -> Client.sync(@alice, %{"since" => since}) end)
    assert micros < 1_000_000
    assert {400, _} = Client.sync(@alice, %{"since" => since, "timeout" => "soon"})
    _ = room_id
  end

  test "filters belong to their user" do
    assert {200, %{"filter_id" => _}} = Client.put_filter(@alice, @alice.user_id)
    assert {403, _} = Client.put_filter(@alice, @bob.user_id)
    assert {403, _} = Client.get_filter(@alice, @bob.user_id)
  end

  test "capabilities list the room versions this server makes" do
    assert {200, %{"capabilities" => %{"m.room_versions" => versions}}} = Client.capabilities(@alice)
    assert versions["default"] == "12"
    assert versions["available"]["12"] == "stable"
  end
end
