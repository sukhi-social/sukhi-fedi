# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.TodayUpdateTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.Today

  test "no status file, or up to date: nothing to say" do
    assert Today.update_item(nil) == nil
    assert Today.update_item(%{state: :up_to_date, available: nil}) == nil
  end

  test "a new version waiting: says which" do
    status = %{state: :update_available, available: %{"version" => "sha-3f9e0a1", "verified" => true}}

    assert Today.update_item(status) == %{
             kind: "update",
             count: 1,
             oldest_at: nil,
             state: "update_available",
             version: "sha-3f9e0a1"
           }
  end

  test "the check in trouble is said too, with no version" do
    for state <- [:rejected, :error, :stale] do
      assert %{kind: "update", state: s, version: nil} = Today.update_item(%{state: state, available: nil})
      assert s == Atom.to_string(state)
    end
  end
end
