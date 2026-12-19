# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Translate.KeyTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.Translate.Key

  @free "0c1d2e3f-4a5b-6c7d-8e9f-a0b1c2d3e4f5:fx"
  @pro "0c1d2e3f-4a5b-6c7d-8e9f-a0b1c2d3e4f5"

  # two accounts
  @me "019a0000-0000-7000-8000-000000000007"
  @other "019a0000-0000-7000-8000-000000000008"

  test "a sealed key opens for the same account, and shows only its last four characters" do
    assert {:ok, sealed, "e4f5"} = Key.seal(@pro, @me)
    assert {:ok, @pro} = Key.open(sealed, @me)

    # The Free plan's `:fx` is a suffix, not part of the key: the hint is the same.
    assert {:ok, sealed_free, "e4f5"} = Key.seal(@free, @me)
    assert {:ok, @free} = Key.open(sealed_free, @me)
  end

  test "the plaintext is nowhere in what is stored" do
    {:ok, sealed, _} = Key.seal(@pro, @me)
    refute String.contains?(sealed, @pro)
    refute String.contains?(sealed, "c2d3e4f5")
  end

  test "a sealed key does not open on another account" do
    {:ok, sealed, _} = Key.seal(@pro, @me)
    assert :error = Key.open(sealed, @other)
  end

  test "what is not a DeepL key is refused" do
    for bad <- ["", "hello", "0c1d2e3f-4a5b-6c7d-8e9f", @pro <> "x", "  " <> "not a key  "] do
      assert :error = Key.seal(bad, @me), "accepted #{inspect(bad)}"
    end
  end

  test "surrounding spaces from a paste are not part of the key" do
    assert {:ok, sealed, _} = Key.seal("  " <> @pro <> "\n", @me)
    assert {:ok, @pro} = Key.open(sealed, @me)
  end

  test "nothing opens from nothing or from garbage" do
    assert :error = Key.open(nil, @me)
    assert :error = Key.open("not sealed", @me)
  end
end
