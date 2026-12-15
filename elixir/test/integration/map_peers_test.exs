# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.MapPeersTest do
  @moduledoc """
  The map's allow-list: putting a server on it and taking it off, each
  with the admin's audit row.
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import Ecto.Query

  alias SukhiFedi.{AccountRepo, MapPeers}
  alias SukhiFedi.Schema.{Account, AdminAudit}

  defp admin!, do: insert_account!(%Account{username: "map_admin", display_name: "a", summary: ""})

  defp audits(action) do
    AccountRepo.all(from(a in AdminAudit, where: a.action == ^action))
  end

  test "adding puts the server on the map and writes map_peer_added" do
    admin = admin!()

    assert {:ok, %{domain: "starry.example", on_map: true}} = MapPeers.add("Starry.Example ", admin.id)
    assert MapPeers.domains() == ["starry.example"]

    assert [audit] = audits("map_peer_added")
    assert audit.admin_account_id == admin.id
    assert audit.target_domain == "starry.example"
  end

  test "removing takes it off and writes map_peer_removed" do
    admin = admin!()
    {:ok, _} = MapPeers.add("starry.example", admin.id)

    assert {:ok, %{on_map: false}} = MapPeers.remove("starry.example", admin.id)
    assert MapPeers.domains() == []

    assert [audit] = audits("map_peer_removed")
    assert audit.admin_account_id == admin.id
    assert audit.target_domain == "starry.example"
  end

  test "removing a server that is not on the map is not found, and writes nothing" do
    admin = admin!()

    assert {:error, :not_found} = MapPeers.remove("nowhere.example", admin.id)
    assert audits("map_peer_removed") == []
  end
end
