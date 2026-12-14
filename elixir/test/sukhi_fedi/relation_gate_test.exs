# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.RelationGateTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.RelationGate

  @clear %{blocked: false, domain_blocked: false, locked: false, invited: false}

  test "nothing in the way: accept" do
    assert RelationGate.decide(@clear) == :accept
  end

  test "a locked account without an invite: pending" do
    assert RelationGate.decide(%{@clear | locked: true}) == :pending
  end

  test "a locked account with an invite: accept" do
    assert RelationGate.decide(%{@clear | locked: true, invited: true}) == :accept
  end

  test "a block refuses, even when the account is unlocked or the follower invited" do
    assert RelationGate.decide(%{@clear | blocked: true}) == :refuse
    assert RelationGate.decide(%{@clear | blocked: true, invited: true}) == :refuse
    assert RelationGate.decide(%{@clear | blocked: true, locked: true}) == :refuse
  end

  test "a domain block refuses" do
    assert RelationGate.decide(%{@clear | domain_blocked: true}) == :refuse
    assert RelationGate.decide(%{@clear | domain_blocked: true, locked: true}) == :refuse
  end
end
