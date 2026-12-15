# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.DevicesTest do
  # The device list as it is made from sign-ins, and the names users give
  # their devices. The endpoints themselves, with real tokens, are in
  # test/integration/matrix_client_test.exs.
  use SukhiFedi.ViewsCase, async: false

  alias Polyjuice.Util.Ed25519.SigningKey
  alias SukhiFedi.Matrix.Client.{Auth, Devices, Keys}
  alias SukhiFedi.Matrix.Store.Devices, as: DeviceStore

  @alice "@alice:sukhi.social"
  @api "urn:matrix:client:api:*"

  setup do
    prev = Application.get_env(:sukhi_fedi, :domain)
    Application.put_env(:sukhi_fedi, :domain, "sukhi.social")

    on_exit(fn ->
      if prev, do: Application.put_env(:sukhi_fedi, :domain, prev), else: Application.delete_env(:sukhi_fedi, :domain)
    end)

    for child <- SukhiFedi.Matrix.Room.children(), do: start_supervised!(child)
    :ok
  end

  defp session(scopes, app, at), do: %{scopes: scopes, app_name: app, last_used_at: at}

  test "each device is one entry, by its app's name, last seen at its latest use" do
    early = ~U[2026-12-15 08:00:00Z]
    late = ~U[2026-12-15 09:00:00Z]

    sessions = [
      session([@api, "urn:matrix:client:device:PHONE"], "Element X", early),
      # the same device signed in again
      session([@api, "urn:matrix:client:device:PHONE"], "Element X", late),
      session([@api, "urn:matrix:client:device:LAPTOP"], "Element", nil),
      # no device in it
      session([@api], "Element", late)
    ]

    assert [phone, laptop] = Devices.from_sessions(sessions, @alice, %{})
    assert phone == %{"device_id" => "PHONE", "display_name" => "Element X", "last_seen_ts" => DateTime.to_unix(late, :millisecond)}
    assert laptop == %{"device_id" => "LAPTOP", "display_name" => "Element"}
  end

  test "a name the user gave stands in for the app's" do
    sessions = [session([@api, "urn:matrix:client:device:PHONE"], "Element X", nil)]

    assert [%{"display_name" => "My phone"}] =
             Devices.from_sessions(sessions, @alice, %{{@alice, "PHONE"} => "My phone", {"@bob:sukhi.social", "PHONE"} => "no"})
  end

  test "names are kept per user and device, and the later one stands" do
    :ok = DeviceStore.put_name(@alice, "PHONE", "Phone")
    :ok = DeviceStore.put_name(@alice, "PHONE", "Old phone")
    :ok = DeviceStore.put_name("@bob:sukhi.social", "PHONE", "Bob's")

    assert DeviceStore.names([@alice]) == %{{@alice, "PHONE"} => "Old phone"}
    assert map_size(DeviceStore.names([@alice, "@bob:sukhi.social"])) == 2
    assert DeviceStore.names([]) == %{}
  end

  test "signing a device out is refused for now" do
    who = %Auth{user_id: @alice, device_id: "PHONE", account: %{}}
    assert {403, %{"errcode" => "M_FORBIDDEN"}} = Devices.delete(who)
  end

  test "a device's keys carry the name the user gave it" do
    who = %Auth{user_id: @alice, device_id: "PHONE", account: %{}}
    {pub, seed} = :crypto.generate_key(:eddsa, :ed25519)
    pub = Base.encode64(pub, padding: false)

    keys = %{
      "user_id" => @alice,
      "device_id" => "PHONE",
      "algorithms" => ["m.olm.v1.curve25519-aes-sha2", "m.megolm.v1.aes-sha2"],
      "keys" => %{"curve25519:PHONE" => "curve", "ed25519:PHONE" => pub}
    }

    {:ok, signed} = Polyjuice.Util.JSON.sign(keys, @alice, SigningKey.from_base64(Base.encode64(seed, padding: false), "PHONE"))
    assert {200, _} = Keys.upload(who, %{"device_keys" => signed})

    assert {200, %{"device_keys" => %{@alice => %{"PHONE" => shown}}}} = Keys.query(who, %{"device_keys" => %{@alice => []}})
    refute Map.has_key?(shown, "unsigned")

    :ok = DeviceStore.put_name(@alice, "PHONE", "My phone")
    assert {200, %{"device_keys" => %{@alice => %{"PHONE" => shown}}}} = Keys.query(who, %{"device_keys" => %{@alice => []}})
    assert shown["unsigned"] == %{"device_display_name" => "My phone"}
  end
end
