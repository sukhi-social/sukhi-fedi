# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.AccountDataTest do
  # Account data and push rules through the endpoints, and how /sync gives
  # them: the store is empty for each test, as in SukhiFedi.Matrix.ClientTest.
  use SukhiFedi.ViewsCase, async: false

  alias SukhiFedi.Matrix.{Client, Room, ServerKeys}
  alias SukhiFedi.Matrix.Client.{AccountData, Auth}

  @alice %Auth{user_id: "@alice:sukhi.social", device_id: "ALICEPHONE", account: %{display_name: "Alice"}}
  @alice_laptop %Auth{@alice | device_id: "ALICELAPTOP"}
  @bob %Auth{user_id: "@bob:sukhi.social", device_id: "BOBLAPTOP1", account: %{}}

  setup do
    prev = Application.get_env(:sukhi_fedi, :domain)
    Application.put_env(:sukhi_fedi, :domain, "sukhi.social")
    :persistent_term.put({ServerKeys, :keys}, %{current: ServerKeys.new_key(), old: []})

    on_exit(fn ->
      ServerKeys.forget()
      if prev, do: Application.put_env(:sukhi_fedi, :domain, prev), else: Application.delete_env(:sukhi_fedi, :domain)
    end)

    for child <- Room.children(), do: start_supervised!(child)
    :ok
  end

  defp room!(who) do
    assert {200, %{"room_id" => room_id}} = Client.create_room(who, %{})
    room_id
  end

  defp types(events), do: Enum.map(events, & &1["type"])

  test "account data is kept, read back, and replaced" do
    direct = %{"@bob:sukhi.social" => ["!a:sukhi.social"]}

    assert {404, %{"errcode" => "M_NOT_FOUND"}} = AccountData.get(@alice, @alice.user_id, "m.direct")
    assert {200, %{}} = AccountData.put(@alice, @alice.user_id, "m.direct", direct)
    assert {200, ^direct} = AccountData.get(@alice, @alice.user_id, "m.direct")

    assert {200, %{}} = AccountData.put(@alice, @alice.user_id, "m.direct", %{})
    assert {200, %{}} == AccountData.get(@alice, @alice.user_id, "m.direct")
  end

  test "a room's account data is the room's, apart from the account's" do
    room_id = room!(@alice)
    tags = %{"tags" => %{"m.favourite" => %{"order" => 0.5}}}

    assert {200, %{}} = AccountData.put(@alice, @alice.user_id, room_id, "m.tag", tags)
    assert {200, ^tags} = AccountData.get(@alice, @alice.user_id, room_id, "m.tag")
    assert {404, _} = AccountData.get(@alice, @alice.user_id, "m.tag")

    assert {400, %{"errcode" => "M_INVALID_PARAM"}} =
             AccountData.put(@alice, @alice.user_id, "#tea:sukhi.social", "m.tag", tags)
  end

  test "account data belongs to its user, and the server's own types are not written here" do
    assert {403, %{"errcode" => "M_FORBIDDEN"}} = AccountData.put(@bob, @alice.user_id, "m.direct", %{})
    assert {403, _} = AccountData.get(@bob, @alice.user_id, "m.direct")

    assert {405, %{"errcode" => "M_BAD_JSON"}} = AccountData.put(@alice, @alice.user_id, "m.push_rules", %{})
    assert {405, _} = AccountData.put(@alice, @alice.user_id, "!a:sukhi.social", "m.fully_read", %{})
  end

  test "the first sync gives the account data and the push rules; the next only what changed" do
    room_id = room!(@alice)
    :ok = put!(@alice, "m.direct", %{"x" => 1})
    :ok = put!(@alice, room_id, "m.tag", %{"tags" => %{}})

    assert {200, first} = Client.sync(@alice, %{})
    global = first["account_data"]["events"]
    assert Enum.sort(types(global)) == ["m.direct", "m.push_rules"]
    assert %{"content" => %{"global" => %{"override" => [_ | _]}}} = Enum.find(global, &(&1["type"] == "m.push_rules"))
    assert types(first["rooms"]["join"][room_id]["account_data"]["events"]) == ["m.tag"]

    assert {200, same} = Client.sync(@alice, %{"since" => first["next_batch"]})
    assert same["account_data"]["events"] == []
    assert same["rooms"]["join"] == %{}

    # a change elsewhere reaches the next sync, the room's without anything said in it
    :ok = put!(@alice_laptop, room_id, "m.tag", %{"tags" => %{"u.tea" => %{}}})
    :ok = put!(@alice_laptop, "m.direct", %{"x" => 2})

    assert {200, next} = Client.sync(@alice, %{"since" => first["next_batch"]})
    assert [%{"type" => "m.direct", "content" => %{"x" => 2}}] = next["account_data"]["events"]

    assert [%{"type" => "m.tag", "content" => %{"tags" => %{"u.tea" => %{}}}}] =
             next["rooms"]["join"][room_id]["account_data"]["events"]

    assert next["rooms"]["join"][room_id]["timeline"]["events"] == []
    assert next["next_batch"] > first["next_batch"]

    assert {200, after_next} = Client.sync(@alice, %{"since" => next["next_batch"]})
    assert after_next["account_data"]["events"] == [] and after_next["rooms"]["join"] == %{}
  end

  test "a waiting sync wakes when another device writes account data" do
    # with no rooms and no data yet, there is still a token to wait on
    assert {200, first} = Client.sync(@alice, %{})
    assert first["next_batch"] != ""

    waiting = Task.async(fn -> Client.sync(@alice, %{"since" => first["next_batch"], "timeout" => "10000"}) end)
    Process.sleep(100)
    :ok = put!(@alice_laptop, "m.ignored_user_list", %{"ignored_users" => %{}})

    assert {200, woke} = Task.await(waiting, 5_000)
    assert types(woke["account_data"]["events"]) == ["m.ignored_user_list"]
  end

  test "push rules: read, added, placed, turned off and deleted" do
    assert {200, %{"global" => rules}} = AccountData.push_rules(@alice, nil)
    assert {200, ^rules} = AccountData.push_rules(@alice, "global")
    assert {400, _} = AccountData.push_rules(@alice, "device")

    assert {200, %{}} =
             AccountData.put_rule(@alice, "global", "content", "cake", %{"actions" => ["notify"], "pattern" => "ケーキ"}, %{})

    assert {200, %{"pattern" => "ケーキ", "default" => false}} = AccountData.get_rule(@alice, "global", "content", "cake")
    assert {200, %{"enabled" => true}} = AccountData.get_rule(@alice, "global", "content", "cake", "enabled")

    assert {200, %{}} = AccountData.set_rule(@alice, "global", "content", "cake", "enabled", %{"enabled" => false})
    assert {200, %{"enabled" => false}} = AccountData.get_rule(@alice, "global", "content", "cake", "enabled")

    assert {200, %{}} = AccountData.set_rule(@alice, "global", "underride", ".m.rule.message", "actions", %{"actions" => []})
    assert {200, %{"actions" => []}} = AccountData.get_rule(@alice, "global", "underride", ".m.rule.message", "actions")

    # what a client reads as account data is the whole ruleset, not what is kept
    assert {200, %{"global" => now}} = AccountData.get(@alice, @alice.user_id, "m.push_rules")
    assert hd(now["content"])["rule_id"] == "cake"

    assert {200, %{}} = AccountData.delete_rule(@alice, "global", "content", "cake")
    assert {404, %{"errcode" => "M_NOT_FOUND"}} = AccountData.get_rule(@alice, "global", "content", "cake")
    assert {400, %{"errcode" => "M_INVALID_PARAM"}} = AccountData.delete_rule(@alice, "global", "underride", ".m.rule.message")

    # Bob's rules are his own
    assert {200, %{"actions" => ["notify"]}} = AccountData.get_rule(@bob, "global", "underride", ".m.rule.message", "actions")
  end

  test "a change to the push rules reaches the next sync as m.push_rules" do
    assert {200, first} = Client.sync(@alice, %{})

    assert {200, %{}} =
             AccountData.set_rule(@alice, "global", "override", ".m.rule.master", "enabled", %{"enabled" => true})

    assert {200, next} = Client.sync(@alice, %{"since" => first["next_batch"]})
    assert [%{"type" => "m.push_rules", "content" => %{"global" => %{"override" => [master | _]}}}] = next["account_data"]["events"]
    assert master["rule_id"] == ".m.rule.master" and master["enabled"] == true
  end

  defp put!(who, type, content) do
    {200, %{}} = AccountData.put(who, who.user_id, type, content)
    :ok
  end

  defp put!(who, room_id, type, content) do
    {200, %{}} = AccountData.put(who, who.user_id, room_id, type, content)
    :ok
  end
end
