# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.KeysTest do
  # What an uploaded key must be: pure, no store.
  use ExUnit.Case, async: true

  alias Polyjuice.Util.Ed25519.SigningKey
  alias SukhiFedi.Matrix.Keys

  @alice "@alice:sukhi.social"

  defp keypair do
    {pub, seed} = :crypto.generate_key(:eddsa, :ed25519)
    {Base.encode64(pub, padding: false), seed}
  end

  defp sign(object, user, seed, name) do
    {:ok, signed} = Polyjuice.Util.JSON.sign(object, user, SigningKey.from_base64(Base.encode64(seed, padding: false), name))
    signed
  end

  defp device_keys(user, device, {pub, _seed}) do
    %{
      "user_id" => user,
      "device_id" => device,
      "algorithms" => ["m.olm.v1.curve25519-aes-sha2", "m.megolm.v1.aes-sha2"],
      "keys" => %{"curve25519:" <> device => "curvecurvecurve", "ed25519:" <> device => pub}
    }
  end

  test "device keys name their user and device, and are signed by their own key" do
    {_, seed} = pair = keypair()
    keys = device_keys(@alice, "PHONE", pair) |> sign(@alice, seed, "PHONE")

    assert :ok = Keys.device_keys(keys, @alice, "PHONE")
    assert {:error, _} = Keys.device_keys(keys, "@bob:sukhi.social", "PHONE")
    assert {:error, _} = Keys.device_keys(keys, @alice, "LAPTOP")
    assert {:error, _} = Keys.device_keys(device_keys(@alice, "PHONE", pair), @alice, "PHONE")
    assert {:error, _} = Keys.device_keys(Map.put(keys, "algorithms", "megolm"), @alice, "PHONE")
    assert {:error, _} = Keys.device_keys("keys", @alice, "PHONE")

    # signed by another key than the one it holds
    {_, other} = keypair()
    assert {:error, _} = Keys.device_keys(device_keys(@alice, "PHONE", pair) |> sign(@alice, other, "PHONE"), @alice, "PHONE")
  end

  test "a cross-signing key holds one ed25519 key, named by itself" do
    {pub, _} = keypair()
    key = %{"user_id" => @alice, "usage" => ["master"], "keys" => %{"ed25519:" <> pub => pub}}

    assert {:ok, ^pub} = Keys.cross_signing_key(key, @alice, "master")
    assert ^pub = Keys.public_key(key)
    assert {:error, _} = Keys.cross_signing_key(key, @alice, "self_signing")
    assert {:error, _} = Keys.cross_signing_key(key, "@bob:sukhi.social", "master")
    assert {:error, _} = Keys.cross_signing_key(%{key | "keys" => %{"ed25519:other" => pub}}, @alice, "master")
    assert {:error, _} = Keys.cross_signing_key(%{key | "keys" => %{}}, @alice, "master")
  end

  test "a signature counts only by the key it names, over the object as it is" do
    {pub, seed} = keypair()
    signed = sign(%{"a" => 1}, @alice, seed, "K")

    assert Keys.signed?(signed, @alice, pub, "K")
    refute Keys.signed?(%{signed | "a" => 2}, @alice, pub, "K")
    refute Keys.signed?(signed, "@bob:sukhi.social", pub, "K")
    refute Keys.signed?(signed, @alice, pub, "L")
    refute Keys.signed?(signed, @alice, "not a key", "K")

    assert %{"K" => _} = Keys.signatures_by(signed, @alice)
    assert Keys.same?(signed, %{"a" => 1})
    refute Keys.same?(signed, %{"a" => 2})
  end

  test "a one-time key's ID gives its algorithm" do
    assert {:ok, "signed_curve25519"} = Keys.algorithm("signed_curve25519:AAAAHQ")
    assert :error = Keys.algorithm("signed_curve25519")
    assert :error = Keys.algorithm(":AAAA")
    assert :error = Keys.algorithm(1)
  end
end
