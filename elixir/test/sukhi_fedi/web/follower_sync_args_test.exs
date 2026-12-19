# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Web.FollowerSyncArgsTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.Web.InboxController

  @actor "https://remote.example/users/x"

  defp args(actor, url, signer),
    do:
      InboxController.follower_sync_args(
        %{"actor" => actor},
        ~s(collectionId="#{actor}/followers", url="#{url}", digest="0"),
        signer,
        "sukhi.test"
      )

  test "the actor's own server may ask for a reconcile" do
    url = "https://remote.example/users/x/followers_synchronization"
    assert {:ok, %{actor_uri: @actor, collection_url: ^url}} = args(@actor, url, "remote.example")
  end

  test "another server cannot ask about an actor that is not its own" do
    assert :skip = args(@actor, "https://attacker.example/f", "attacker.example")
    assert :skip = args(@actor, "https://remote.example/f", "attacker.example")
  end

  test "the collection must be on the actor's server" do
    assert :skip = args(@actor, "https://attacker.example/f", "remote.example")
    assert :skip = args(@actor, "http://10.0.0.1/f", "remote.example")
  end

  test "our own deliveries coming back are never reconciled" do
    assert :skip = args("https://sukhi.test/users/me", "https://sukhi.test/f", "sukhi.test")
  end
end
