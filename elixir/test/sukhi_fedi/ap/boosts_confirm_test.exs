# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AP.BoostsConfirmTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.AP.Instructions.Boosts

  @id "https://group.example/announces/1"
  @actor "https://group.example/groups/libs"
  @note "https://author.example/notes/1"

  @claimed %{"type" => "Announce", "id" => @id, "actor" => @actor, "object" => @note}

  describe "confirmed_by?/2 — the booster's server says the same thing" do
    test "the served Announce matches in id, actor and object" do
      assert Boosts.confirmed_by?(@claimed, @claimed)

      # Embedded forms read as their ids, on either side.
      served = %{@claimed | "actor" => %{"id" => @actor}, "object" => %{"id" => @note, "type" => "Note"}}
      assert Boosts.confirmed_by?(@claimed, served)
      assert Boosts.confirmed_by?(%{@claimed | "actor" => %{"@id" => @actor}}, served)
    end

    test "a served document that differs in any of them is no confirmation" do
      refute Boosts.confirmed_by?(@claimed, %{@claimed | "object" => "https://author.example/notes/2"})
      refute Boosts.confirmed_by?(@claimed, %{@claimed | "actor" => "https://group.example/groups/other"})
      refute Boosts.confirmed_by?(@claimed, %{@claimed | "id" => "https://group.example/announces/2"})
      refute Boosts.confirmed_by?(@claimed, %{@claimed | "type" => "Create"})
      refute Boosts.confirmed_by?(@claimed, %{"type" => "Announce"})
    end

    test "a claim with no id, actor or object confirms nothing" do
      refute Boosts.confirmed_by?(Map.delete(@claimed, "id"), @claimed)
      refute Boosts.confirmed_by?(%{@claimed | "actor" => nil}, %{@claimed | "actor" => nil})
      refute Boosts.confirmed_by?(%{@claimed | "object" => nil}, %{@claimed | "object" => nil})
    end
  end
end
