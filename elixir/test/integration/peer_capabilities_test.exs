# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.PeerCapabilitiesTest do
  use SukhiFedi.IntegrationCase, async: false

  alias SukhiFedi.AccountRepo
  @moduletag :integration

  alias SukhiFedi.Federation.RemoteAccounts
  alias SukhiShared.{Capability, PeerCapabilities}

  defp actor(host, extra \\ %{}) do
    Map.merge(
      %{
        "id" => "https://#{host}/users/bob",
        "type" => "Person",
        "preferredUsername" => "bob",
        "inbox" => "https://#{host}/users/bob/inbox",
        "endpoints" => Capability.endpoints(host)
      },
      extra
    )
  end

  defp declaring(href \\ Capability.pull_federation()),
    do: %{"generator" => %{"type" => "Application", "implements" => [%{"href" => href}]}}

  test "fetching an actor that declares Pull Federation makes its host capable" do
    {:ok, _} = RemoteAccounts.upsert_from_actor_json(actor("pull.example", declaring()))
    {:ok, _} = RemoteAccounts.upsert_from_actor_json(actor("plain.example"))

    capable =
      PeerCapabilities.capable_hosts(AccountRepo, ["pull.example", "plain.example", "never.example"])

    assert capable == MapSet.new(["pull.example"])
  end

  test "the newest document wins: a host that stops declaring stops being capable" do
    {:ok, _} = RemoteAccounts.upsert_from_actor_json(actor("flip.example", declaring()))
    assert PeerCapabilities.capable?(AccountRepo, "flip.example")

    PeerCapabilities.learn(
      AccountRepo,
      actor("flip.example"),
      DateTime.add(DateTime.utc_now(), 2, :hour)
    )

    refute PeerCapabilities.capable?(AccountRepo, "flip.example")
  end

  test "a sighting older than the freshness window no longer counts" do
    old = DateTime.add(DateTime.utc_now(), -(PeerCapabilities.fresh_days() + 1) * 86_400, :second)
    PeerCapabilities.learn(AccountRepo, actor("old.example", declaring()), old)
    refute PeerCapabilities.capable?(AccountRepo, "old.example")
  end

  test "naming the capability without publishing the endpoints is not enough" do
    PeerCapabilities.learn(AccountRepo, actor("noeps.example", Map.put(declaring(), "endpoints", %{})))
    refute PeerCapabilities.capable?(AccountRepo, "noeps.example")
  end

  test "an endpoint on another host is refused: no one can aim our traffic elsewhere" do
    eps = %{"pullNotify" => "https://evil.test/n", "pullStream" => "https://liar.example/s"}
    PeerCapabilities.learn(AccountRepo, actor("liar.example", Map.put(declaring(), "endpoints", eps)))
    refute PeerCapabilities.capable?(AccountRepo, "liar.example")
  end

  test "the published URLs are what we use" do
    PeerCapabilities.learn(AccountRepo, actor("pub.example", declaring()))

    assert PeerCapabilities.endpoints(AccountRepo, "pub.example") == %{
             notify: "https://pub.example/pull/v1/notify",
             stream: "https://pub.example/pull/v1/stream"
           }

    assert PeerCapabilities.endpoints(AccountRepo, "nobody.example") == nil
  end

  test "another capability does not make a host pull-capable" do
    PeerCapabilities.learn(
      AccountRepo,
      actor("rfc.example", declaring("https://datatracker.ietf.org/doc/html/rfc9421"))
    )

    refute PeerCapabilities.capable?(AccountRepo, "rfc.example")
  end
end
