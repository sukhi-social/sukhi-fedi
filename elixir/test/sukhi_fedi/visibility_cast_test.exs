# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.VisibilityCastTest do
  @moduledoc """
  範囲はアトムで持つ。外から来た文字列は `cast/1` を通してアトムに、
  JSON に出すときは `dump/1` で文字列に戻す。
  """
  use ExUnit.Case, async: true

  alias SukhiFedi.Visibility

  doctest SukhiFedi.Visibility

  test "every value goes to its string and back" do
    for v <- Visibility.all() do
      assert v |> Visibility.dump() |> Visibility.cast() == v
    end

    assert Visibility.keywords() == Enum.map(Visibility.all(), &Atom.to_string/1)
  end

  test "an unknown value casts to nil, and a nil dumps to nil" do
    for v <- [nil, "", "limited", "PUBLIC", :limited, 1] do
      assert Visibility.cast(v) == nil
    end

    assert Visibility.dump(nil) == nil
  end

  test "direct?/1 takes the atom or the string" do
    assert Visibility.direct?(:direct)
    assert Visibility.direct?("direct")
    refute Visibility.direct?(:followers)
    refute Visibility.direct?(nil)
  end

  test "the lists are atoms" do
    assert Visibility.not_direct() == [:public, :unlisted, :followers]
    assert Visibility.public_only() == [:public, :unlisted]
  end
end
