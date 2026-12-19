# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.ServerKeysTest do
  use ExUnit.Case, async: true

  alias Polyjuice.Util.Ed25519.VerifyKey
  alias SukhiFedi.Matrix.ServerKeys

  @now 1_765_700_000_000
  @day 24 * 60 * 60 * 1000

  defp verify_key(%{key_id: "ed25519:" <> version, public_key: public}),
    do: VerifyKey.from_base64(public, version)

  test "a new key is an ed25519 pair with a key id the spec allows" do
    key = ServerKeys.new_key()

    assert byte_size(key.signing_seed) == 32
    assert key.key_id =~ ~r/\Aed25519:[a-zA-Z0-9_]+\z/
    assert {:ok, public} = Base.decode64(key.public_key, padding: false)
    assert {^public, _} = :crypto.generate_key(:eddsa, :ed25519, key.signing_seed)
    refute ServerKeys.new_key().key_id == key.key_id
  end

  test "the key document names the server, lists the key, and is signed by it" do
    current = ServerKeys.new_key()
    doc = ServerKeys.document("sukhi.social", %{current: current, old: []}, @now)

    assert %{
             "server_name" => "sukhi.social",
             "valid_until_ts" => valid_until,
             "verify_keys" => verify_keys,
             "old_verify_keys" => old,
             "signatures" => %{"sukhi.social" => sigs}
           } = doc

    assert valid_until == @now + @day
    assert verify_keys == %{current.key_id => %{"key" => current.public_key}}
    assert old == %{}
    assert Map.keys(sigs) == [current.key_id]
    assert Polyjuice.Util.JSON.signed?(doc, "sukhi.social", verify_key(current))
  end

  test "a retired key stays listed with when it expired, and signs nothing" do
    current = ServerKeys.new_key()
    expired_at = ~U[2026-12-01 00:00:00.000000Z]
    retired = %{ServerKeys.new_key() | expired_at: expired_at}

    doc = ServerKeys.document("sukhi.social", %{current: current, old: [retired]}, @now)

    assert doc["old_verify_keys"] == %{
             retired.key_id => %{
               "key" => retired.public_key,
               "expired_ts" => DateTime.to_unix(expired_at, :millisecond)
             }
           }

    refute Map.has_key?(doc["verify_keys"], retired.key_id)
    refute Polyjuice.Util.JSON.signed?(doc, "sukhi.social", verify_key(retired))
    assert Polyjuice.Util.JSON.signed?(doc, "sukhi.social", verify_key(current))
  end

  test "changing the document after signing breaks the signature" do
    current = ServerKeys.new_key()
    doc = ServerKeys.document("sukhi.social", %{current: current, old: []}, @now)

    refute Polyjuice.Util.JSON.signed?(
             %{doc | "server_name" => "evil.example"},
             "sukhi.social",
             verify_key(current)
           )
  end
end
