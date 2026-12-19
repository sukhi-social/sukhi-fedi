# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.InstanceTest do
  use SukhiFedi.ViewsCase
  alias SukhiFedi.Views.{Emoji, Nodeinfo, Relay, Server}

  @admin account(2)

  defp server(attrs), do: insert(%Server{}, &Server.changeset/2, attrs)

  test "a server is one record by its domain, whatever is decided about it" do
    {:ok, far} =
      server(%{
        domain: "Far.Test ",
        block_severity: "silence",
        block_reason: "spam",
        bubble: true,
        decided_by_id: @admin
      })

    assert far.domain == "far.test"
    assert {:error, cs} = server(%{domain: "far.test"})
    assert cs.errors[:domain]

    {:ok, far} = far |> Server.changeset(%{on_map: true, watcher_id: account(3)}) |> Repo.update()
    assert %{block_severity: "silence", bubble: true, on_map: true} = Repo.get(Server, far.id)
    assert [far.id] == Repo.all(from s in Server, where: s.bubble, select: s.id)
  end

  test "a block is silence or suspend; a domain must look like one" do
    assert {:ok, _} = server(%{domain: "a.test", block_severity: "suspend"})

    assert {:error, cs} = server(%{domain: "b.test", block_severity: "mute"})
    assert cs.errors[:block_severity]

    assert {:error, cs} = server(%{domain: "not a domain"})
    assert cs.errors[:domain]
  end

  test "a server's nodeinfo readings go with it" do
    {:ok, far} = server(%{domain: "far.test", watcher_id: account(3)})
    now = DateTime.utc_now()

    for v <- ["4.2", "4.3"] do
      {:ok, _} =
        insert(%Nodeinfo{}, &Nodeinfo.changeset/2, %{
          server_id: far.id,
          polled_at: now,
          version: v,
          raw: %{"software" => %{"version" => v}}
        })
    end

    assert ["4.2", "4.3"] == Repo.all(from n in Nodeinfo, select: n.version) |> Enum.sort()
    assert [%{"software" => %{"version" => _}} | _] = Repo.all(from n in Nodeinfo, select: n.raw)

    {:ok, _} = Repo.delete(far)
    assert Repo.all(Nodeinfo) == []
  end

  test "who decided is forgotten when their account is closed" do
    {:ok, far} = server(%{domain: "far.test", block_severity: "silence", decided_by_id: @admin})
    {:ok, _} = Repo.erase_account(@admin)

    # the name record stays as a tombstone, and a reference to it with `on_delete: :nilify` goes
    assert %Tombstone{former_type: "actor"} = Repo.get(Tombstone, @admin)
    assert %{decided_by_id: nil, block_severity: "silence"} = Repo.get(Server, far.id)
  end

  test "a relay is one per actor URI, and its state is one of three" do
    attrs = %{actor_uri: "https://relay.test/actor", inbox_uri: "https://relay.test/inbox"}
    {:ok, relay} = insert(%Relay{}, &Relay.changeset/2, attrs)
    assert relay.state == "pending"

    assert {:error, cs} = insert(%Relay{}, &Relay.changeset/2, attrs)
    assert cs.errors[:actor_uri]

    {:ok, relay} = relay |> Relay.changeset(%{state: "accepted"}) |> Repo.update()
    assert Repo.get(Relay, relay.id).state == "accepted"
  end

  test "an emoji's shortcode is one per server, this one included" do
    emoji = fn attrs ->
      insert(%Emoji{}, &Emoji.changeset/2, Map.put(attrs, :image_url, "https://x.test/e.png"))
    end

    {:ok, blob} = emoji.(%{shortcode: "blob", aliases: ["b", "bl"]})
    assert {:ok, _} = emoji.(%{shortcode: "blob", domain: "far.test"})
    assert {:ok, _} = emoji.(%{shortcode: "blob", domain: "other.test"})

    assert {:error, cs} = emoji.(%{shortcode: "blob"})
    assert cs.errors[:shortcode]
    assert {:error, _} = emoji.(%{shortcode: "blob", domain: "far.test"})

    assert Enum.sort(Repo.get(Emoji, blob.id).aliases) == ["b", "bl"]
  end
end
