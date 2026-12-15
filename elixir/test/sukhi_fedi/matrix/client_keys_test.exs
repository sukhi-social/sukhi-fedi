# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.ClientKeysTest do
  # End-to-end encryption through the endpoints, and what /sync says of it:
  # the store is empty for each test, as in SukhiFedi.Matrix.ClientTest.
  use SukhiFedi.ViewsCase, async: false

  alias Polyjuice.Util.Ed25519.SigningKey
  alias SukhiFedi.Matrix.{AccountManagement, Client, Room, ServerKeys}
  alias SukhiFedi.Matrix.Client.{Auth, Keys}

  @alice %Auth{user_id: "@alice:sukhi.social", device_id: "ALICEPHONE", account: %{display_name: "Alice"}}
  @alice_laptop %Auth{@alice | device_id: "ALICELAPTOP"}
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

  defp keypair do
    {pub, seed} = :crypto.generate_key(:eddsa, :ed25519)
    {Base.encode64(pub, padding: false), seed}
  end

  defp sign(object, user, seed, name) do
    {:ok, signed} = Polyjuice.Util.JSON.sign(object, user, SigningKey.from_base64(Base.encode64(seed, padding: false), name))
    signed
  end

  # Uploads the device's keys; gives its ed25519 pair and the keys as kept.
  defp device!(%Auth{} = who) do
    {pub, seed} = keypair()

    keys =
      %{
        "user_id" => who.user_id,
        "device_id" => who.device_id,
        "algorithms" => ["m.olm.v1.curve25519-aes-sha2", "m.megolm.v1.aes-sha2"],
        "keys" => %{"curve25519:" <> who.device_id => "curve-" <> who.device_id, "ed25519:" <> who.device_id => pub}
      }
      |> sign(who.user_id, seed, who.device_id)

    assert {200, _} = Keys.upload(who, %{"device_keys" => keys})
    %{pub: pub, seed: seed, keys: keys}
  end

  defp cross_key(user, usage) do
    {pub, seed} = keypair()
    %{pub: pub, seed: seed, key: %{"user_id" => user, "usage" => [usage], "keys" => %{"ed25519:" <> pub => pub}}}
  end

  # master, self-signing and user-signing keys, uploaded; the subkeys signed by the master
  defp cross_signing!(%Auth{user_id: user} = who) do
    master = cross_key(user, "master")
    self_signing = cross_key(user, "self_signing")
    user_signing = cross_key(user, "user_signing")

    body = %{
      "master_key" => master.key,
      "self_signing_key" => sign(self_signing.key, user, master.seed, master.pub),
      "user_signing_key" => sign(user_signing.key, user, master.seed, master.pub)
    }

    assert {200, %{}} = Keys.upload_cross_signing(who, body)
    %{master: master, self_signing: self_signing, user_signing: user_signing, body: body}
  end

  defp room!(who, invite) do
    body = if invite == [], do: %{}, else: %{"invite" => Enum.map(invite, & &1.user_id)}
    assert {200, %{"room_id" => room_id}} = Client.create_room(who, body)
    for guest <- invite, do: assert({200, _} = Client.join(guest, room_id))
    room_id
  end

  defp sync!(who, since \\ nil) do
    assert {200, body} = Client.sync(who, if(since, do: %{"since" => since}, else: %{}))
    body
  end

  # ── upload, query, claim ────────────────────────────────────────────────

  test "a device's keys are kept, and its one-time keys counted" do
    %{keys: keys} = device!(@alice)

    assert {200, %{"one_time_key_counts" => %{"signed_curve25519" => 2}}} =
             Keys.upload(@alice, %{"one_time_keys" => %{"signed_curve25519:AAAA" => %{"key" => "k1"}, "signed_curve25519:AAAB" => %{"key" => "k2"}}})

    # the same key again is nothing new; another key under the same ID is refused
    assert {200, %{"one_time_key_counts" => %{"signed_curve25519" => 2}}} =
             Keys.upload(@alice, %{"one_time_keys" => %{"signed_curve25519:AAAA" => %{"key" => "k1"}}})

    assert {400, %{"errcode" => "M_INVALID_PARAM"}} =
             Keys.upload(@alice, %{"one_time_keys" => %{"signed_curve25519:AAAA" => %{"key" => "other"}}})

    assert {200, %{"device_keys" => %{"@alice:sukhi.social" => %{"ALICEPHONE" => ^keys}}}} =
             Keys.query(@bob, %{"device_keys" => %{"@alice:sukhi.social" => []}})

    # the first sync says how many are left
    assert %{"device_one_time_keys_count" => %{"signed_curve25519" => 2}, "device_unused_fallback_key_types" => []} =
             sync!(@alice)
  end

  test "a client uploads keys only for its own device, signed by it" do
    %{keys: keys} = device!(@alice)

    assert {400, %{"errcode" => "M_INVALID_PARAM"}} = Keys.upload(@alice_laptop, %{"device_keys" => keys})
    assert {400, _} = Keys.upload(@bob, %{"device_keys" => keys})
    assert {400, _} = Keys.upload(@alice, %{"device_keys" => Map.delete(keys, "signatures")})
    assert {400, %{"errcode" => "M_INVALID_PARAM"}} = Keys.upload(@alice, %{"one_time_keys" => %{"nocolon" => "k"}})
    assert {400, %{"errcode" => "M_BAD_JSON"}} = Keys.upload(@alice, %{"one_time_keys" => ["k"]})
  end

  test "a query names the devices wanted, and another server's users are failures" do
    device!(@alice)
    device!(@alice_laptop)

    assert {200, %{"device_keys" => %{"@alice:sukhi.social" => both}}} =
             Keys.query(@bob, %{"device_keys" => %{"@alice:sukhi.social" => []}})

    assert Enum.sort(Map.keys(both)) == ["ALICELAPTOP", "ALICEPHONE"]

    assert {200, %{"device_keys" => devices, "failures" => failures}} =
             Keys.query(@bob, %{"device_keys" => %{"@alice:sukhi.social" => ["ALICEPHONE"], "@dave:elsewhere.example" => []}})

    assert Map.keys(devices["@alice:sukhi.social"]) == ["ALICEPHONE"]
    assert %{"elsewhere.example" => %{"errcode" => _}} = failures
    refute Map.has_key?(devices, "@dave:elsewhere.example")

    assert {400, %{"errcode" => "M_BAD_JSON"}} = Keys.query(@bob, %{"device_keys" => %{"@alice:sukhi.social" => "ALICEPHONE"}})
  end

  test "a one-time key is given out once; then the fallback key, which stays" do
    device!(@alice)

    assert {200, _} =
             Keys.upload(@alice, %{
               "one_time_keys" => %{"signed_curve25519:AAAA" => %{"key" => "k1"}},
               "fallback_keys" => %{"signed_curve25519:FFFF" => %{"key" => "fb", "fallback" => true}}
             })

    assert %{"device_unused_fallback_key_types" => ["signed_curve25519"]} = sync!(@alice)

    want = %{"one_time_keys" => %{"@alice:sukhi.social" => %{"ALICEPHONE" => "signed_curve25519"}}}

    assert {200, %{"one_time_keys" => %{"@alice:sukhi.social" => %{"ALICEPHONE" => %{"signed_curve25519:AAAA" => %{"key" => "k1"}}}}}} =
             Keys.claim(@bob, want)

    for _ <- 1..2 do
      assert {200, %{"one_time_keys" => %{"@alice:sukhi.social" => %{"ALICEPHONE" => %{"signed_curve25519:FFFF" => %{"key" => "fb"}}}}}} =
               Keys.claim(@bob, want)
    end

    assert %{"device_one_time_keys_count" => %{"signed_curve25519" => 0}, "device_unused_fallback_key_types" => []} =
             sync!(@alice)

    # a new fallback key is not used yet
    assert {200, _} = Keys.upload(@alice, %{"fallback_keys" => %{"signed_curve25519:GGGG" => %{"key" => "fb2"}}})
    assert %{"device_unused_fallback_key_types" => ["signed_curve25519"]} = sync!(@alice)

    # a device with no keys gives nothing; another server's user is a failure
    assert {200, %{"one_time_keys" => %{"@bob:sukhi.social" => none}, "failures" => %{"elsewhere.example" => _}}} =
             Keys.claim(@alice, %{
               "one_time_keys" => %{
                 "@bob:sukhi.social" => %{"BOBLAPTOP1" => "signed_curve25519"},
                 "@dave:elsewhere.example" => %{"D" => "signed_curve25519"}
               }
             })

    assert none == %{}
  end

  # ── cross-signing ───────────────────────────────────────────────────────

  test "cross-signing keys are set once; the same keys again are fine, others wait for the user's yes" do
    %{body: body, master: master} = cross_signing!(@alice)

    assert {200, %{}} = Keys.upload_cross_signing(@alice, body)

    other = cross_key(@alice.user_id, "master")
    assert {401, %{"flows" => flows, "params" => params, "session" => _}} =
             Keys.upload_cross_signing(@alice, %{"master_key" => other.key})

    assert %{"stages" => ["m.oauth"]} in flows
    assert params["m.oauth"]["url"] == "https://sukhi.social/settings/matrix?action=org.matrix.cross_signing_reset"

    assert {200, %{"master_keys" => %{"@alice:sukhi.social" => kept_master}, "self_signing_keys" => %{"@alice:sukhi.social" => _}} = query} =
             Keys.query(@bob, %{"device_keys" => %{"@alice:sukhi.social" => []}})

    assert kept_master == master.key
    # the user-signing key is its user's alone
    assert query["user_signing_keys"] == %{}

    assert {200, %{"user_signing_keys" => %{"@alice:sukhi.social" => _}}} =
             Keys.query(@alice, %{"device_keys" => %{"@alice:sukhi.social" => []}})
  end

  test "with the user's yes from settings, new keys replace the old, once and in time" do
    %{master: old_master, self_signing: old_self} = cross_signing!(@alice)
    master = cross_key(@alice.user_id, "master")
    self_signing = cross_key(@alice.user_id, "self_signing")

    body = %{
      "master_key" => master.key,
      "self_signing_key" => sign(self_signing.key, @alice.user_id, master.seed, master.pub)
    }

    # a yes that has run out is no yes
    AccountManagement.approve_reset(@alice.user_id, System.system_time(:millisecond) - AccountManagement.window_ms() - 1)
    assert {401, _} = Keys.upload_cross_signing(@alice, body)

    AccountManagement.approve_reset(@alice.user_id)
    assert AccountManagement.reset_until(@alice.user_id) != nil

    # a request that is wrong anyway does not use the yes
    unsigned = %{"master_key" => master.key, "self_signing_key" => self_signing.key}
    assert {400, %{"errcode" => "M_INVALID_SIGNATURE"}} = Keys.upload_cross_signing(@alice, unsigned)

    assert {200, %{}} = Keys.upload_cross_signing(@alice, body)
    assert AccountManagement.reset_until(@alice.user_id) == nil

    assert {200, query} = Keys.query(@alice, %{"device_keys" => %{"@alice:sukhi.social" => []}})
    assert query["master_keys"][@alice.user_id] == master.key
    refute query["self_signing_keys"][@alice.user_id]["keys"] == old_self.key["keys"]
    refute query["master_keys"][@alice.user_id] == old_master.key
    # the old master signed the user-signing key, and it went with it
    assert query["user_signing_keys"] == %{}

    # used: the next replacement asks again
    again = cross_key(@alice.user_id, "master")
    assert {401, _} = Keys.upload_cross_signing(@alice, %{"master_key" => again.key})
  end

  test "a device signed out is gone from queries, and changed for those who share a room" do
    room!(@alice, [@bob])
    device!(@bob)
    first = sync!(@alice)

    assert :ok = Keys.device_gone(@bob.user_id, @bob.device_id)

    assert @bob.user_id in sync!(@alice, first["next_batch"])["device_lists"]["changed"]

    assert {200, %{"device_keys" => %{"@bob:sukhi.social" => devices}}} =
             Keys.query(@alice, %{"device_keys" => %{"@bob:sukhi.social" => []}})

    assert devices == %{}

    # it can come back with new keys
    device!(@bob)
    assert {200, %{"device_keys" => %{"@bob:sukhi.social" => %{"BOBLAPTOP1" => _}}}} =
             Keys.query(@alice, %{"device_keys" => %{"@bob:sukhi.social" => []}})
  end

  test "a self-signing key must be signed by the master key, and a master comes first" do
    master = cross_key(@bob.user_id, "master")
    self_signing = cross_key(@bob.user_id, "self_signing")
    {_, stranger} = keypair()

    assert {400, %{"errcode" => "M_MISSING_PARAM"}} =
             Keys.upload_cross_signing(@bob, %{"self_signing_key" => sign(self_signing.key, @bob.user_id, master.seed, master.pub)})

    assert {400, %{"errcode" => "M_INVALID_SIGNATURE"}} =
             Keys.upload_cross_signing(@bob, %{
               "master_key" => master.key,
               "self_signing_key" => sign(self_signing.key, @bob.user_id, stranger, master.pub)
             })

    assert {400, %{"errcode" => "M_INVALID_PARAM"}} =
             Keys.upload_cross_signing(@bob, %{"master_key" => Map.put(master.key, "user_id", @alice.user_id)})
  end

  test "signatures: on my devices by my self-signing key, on another's master by my user-signing key" do
    alice_phone = device!(@alice)
    alice = cross_signing!(@alice)
    bob = cross_signing!(@bob)

    # my device, signed with my self-signing key
    signed_device = sign(alice_phone.keys, @alice.user_id, alice.self_signing.seed, alice.self_signing.pub)

    assert {200, %{"failures" => failures}} =
             Keys.upload_signatures(@alice, %{@alice.user_id => %{"ALICEPHONE" => signed_device}})

    assert failures == %{}

    assert {200, %{"device_keys" => %{"@alice:sukhi.social" => %{"ALICEPHONE" => device}}}} =
             Keys.query(@carol, %{"device_keys" => %{"@alice:sukhi.social" => []}})

    assert get_in(device, ["signatures", @alice.user_id, "ed25519:" <> alice.self_signing.pub])

    # my master key, signed by my device
    signed_master = sign(alice.master.key, @alice.user_id, alice_phone.seed, "ALICEPHONE")
    assert {200, %{"failures" => none}} = Keys.upload_signatures(@alice, %{@alice.user_id => %{alice.master.pub => signed_master}})
    assert none == %{}

    # bob's master key, signed with my user-signing key: shown to me, not to carol
    signed_bob = sign(bob.master.key, @alice.user_id, alice.user_signing.seed, alice.user_signing.pub)
    assert {200, %{"failures" => none}} = Keys.upload_signatures(@alice, %{@bob.user_id => %{bob.master.pub => signed_bob}})
    assert none == %{}

    assert {200, %{"master_keys" => %{"@bob:sukhi.social" => for_alice}}} =
             Keys.query(@alice, %{"device_keys" => %{"@bob:sukhi.social" => []}})

    assert get_in(for_alice, ["signatures", @alice.user_id, "ed25519:" <> alice.user_signing.pub])

    assert {200, %{"master_keys" => %{"@bob:sukhi.social" => for_carol}}} =
             Keys.query(@carol, %{"device_keys" => %{"@bob:sukhi.social" => []}})

    assert for_carol == bob.master.key
  end

  test "a signature by a key that may not sign it, or on another object, is a failure" do
    alice_phone = device!(@alice)
    alice = cross_signing!(@alice)
    bob = cross_signing!(@bob)
    {stranger_pub, stranger} = keypair()

    # my device, signed by a key that is not my self-signing key
    wrong = sign(alice_phone.keys, @alice.user_id, stranger, stranger_pub)
    # my device, as it is not kept
    changed = alice_phone.keys |> Map.put("algorithms", []) |> sign(@alice.user_id, alice.self_signing.seed, alice.self_signing.pub)
    # bob's master, signed with my self-signing key instead of my user-signing key
    bob_wrong = sign(bob.master.key, @alice.user_id, alice.self_signing.seed, alice.self_signing.pub)
    # a key of mine that is not here
    nothing = %{"keys" => %{}}

    assert {200, %{"failures" => failures}} =
             Keys.upload_signatures(@alice, %{
               @alice.user_id => %{"ALICEPHONE" => wrong, "NOSUCHDEVICE" => nothing},
               @bob.user_id => %{bob.master.pub => bob_wrong}
             })

    assert %{"errcode" => "M_INVALID_SIGNATURE"} = failures[@alice.user_id]["ALICEPHONE"]
    assert %{"errcode" => "M_NOT_FOUND"} = failures[@alice.user_id]["NOSUCHDEVICE"]
    assert %{"errcode" => "M_INVALID_SIGNATURE"} = failures[@bob.user_id][bob.master.pub]

    assert {200, %{"failures" => failures}} = Keys.upload_signatures(@alice, %{@alice.user_id => %{"ALICEPHONE" => changed}})
    assert %{"errcode" => "M_INVALID_SIGNATURE"} = failures[@alice.user_id]["ALICEPHONE"]
  end

  # ── to-device ───────────────────────────────────────────────────────────

  test "a to-device message waits for its device until the device has had it" do
    device!(@bob)
    first = sync!(@bob)
    assert first["to_device"]["events"] == []

    content = %{"algorithm" => "m.megolm.v1.aes-sha2", "session_id" => "s"}

    assert {200, %{}} =
             Keys.send_to_device(@alice, "m.room_key_request", "t1", %{"messages" => %{@bob.user_id => %{"*" => content}}})

    # a retried send is not sent twice
    assert {200, %{}} =
             Keys.send_to_device(@alice, "m.room_key_request", "t1", %{"messages" => %{@bob.user_id => %{"*" => content}}})

    next = sync!(@bob, first["next_batch"])
    assert [%{"type" => "m.room_key_request", "sender" => "@alice:sukhi.social", "content" => ^content}] = next["to_device"]["events"]

    # an answer lost on the way: the same token gives it again
    again = sync!(@bob, first["next_batch"])
    assert [%{"type" => "m.room_key_request"}] = again["to_device"]["events"]

    # syncing from the token it came with says it arrived
    assert sync!(@bob, again["next_batch"])["to_device"]["events"] == []
    assert sync!(@bob, first["next_batch"])["to_device"]["events"] == []
  end

  test "to-device messages go only to known devices; another server's users are left out" do
    device!(@bob)
    first = sync!(@bob)

    assert {200, %{}} =
             Keys.send_to_device(@alice, "m.dummy", "t1", %{
               "messages" => %{
                 @bob.user_id => %{"NOSUCHDEVICE" => %{}, "BOBLAPTOP1" => %{"n" => 1}},
                 "@dave:elsewhere.example" => %{"*" => %{}}
               }
             })

    assert [%{"content" => %{"n" => 1}}] = sync!(@bob, first["next_batch"])["to_device"]["events"]
    assert {400, %{"errcode" => "M_BAD_JSON"}} = Keys.send_to_device(@alice, "m.dummy", "t2", %{"messages" => %{@bob.user_id => %{"*" => "x"}}})
  end

  test "a waiting sync is woken by a to-device message" do
    device!(@bob)
    first = sync!(@bob)
    me = self()

    waiting =
      Task.async(fn ->
        send(me, :waiting)
        Client.sync(@bob, %{"since" => first["next_batch"], "timeout" => "5000"})
      end)

    assert_receive :waiting
    Process.sleep(100)
    assert {200, _} = Keys.send_to_device(@alice, "m.dummy", "t1", %{"messages" => %{@bob.user_id => %{"*" => %{}}}})

    assert {200, %{"to_device" => %{"events" => [%{"type" => "m.dummy"}]}}} = Task.await(waiting, 6000)
  end

  # ── device lists ────────────────────────────────────────────────────────

  test "whose devices changed: those I share a room with, and who left" do
    room_id = room!(@alice, [@bob])
    first = sync!(@alice)

    device!(@bob)
    device!(@carol)

    next = sync!(@alice, first["next_batch"])
    assert next["device_lists"]["changed"] == [@bob.user_id]

    assert {200, %{"changed" => [bob], "left" => []}} = Keys.changes(@alice, %{"from" => first["next_batch"]})
    assert bob == @bob.user_id

    # nothing more: nothing changed
    assert sync!(@alice, next["next_batch"])["device_lists"] == %{"changed" => [], "left" => []}

    assert {200, _} = Client.leave(@bob, room_id)
    assert %{"device_lists" => %{"left" => [left]}} = sync!(@alice, next["next_batch"])
    assert left == @bob.user_id

    assert {400, %{"errcode" => "M_INVALID_PARAM"}} = Keys.changes(@alice, %{})
  end

  test "someone who comes into a shared room is changed for those in it" do
    room_id = room!(@alice, [])
    first = sync!(@alice)

    assert {200, _} = Client.invite(@alice, room_id, %{"user_id" => @carol.user_id})
    assert {200, _} = Client.join(@carol, room_id)

    assert @carol.user_id in sync!(@alice, first["next_batch"])["device_lists"]["changed"]
  end
end
