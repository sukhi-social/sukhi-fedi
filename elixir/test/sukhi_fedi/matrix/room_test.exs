# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.RoomTest do
  # Rooms among this server's own users (stage 2): made, joined, written in
  # and redacted through the room's process, kept in a store that is empty
  # for each test. Signed with the spec's appendix key.
  use SukhiFedi.ViewsCase, async: false

  alias Polyjuice.Util.Ed25519.SigningKey
  alias SukhiFedi.Matrix.{Room, Store}
  alias SukhiFedi.Matrix.Room.Events

  @alice "@alice:sukhi.social"
  @bob "@bob:sukhi.social"
  @carol "@carol:sukhi.social"

  setup do
    for child <- Room.children(), do: start_supervised!(child)
    :ok
  end

  defp signer do
    fn -> {"sukhi.social", SigningKey.from_base64("YJDBA9Xnr2sVqXD9Vj7XVUnmFZcZrlw8Md7kMW+3XA1", "1")} end
  end

  defp create!(opts) do
    {:ok, room_id} = Room.create(@alice, Keyword.put(opts, :signer, signer()))
    room_id
  end

  defp post(room_id, sender, type, content, key \\ nil) do
    fields = %{"type" => type, "sender" => sender, "content" => content}
    fields = if key, do: Map.put(fields, "state_key", key), else: fields
    Room.submit(room_id, fields, signer())
  end

  defp join(room_id, user), do: post(room_id, user, "m.room.member", %{"membership" => "join"}, user)
  defp say(room_id, user, body), do: post(room_id, user, "m.room.message", %{"msgtype" => "m.text", "body" => body})

  test "a new room (version 12) is named by its create event and starts with its state" do
    room_id = create!(name: "お茶会", invite: [@bob])

    "!" <> hash = room_id
    refute String.contains?(hash, ":")
    assert Store.room(room_id).version == "12"

    state = Store.state(room_id)
    assert state[{"m.room.create", ""}]["event_id"] == "$" <> hash
    assert state[{"m.room.member", @alice}]["content"]["membership"] == "join"
    assert state[{"m.room.member", @bob}]["content"]["membership"] == "invite"
    assert state[{"m.room.join_rules", ""}]["content"]["join_rule"] == "invite"
    assert state[{"m.room.name", ""}]["content"]["name"] == "お茶会"
    # the creator's power is above any number from version 12, so not written
    assert state[{"m.room.power_levels", ""}]["content"]["users"] == %{}
    assert state[{"m.room.member", @alice}]["room_id"] == room_id
  end

  test "before version 12 the room ID is made here, on this server" do
    room_id = create!(version: "11", preset: "public_chat")
    assert room_id =~ ~r/^![A-Za-z]{18}:sukhi\.social$/
    state = Store.state(room_id)
    assert state[{"m.room.power_levels", ""}]["content"]["users"] == %{@alice => 100}
    assert state[{"m.room.join_rules", ""}]["content"]["join_rule"] == "public"
  end

  test "versions this server does not make rooms in are refused" do
    assert {:error, :unsupported_version} = Room.create(@alice, version: "1", signer: signer())
  end

  test "each event follows the one before; only members may speak" do
    room_id = create!(invite: [@bob])

    assert {:error, :forbidden} = say(room_id, @bob, "まだ")
    assert {:ok, joined} = join(room_id, @bob)
    assert {:ok, said} = say(room_id, @bob, "こんにちは")

    latest = Store.latest(room_id)
    assert latest["event_id"] == said
    assert latest["prev_events"] == [joined]
    assert latest["depth"] == Store.event(joined).depth + 1
    assert Store.joined_rooms(@bob) == [room_id]

    # invite-only: someone not invited may not join
    assert {:error, :forbidden} = join(room_id, @carol)
  end

  test "the events name what authorises them" do
    room_id = create!(invite: [@bob])
    {:ok, joined} = join(room_id, @bob)
    {:ok, state} = Room.state(room_id)
    auth = Store.event(joined).pdu["auth_events"]

    for key <- [{"m.room.power_levels", ""}, {"m.room.join_rules", ""}] do
      assert state[key]["event_id"] in auth
    end

    # version 12 leaves the create event out
    refute state[{"m.room.create", ""}]["event_id"] in auth
    assert Events.auth_events("11", Store.event(joined).pdu, state) |> length() == 4
  end

  test "a redaction takes out what its sender may take out" do
    room_id = create!(invite: [@bob])
    {:ok, _} = join(room_id, @bob)
    {:ok, alices} = say(room_id, @alice, "ないしょ")
    {:ok, bobs} = say(room_id, @bob, "まちがい")

    # bob may take out his own, not alice's (redact needs 50)
    {:ok, _} = post(room_id, @bob, "m.room.redaction", %{"redacts" => alices})
    assert Store.event(alices).pdu["content"]["body"] == "ないしょ"
    {:ok, _} = post(room_id, @bob, "m.room.redaction", %{"redacts" => bobs})
    assert Store.event(bobs).pdu["content"] == %{}

    # the creator may take out anyone's
    {:ok, redaction} = post(room_id, @alice, "m.room.redaction", %{"redacts" => alices})
    kept = Store.event(alices).pdu
    assert kept["content"] == %{}
    assert kept["unsigned"]["redacted_because"]["event_id"] == redaction
  end

  test "a room's process starts again from the store" do
    room_id = create!([])
    {:ok, _} = say(room_id, @alice, "1")
    [{pid, _}] = Registry.lookup(SukhiFedi.Matrix.RoomRegistry, room_id)
    :ok = GenServer.stop(pid)
    wait_until(fn -> Registry.lookup(SukhiFedi.Matrix.RoomRegistry, room_id) == [] end)

    assert {:ok, two} = say(room_id, @alice, "2")
    assert Store.latest(room_id)["event_id"] == two
  end

  defp wait_until(fun, tries \\ 50) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("still waiting")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end

  test "a room that is not here has no process" do
    assert {:error, :not_found} = say("!nowhere:sukhi.social", @alice, "?")
  end
end
