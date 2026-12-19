# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AP.ExtractActorTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.AP.Instructions.Extract

  @bob "https://remote.test/users/bob"

  test "an embedded actor becomes its id" do
    activity = %{"type" => "Like", "actor" => %{"id" => @bob, "type" => "Person"}}
    assert Extract.with_actor_id(activity) == %{"type" => "Like", "actor" => @bob}
  end

  test "a JSON-LD @id is read the same" do
    assert %{"actor" => @bob} = Extract.with_actor_id(%{"actor" => %{"@id" => @bob}})
  end

  test "a bare id, a missing actor and a non-map are left alone" do
    assert Extract.with_actor_id(%{"actor" => @bob}) == %{"actor" => @bob}
    assert Extract.with_actor_id(%{"type" => "Like"}) == %{"type" => "Like"}
    assert Extract.with_actor_id(nil) == nil
  end

  test "an embedded actor with no id stays embedded" do
    activity = %{"actor" => %{"type" => "Person"}}
    assert Extract.with_actor_id(activity) == activity
  end
end
