# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Fedi.FetcherKeysTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.Fedi.Fetcher

  @actor %{
    "@context" => ["https://www.w3.org/ns/activitystreams"],
    "id" => "https://peer.example/users/m",
    "type" => "Person",
    "name" => "m",
    "summary" => String.duplicate("a long bio ", 200),
    "inbox" => "https://peer.example/users/m/inbox",
    "publicKey" => %{
      "id" => "https://peer.example/users/m#main-key",
      "owner" => "https://peer.example/users/m",
      "publicKeyPem" => "-----BEGIN PUBLIC KEY-----\n" <> String.duplicate("A", 390)
    },
    "assertionMethod" => [
      %{
        "id" => "https://peer.example/users/m#ed25519",
        "type" => "Multikey",
        "controller" => "https://peer.example/users/m",
        "publicKeyMultibase" => "z6Mk" <> String.duplicate("b", 44)
      }
    ]
  }

  test "an actor's document keeps whose it is and its keys, as they were" do
    assert Fetcher.keys_of(@actor) == Map.take(@actor, ~w(id type publicKey assertionMethod))
  end

  test "a standalone key document is kept whole" do
    pem = %{"id" => "https://p.example/k", "owner" => "https://p.example/a", "publicKeyPem" => "PEM"}

    multikey = %{
      "id" => "https://p.example/k2",
      "type" => "Multikey",
      "controller" => "https://p.example/a",
      "publicKeyMultibase" => "z6Mk"
    }

    assert Fetcher.keys_of(pem) == pem
    assert Fetcher.keys_of(multikey) == multikey
  end

  test "what is kept does not hold on to the body it was read from" do
    document = @actor |> JSON.encode!() |> JSON.decode!()
    pem = Fetcher.keys_of(document)["publicKey"]["publicKeyPem"]

    assert byte_size(pem) > 64
    assert :binary.referenced_byte_size(pem) == byte_size(pem)
  end
end
