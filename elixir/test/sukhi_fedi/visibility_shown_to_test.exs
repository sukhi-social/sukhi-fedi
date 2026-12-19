# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.VisibilityShownToTest do
  @moduledoc """
  見てよいかの表。範囲と間柄の組を全部並べる。DB はいらない。

  `Notes.Read.visible_to?/2` は間柄を決めてこの表を引くだけなので、
  ここが通れば判定そのものは決まっている。間柄を DB から正しく決める
  ほうは `test/integration` の試しが見る。
  """
  use ExUnit.Case, async: true

  alias SukhiFedi.Visibility

  @relations [:anonymous, :author, :follower, :recipient, :other]

  # 範囲 => 見てよい間柄
  @table %{
    "public" => @relations,
    "unlisted" => @relations,
    "followers" => [:author, :follower],
    "direct" => [:author, :recipient]
  }

  for {v, allowed} <- @table, r <- @relations do
    expected = r in allowed

    test "#{v} × #{r} → #{expected}" do
      assert Visibility.shown_to?(unquote(v), unquote(r)) == unquote(expected)
    end
  end

  test "the table covers every visibility this server accepts" do
    assert Enum.sort(Map.keys(@table)) == Enum.sort(Visibility.all())
  end

  test "an unknown visibility is shown to its author only" do
    for v <- [nil, "limited", ""], r <- @relations do
      assert Visibility.shown_to?(v, r) == (r == :author)
    end
  end
end
