# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.PolyjuiceUtilTest do
  # polyjuice_util is pinned to a repository commit, not a hex release
  # (docs/MATRIX_POLYJUICE_PLAN.ja.md §1.1). These hold it to the answers the
  # Matrix spec gives (Appendices: canonical JSON, signing JSON), so a move of
  # the pin, or a toolchain it does not like, fails here first.
  use ExUnit.Case, async: true

  alias Polyjuice.Util.{Ed25519, JSON, RoomVersion}

  # The signing key of the spec's appendix ("Signing JSON") and its public half.
  @seed "YJDBA9Xnr2sVqXD9Vj7XVUnmFZcZrlw8Md7kMW+3XA1"
  @public "XGX0JRS2Af3be3knz2fBiRbApjm2Dh61gXDJA8kcJNI"

  test "canonical JSON sorts keys, drops whitespace and refuses floats" do
    assert {:ok, ~s({"a":"1","b":"2"})} = JSON.canonical_json(%{"b" => "2", "a" => "1"})
    assert {:ok, ~s({"日":1,"本":2})} = JSON.canonical_json(%{"本" => 2, "日" => 1})
    assert :error = JSON.canonical_json([1.1])
  end

  test "signing {} with the spec's key gives the spec's signature" do
    key = Ed25519.SigningKey.from_base64(@seed, "1")

    assert {:ok, %{"signatures" => %{"domain" => %{"ed25519:1" => sig}}}} =
             JSON.sign(%{}, "domain", key)

    assert sig ==
             "K8280/U9SSy9IVtjBuVeLr+HpOB4BQFWbg+UZaADMtTdGYI7Geitb76LTrr5QV/7Xg4ahLwYGYZzuHGZKM5ZAQ"
  end

  test "a signature checks against the public key, and a changed body does not" do
    key = Ed25519.SigningKey.from_base64(@seed, "1")
    verify = Ed25519.VerifyKey.from_base64(@public, "1")
    {:ok, signed} = JSON.sign(%{"one" => 1, "two" => "Two"}, "domain", key)

    assert JSON.signed?(signed, "domain", verify)
    refute JSON.signed?(Map.put(signed, "two", "Three"), "domain", verify)
    refute JSON.signed?(signed, "other.example", verify)
  end

  test "room versions 1 through 12 are known, and an unknown one is refused" do
    for v <- ~w(1 2 3 4 5 6 7 8 9 10 11 12), do: assert(v in RoomVersion.supported_versions())

    create = %{
      "sender" => "@u:domain",
      "type" => "m.room.create",
      "room_id" => "!foo:domain",
      "content" => %{"creator" => "@u:domain"}
    }

    assert RoomVersion.authorized?("1", create, %{})
    refute RoomVersion.authorized?("no-such-version", create, %{})
  end
end
