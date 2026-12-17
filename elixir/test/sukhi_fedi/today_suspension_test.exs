# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.TodaySuspensionTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.Today

  defp row(in_effect, start), do: %{in_effect: in_effect, effective_start: start}

  test "nobody resting: nothing to say" do
    assert Today.suspension_item([]) == nil
    # ignored, ended, or not begun yet: all come as in_effect false
    assert Today.suspension_item([row(false, ~U[2026-12-15 00:00:00Z])]) == nil
  end

  test "counts the rests in effect, oldest is the one that began first" do
    rows = [
      row(true, ~U[2026-12-16 09:00:00Z]),
      row(false, ~U[2026-12-01 00:00:00Z]),
      row(true, ~U[2026-12-14 21:30:00Z])
    ]

    assert Today.suspension_item(rows) == %{kind: "suspensions", count: 2, oldest_at: ~U[2026-12-14 21:30:00Z]}
  end

  test "a rest with no start still counts, with no oldest" do
    assert Today.suspension_item([row(true, nil)]) == %{kind: "suspensions", count: 1, oldest_at: nil}
  end
end
