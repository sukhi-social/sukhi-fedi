# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Web.SignedRequestKeyHostTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.FediGolden
  alias SukhiFedi.Web.SignedRequest
  alias SukhiShared.{HttpSignature, JWK}

  @key_id "https://Evil.Example/users/m#main-key"

  defp signed(spec) do
    {:ok, private_key} = JWK.private_key(FediGolden.private_key_jwk())
    HttpSignature.sign_post("https://sukhi.test/inbox", "{}", private_key, @key_id, spec: spec)
  end

  test "the keyId host of a draft-cavage signature, lower-cased" do
    assert SignedRequest.key_host(signed(:cavage)) == "evil.example"
  end

  test "the keyid host of an RFC 9421 signature" do
    assert SignedRequest.key_host(signed(:rfc9421)) == "evil.example"
  end

  test "header names in any case" do
    headers = Map.new(signed(:cavage), fn {k, v} -> {String.capitalize(k), v} end)
    assert SignedRequest.key_host(headers) == "evil.example"
  end

  test "no signature, or one too broken to read, names no host" do
    assert SignedRequest.key_host(%{}) == nil
    assert SignedRequest.key_host(%{"signature" => "garbage"}) == nil
    assert SignedRequest.key_host(%{"signature-input" => "(("}) == nil
  end
end
