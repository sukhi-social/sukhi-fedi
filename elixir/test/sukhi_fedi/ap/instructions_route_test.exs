# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AP.InstructionsRouteTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.AP.Instructions.Route

  test "the kinds passed through as save are the table's rows" do
    assert Route.kinds() ==
             Enum.sort(~w(Announce Create Update Delete Like EmojiReact Undo
                          Accept Reject Move Block Flag Add Remove))
  end

  test "Follow and QuoteRequest have their own instructions, not a save row" do
    refute "Follow" in Route.kinds()
    refute "QuoteRequest" in Route.kinds()
  end

  test "every answer is offered to the relay table first, then to what it may answer" do
    assert Route.trusted("Accept") == [:relay_reply, :follow_accept, :join_reply, :quote_accept]
    assert Route.trusted("Reject") == [:relay_reply, :join_reply, :quote_reject]
  end

  test "a Create is looked at as a letter and as a post; each handler decides" do
    assert Route.trusted("Create") == [:dm, :mirror_create]
  end

  test "a trusted Announce notifies and materialises; a forwarded one only materialises" do
    assert Route.trusted("Announce") == [:notify_boost, :materialize_boost]
    assert Route.forwarded("Announce") == [:materialize_boost, :relayed]
  end

  test "a Delete is offered to the note mirror and to the actor's own close" do
    assert Route.trusted("Delete") == [:delete, :actor_delete]
  end

  test "Block and Flag are accepted with nothing acting on them" do
    assert Route.trusted("Block") == []
    assert Route.trusted("Flag") == []
  end

  test "a forwarded copy never reaches a handler that trusts the inline body" do
    inline = [:dm, :mirror_create, :notify_boost, :reaction, :pin, :delete, :actor_delete, :move, :undo]

    for kind <- Route.kinds(), step <- Route.forwarded(kind) do
      refute step in inline, "#{kind} forwarded reaches #{step}"
    end
  end

  test "an unknown or missing type reaches nothing on the trusted path" do
    assert Route.trusted("Dance") == []
    assert Route.trusted(nil) == []
  end
end
