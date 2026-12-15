# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.PushRulesTest do
  # The ruleset made from what a user changed, and the changes themselves:
  # pure functions, no store.
  use ExUnit.Case, async: true

  alias SukhiFedi.Matrix.PushRules

  @alice "@alice:sukhi.social"

  defp ids(ruleset, kind), do: Enum.map(ruleset[kind], & &1["rule_id"])

  defp ok!({:ok, kept}), do: kept

  test "with nothing kept, the ruleset is the spec's defaults, filled in for the user" do
    rules = PushRules.ruleset(@alice, nil)

    assert Map.keys(rules) |> Enum.sort() == Enum.sort(PushRules.kinds())
    assert hd(ids(rules, "override")) == ".m.rule.master"
    assert ".m.rule.is_user_mention" in ids(rules, "override")
    assert ids(rules, "underride") |> List.last() == ".m.rule.encrypted"
    assert rules["room"] == [] and rules["sender"] == []

    [user_name] = rules["content"]
    assert user_name["pattern"] == "alice"

    invite = Enum.find(rules["override"], &(&1["rule_id"] == ".m.rule.invite_for_me"))
    assert %{"kind" => "event_match", "key" => "state_key", "pattern" => @alice} in invite["conditions"]

    master = hd(rules["override"])
    assert master["enabled"] == false and master["default"] == true
  end

  test "the user's own rules come before the defaults of their kind, the master switch first of all" do
    kept =
      nil
      |> PushRules.put("override", "quiet-bots", %{"actions" => [], "conditions" => []}, %{})
      |> ok!()
      |> PushRules.put("content", "cake", %{"actions" => ["notify"], "pattern" => "ケーキ"}, %{})
      |> ok!()

    rules = PushRules.ruleset(@alice, kept)
    assert Enum.take(ids(rules, "override"), 2) == [".m.rule.master", "quiet-bots"]
    assert ids(rules, "content") == ["cake", ".m.rule.contains_user_name"]
    assert %{"default" => false, "enabled" => true, "pattern" => "ケーキ"} = hd(rules["content"])
  end

  test "a new rule goes first; before and after place it among the user's own" do
    put = fn kept, id, position ->
      ok!(PushRules.put(kept, "content", id, %{"actions" => ["notify"], "pattern" => id}, position))
    end

    kept = nil |> put.("a", %{}) |> put.("b", %{}) |> put.("c", %{"after" => "a"}) |> put.("d", %{"before" => "b"})
    own = fn kept -> Enum.map(kept["rules"]["content"], & &1["rule_id"]) end

    assert own.(kept) == ["d", "b", "a", "c"]

    # replaced, it keeps its place
    kept = put.(kept, "a", %{})
    assert own.(kept) == ["d", "b", "a", "c"]

    assert {:error, 404, "M_NOT_FOUND", _} = PushRules.put(kept, "content", "e", %{"actions" => [], "pattern" => "e"}, %{"before" => "zzz"})
    assert {:error, 400, _, _} = PushRules.put(kept, "content", "e", %{"actions" => [], "pattern" => "e"}, %{"after" => ".m.rule.contains_user_name"})
  end

  test "rules are checked before they are kept" do
    assert {:error, 400, "M_INVALID_PARAM", _} = PushRules.put(nil, "everything", "x", %{"actions" => []}, %{})
    assert {:error, 400, "M_INVALID_PARAM", _} = PushRules.put(nil, "override", ".m.rule.mine", %{"actions" => []}, %{})
    assert {:error, 400, "M_MISSING_PARAM", _} = PushRules.put(nil, "override", "x", %{}, %{})
    assert {:error, 400, "M_INVALID_PARAM", _} = PushRules.put(nil, "override", "x", %{"actions" => ["shout"]}, %{})
    assert {:error, 400, "M_MISSING_PARAM", _} = PushRules.put(nil, "content", "x", %{"actions" => []}, %{})
    assert {:error, 400, "M_INVALID_PARAM", _} = PushRules.put(nil, "room", "not-a-room", %{"actions" => []}, %{})
    assert {:error, 400, "M_INVALID_PARAM", _} = PushRules.put(nil, "sender", "!room:x", %{"actions" => []}, %{})

    assert {:error, 400, "M_INVALID_PARAM", _} =
             PushRules.put(nil, "override", "x", %{"actions" => [], "conditions" => [%{"key" => "type"}]}, %{})

    assert {:ok, _} = PushRules.put(nil, "room", "!tea:sukhi.social", %{"actions" => []}, %{})
    assert {:ok, _} = PushRules.put(nil, "sender", "@bob:sukhi.social", %{"actions" => ["notify", %{"set_tweak" => "sound", "value" => "default"}]}, %{})
  end

  test "a default is turned off or given other actions; the user's own can be deleted, a default cannot" do
    kept = ok!(PushRules.set(@alice, nil, "underride", ".m.rule.message", "enabled", false))
    kept = ok!(PushRules.set(@alice, kept, "override", ".m.rule.master", "actions", ["notify"]))

    assert %{"enabled" => false} = PushRules.rule(@alice, kept, "underride", ".m.rule.message")
    assert %{"enabled" => false, "actions" => ["notify"]} = PushRules.rule(@alice, kept, "override", ".m.rule.master")

    assert {:error, 400, _, _} = PushRules.set(@alice, kept, "underride", ".m.rule.message", "enabled", "no")
    assert {:error, 404, _, _} = PushRules.set(@alice, kept, "content", ".m.rule.message", "enabled", true)

    kept = ok!(PushRules.put(kept, "room", "!tea:sukhi.social", %{"actions" => []}, %{}))
    kept = ok!(PushRules.set(@alice, kept, "room", "!tea:sukhi.social", "enabled", false))
    assert %{"enabled" => false} = PushRules.rule(@alice, kept, "room", "!tea:sukhi.social")

    kept = ok!(PushRules.delete(kept, "room", "!tea:sukhi.social"))
    assert PushRules.rule(@alice, kept, "room", "!tea:sukhi.social") == nil
    assert {:error, 404, _, _} = PushRules.delete(kept, "room", "!tea:sukhi.social")
    assert {:error, 400, _, _} = PushRules.delete(kept, "underride", ".m.rule.message")
  end
end
