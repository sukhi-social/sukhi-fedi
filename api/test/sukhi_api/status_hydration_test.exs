# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.StatusHydrationTest do
  use ExUnit.Case, async: false

  alias SukhiApi.StatusHydration

  # A stand-in gateway: returns reaction chips, interaction counts and the
  # viewer's own flags for any note, so we can assert they all land in the
  # rendered status. Anything else is "no gateway".
  defmodule FakeRpc do
    def call(mod, fun, args), do: call(mod, fun, args, 5_000)

    def call(SukhiFedi.Notes, :reactions_for_notes, [note_ids, _viewer_id], _t) do
      {:ok, Map.new(note_ids, fn id -> {id, [%{name: "🦊", count: 2, me: false}]} end)}
    end

    def call(SukhiFedi.Notes, :counts_for_notes, [note_ids], _t) do
      {:ok, Map.new(note_ids, fn id -> {id, %{replies: 0, reblogs: 0, favourites: 3}} end)}
    end

    def call(SukhiFedi.Notes, :viewer_flags_many, [viewer_id, note_ids], _t)
        when is_integer(viewer_id) do
      {:ok,
       Map.new(note_ids, fn id ->
         {id, %{favourited: true, reblogged: false, bookmarked: true, pinned: false}}
       end)}
    end

    # The groups a note's `audience` names. Tells the test it was asked.
    def call(SukhiFedi.Accounts, :map_by_actor_uris, [uris], _t) do
      send(self(), {:group_lookup, uris})

      {:ok,
       Map.take(
         %{
           "https://bonfire.test/pub/group/libs" => %{
             id: 50,
             username: "libs",
             domain: "bonfire.test",
             display_name: "Libs",
             summary: "",
             is_bot: false,
             actor_type: "Group",
             actor_uri: "https://bonfire.test/pub/group/libs"
           }
         },
         uris
       )}
    end

    def call(_, _, _, _), do: {:error, :not_connected}
  end

  defmodule DisconnectedRpc do
    def call(mod, fun, args), do: call(mod, fun, args, 5_000)
    def call(_, _, _, _), do: {:error, :not_connected}
  end

  setup do
    prev = Application.get_env(:sukhi_api, :gateway_rpc_impl)
    Application.put_env(:sukhi_api, :gateway_rpc_impl, FakeRpc)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:sukhi_api, :gateway_rpc_impl, prev),
        else: Application.delete_env(:sukhi_api, :gateway_rpc_impl)
    end)

    :ok
  end

  defp note(id) do
    %{
      id: id,
      content: "n#{id}",
      visibility: "public",
      ap_id: "https://x.example/notes/#{id}",
      cw: nil,
      created_at: ~U[2026-04-21 00:00:00Z],
      account: %{id: 1, username: "alice", display_name: "A", summary: "", is_bot: false},
      media: []
    }
  end

  test "many/2 attaches reaction chips from the gateway" do
    assert [rendered] = StatusHydration.many([note(7)], %{id: 1})
    assert [%{name: "🦊", count: 2}] = rendered.reactions
  end

  test "many/2 carries the viewer's favourite and bookmark flags onto each status" do
    # Regression: the timeline (and profile, lists, note page) used to render
    # every post as un-favourited and un-bookmarked because hydration dropped
    # the viewer flags — you could only tell a post was favourited from the
    # dedicated favourites/bookmarks page.
    assert [rendered] = StatusHydration.many([note(7)], %{id: 1})
    assert rendered.favourited
    assert rendered.bookmarked
    refute rendered.reblogged
    assert rendered.favourites_count == 3
  end

  test "one/2 attaches reactions to a single note" do
    rendered = StatusHydration.one(note(9), %{id: 1})
    assert [%{name: "🦊"}] = rendered.reactions
  end

  test "a post that names a known group carries that group, in one lookup per list" do
    named = Map.put(note(7), :audience, "https://bonfire.test/pub/group/libs")
    also = Map.put(note(8), :audience, "https://bonfire.test/pub/group/libs")

    assert [a, b, c] = StatusHydration.many([named, also, note(9)], %{id: 1})
    assert %{group: true, username: "libs"} = a.group
    assert a.group.acct == "libs@bonfire.test"
    assert b.group.id == a.group.id
    assert c.group == nil

    assert_received {:group_lookup, ["https://bonfire.test/pub/group/libs"]}
    refute_received {:group_lookup, _}
  end

  test "a group this node has no account for leaves the post without one" do
    named = Map.put(note(7), :audience, "https://elsewhere.test/groups/unknown")
    assert [rendered] = StatusHydration.many([named], %{id: 1})
    assert rendered.group == nil
  end

  test "no post naming a group → no group lookup at all" do
    assert [_, _] = StatusHydration.many([note(7), note(8)], %{id: 1})
    refute_received {:group_lookup, _}
  end

  test "one/2 returns nil for a nil note" do
    assert StatusHydration.one(nil, %{id: 1}) == nil
  end

  test "many/2 on an empty list does no RPC and returns []" do
    assert StatusHydration.many([], %{id: 1}) == []
  end

  test "a disconnected gateway yields empty reactions, not a crash" do
    Application.put_env(:sukhi_api, :gateway_rpc_impl, DisconnectedRpc)
    assert [rendered] = StatusHydration.many([note(1)], nil)
    assert rendered.reactions == []
  end
end
