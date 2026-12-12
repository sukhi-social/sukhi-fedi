# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.LocalHostTest do
  @moduledoc """
  An actor URI is ours only when its host is ours (`Extract.own_host?/1`). A URI that merely
  has our domain somewhere in it (in the path, or as a part of a longer host) is another
  server's, and must not be taken for the local account whose name it ends with.
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  alias SukhiFedi.Addons.PinnedNotes
  alias SukhiFedi.AP.Instructions.{Pins, Resolve}
  alias SukhiFedi.Notes
  alias SukhiFedi.Schema.Account

  defp create_account!(username, attrs \\ %{}) do
    struct(%Account{username: username, display_name: username, summary: ""}, attrs)
    |> insert_account!()
  end

  # "…/users/alice" on another server, with our domain in its path.
  defp lookalike(name), do: "https://evil.example/#{SukhiFedi.Config.domain!()}/users/#{name}"

  setup do
    alice = create_account!("host_alice")
    {:ok, alice: alice}
  end

  test "a URI with our domain in its path is not a local actor", %{alice: alice} do
    ours = "https://#{SukhiFedi.Config.domain!()}/users/host_alice"

    assert Resolve.local_account_id_from_uri(ours) == alice.id
    assert Resolve.local_account_id_from_uri(lookalike("host_alice")) == nil
    assert Resolve.local_or_closed_account_id_from_uri(lookalike("host_alice")) == nil
  end

  test "resolving a look-alike actor gives the remote account, not the local one", %{alice: alice} do
    uri = lookalike("host_alice")
    remote = create_account!("host_alice", %{domain: "evil.example", actor_uri: uri})

    assert {:ok, %Account{id: id}} = Resolve.resolve_or_ingest_actor(uri)
    assert id == remote.id
    refute id == alice.id
  end

  test "a look-alike actor cannot pin a note for the local account", %{alice: alice} do
    {:ok, note} = Notes.create_status(alice, %{"status" => "mine", "visibility" => "public"})
    uri = lookalike("host_alice")

    :ok =
      Pins.maybe_handle_pin_unpin(%{
        "type" => "Add",
        "actor" => uri,
        "object" => note.ap_id,
        "target" => "#{uri}/featured"
      })
      |> then(fn _ -> :ok end)

    assert PinnedNotes.list_for_account(alice.id) == []
  end
end
