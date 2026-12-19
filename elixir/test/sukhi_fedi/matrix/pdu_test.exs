# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.PduTest do
  # Sealing events: the spec's own example (Appendices, "Signing events")
  # under a room version that keeps `origin`, and the same steps under room
  # version 11, whose redaction leaves out `origin` and the content.
  # The v11 answers were worked out apart from polyjuice_util (Python's
  # hashlib and cryptography), so the two must agree.
  use ExUnit.Case, async: true

  alias Polyjuice.Util.Ed25519.SigningKey
  alias SukhiFedi.Matrix.Pdu

  @seed "YJDBA9Xnr2sVqXD9Vj7XVUnmFZcZrlw8Md7kMW+3XA1"

  defp key, do: SigningKey.from_base64(@seed, "1")

  defp event(content) do
    %{
      "room_id" => "!x:domain",
      "sender" => "@a:domain",
      "origin" => "domain",
      "origin_server_ts" => 1_000_000,
      "type" => "X",
      "content" => content,
      "prev_events" => [],
      "auth_events" => [],
      "depth" => 3
    }
  end

  test "the spec's minimal event gets the spec's hash and signature" do
    assert {:ok, pdu} = Pdu.seal("10", event(%{}), "domain", key())
    assert pdu["hashes"] == %{"sha256" => "5jM4wQpv6lnBo7CLIghJuHdW+s2CMBJPUOGOC89ncos"}

    assert pdu["signatures"] == %{
             "domain" => %{
               "ed25519:1" =>
                 "KxwGjPSDEtvnFgU00fwFz+l6d2pJM6XBIaMEn81SXPTRl16AqLAYqfIReFGZlHi5KLjAWbOoMszkwsQma+lYAg"
             }
           }

    assert pdu["event_id"] == "$8yif6p8EqgoSten2BLje9ntKm720NyFLWQv9tn8memc"
  end

  test "room version 11 signs and names the redacted event, which drops origin and content" do
    assert {:ok, pdu} = Pdu.seal("11", event(%{"body" => "hi"}), "domain", key())
    assert pdu["hashes"] == %{"sha256" => "cBd5sW31mNMDNIukUkm+Vai2qvc6jix8gh4nuU5hL7E"}

    assert pdu["signatures"]["domain"]["ed25519:1"] ==
             "2ED8OCE8TtfLOp5MebyaRNps/YDf9KAeJ5KO9sTyhHK02QVm4WAdZRhaj4m/HgU+HV6JLaps01jKHFbQdCclDA"

    assert pdu["event_id"] == "$8JRSGk7PQd5rqZgq38KrHuJsmWYZ-lHx6gs-EEgjvYY"
    assert pdu["content"] == %{"body" => "hi"}
  end

  test "sealing again gives the same event, whatever it carried before" do
    {:ok, pdu} = Pdu.seal("11", event(%{"body" => "hi"}), "domain", key())
    assert {:ok, ^pdu} = Pdu.seal("11", Map.put(pdu, "unsigned", %{"age" => 1}), "domain", key())
  end

  test "the event ID does not depend on the event_id the event carries" do
    {:ok, pdu} = Pdu.seal("11", event(%{"body" => "hi"}), "domain", key())
    assert Pdu.event_id("11", pdu) == {:ok, pdu["event_id"]}
    assert Pdu.event_id("11", Pdu.wire(pdu)) == {:ok, pdu["event_id"]}
    refute Map.has_key?(Pdu.wire(pdu), "event_id")
  end

  test "a version 12 create event names its room; earlier ones carry the name" do
    create =
      event(%{"room_version" => "12"})
      |> Map.drop(["room_id", "origin"])
      |> Map.put("type", "m.room.create")
      |> Map.put("state_key", "")

    {:ok, pdu} = Pdu.seal("12", create, "domain", key())
    "$" <> hash = pdu["event_id"]
    assert Pdu.room_id("12", pdu) == "!" <> hash
    assert Pdu.room_id("11", %{"room_id" => "!x:domain"}) == "!x:domain"
  end

  test "an event that cannot be written as canonical JSON is not sealed" do
    assert Pdu.seal("11", event(%{"n" => 1.5}), "domain", key()) == :error
  end
end
