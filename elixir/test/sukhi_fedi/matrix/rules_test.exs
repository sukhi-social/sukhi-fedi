# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.RulesTest do
  # "May this event enter the room?" for rooms of this server's own users
  # (plan §4, stage 2), asked of polyjuice_util (the primary) and, where a C
  # compiler can build sara/matrix/runtime, of the sara rules (the shadow).
  # Both must give the same answer to every question here.
  use ExUnit.Case, async: true

  alias SukhiFedi.Matrix.Rules

  @alice "@alice:sukhi.social"
  @bob "@bob:sukhi.social"

  # A room `alice` made and joined, with a power-levels event (state needs 50)
  # and the join rule given. Room version 12 names the room by its create
  # event and makes its creator all-powerful, so the power levels list nobody.
  defp room(version, join_rule \\ "public") do
    {create, room_id, users} =
      case version do
        "12" ->
          {%{"event_id" => "$create12"}, "!create12", %{}}

        _ ->
          {%{"event_id" => "$create11", "room_id" => "!r:sukhi.social"}, "!r:sukhi.social",
           %{@alice => 100}}
      end

    create =
      Map.merge(create, %{
        "type" => "m.room.create",
        "state_key" => "",
        "sender" => @alice,
        "origin_server_ts" => 1,
        "auth_events" => [],
        "prev_events" => [],
        "content" => %{"room_version" => version}
      })

    ev = fn id, type, sender, content, key ->
      %{
        "event_id" => id,
        "room_id" => room_id,
        "type" => type,
        "sender" => sender,
        "origin_server_ts" => 2,
        "auth_events" => [],
        "prev_events" => [],
        "content" => content
      }
      |> then(&if(key, do: Map.put(&1, "state_key", key), else: &1))
    end

    state =
      Rules.state_of([
        create,
        ev.("$ma", "m.room.member", @alice, %{"membership" => "join"}, @alice),
        ev.("$pl", "m.room.power_levels", @alice,
          %{"users" => users, "state_default" => 50, "events_default" => 0}, ""),
        ev.("$jr", "m.room.join_rules", @alice, %{"join_rule" => join_rule}, "")
      ])

    {state, ev}
  end

  # {name, event, state, the answer}, for one room version.
  defp cases(version) do
    {state, ev} = room(version)
    {invite_only, _} = room(version, "invite")
    bob_join = ev.("$bj", "m.room.member", @bob, %{"membership" => "join"}, @bob)
    with_bob = Map.put(state, {"m.room.member", @bob}, bob_join)

    [
      {"the create event", state[{"m.room.create", ""}], %{}, :allowed},
      {"a message from a member", ev.("$m1", "m.room.message", @alice, %{"body" => "hi"}, nil),
       state, :allowed},
      {"a message from someone not in the room",
       ev.("$m2", "m.room.message", @bob, %{"body" => "hi"}, nil), state, :rejected},
      {"joining a public room", bob_join, state, :allowed},
      {"joining an invite-only room uninvited", bob_join, invite_only, :rejected},
      {"a state event below state_default", ev.("$n1", "m.room.name", @bob, %{"name" => "x"}, ""),
       with_bob, :rejected},
      {"a state event from the creator", ev.("$n2", "m.room.name", @alice, %{"name" => "x"}, ""),
       state, :allowed}
    ]
  end

  for version <- ~w(11 12) do
    @version version

    test "polyjuice_util answers room version #{version} as the spec does" do
      for {name, event, state, answer} <- cases(@version) do
        assert Rules.Polyjuice.check(event, state) == answer, "#{@version}: #{name}"
      end
    end
  end

  test "room version 1 and unknown versions are refused before any rule" do
    for version <- ["1", "999"] do
      {state, ev} = room("11")
      state = put_in(state[{"m.room.create", ""}]["content"]["room_version"], version)
      message = ev.("$m", "m.room.message", @alice, %{"body" => "hi"}, nil)

      assert Rules.room_version(message, state) == :error
      assert Rules.Polyjuice.check(message, state) == :rejected
    end
  end

  test "the facade asks the primary" do
    {state, ev} = room("11")
    assert Rules.check(ev.("$m", "m.room.message", @alice, %{"body" => "hi"}, nil), state) == :allowed
  end

  describe "the sara rules" do
    setup do
      case build_sara() do
        {:ok, bin} ->
          name = :"sara_rules_#{System.unique_integer([:positive])}"
          start_supervised!({Rules.Sara, bin: bin, name: name})
          {:ok, server: name}

        # CI has one: there, a missing compiler would quietly skip the comparison.
        :no_compiler ->
          if System.get_env("CI"), do: flunk("no C compiler to build sara/matrix/runtime")
          {:ok, server: nil}
      end
    end

    test "give polyjuice_util's answer to every question", %{server: server} do
      if server do
        for version <- ~w(11 12), {name, event, state, answer} <- cases(version) do
          assert sara(server, event, state) == answer, "#{version}: #{name}"
        end
      end
    end

    test "an unreadable request is an error, never an allowed", %{server: server} do
      if server do
        assert {:ok, %{"error" => _}} =
                 Rules.Sara.ask(%{"check" => %{"type" => "m.room.message"}, "auth" => []}, server)
      end
    end

    test "with no binary, every question is an error" do
      name = :"sara_rules_none_#{System.unique_integer([:positive])}"
      start_supervised!({Rules.Sara, bin: nil, name: name}, id: name)
      assert {:error, :no_binary} = Rules.Sara.ask(%{"check" => %{}, "auth" => []}, name)
    end
  end

  # The same request Rules.Sara.check sends, to a named server.
  defp sara(server, event, state) do
    case Rules.Sara.ask(%{"check" => event, "auth" => Map.values(state)}, server) do
      {:ok, %{"allowed" => true}} -> :allowed
      {:ok, %{"rejected" => _}} -> :rejected
      other -> other
    end
  end

  # sara/matrix/runtime/cc.sh builds the binary from the C in the repository.
  # Once per version of the C; without a C compiler the sara tests have
  # nothing to ask.
  defp build_sara do
    runtime = Path.expand("../sara/matrix/runtime", File.cwd!())
    c = File.read!(Path.join(runtime, "gen/serve.c"))
    out = Path.join(System.tmp_dir!(), "sukhi-matrix-sara-#{:erlang.phash2(c)}")

    cond do
      File.exists?(out) ->
        {:ok, out}

      System.find_executable("cc") == nil ->
        :no_compiler

      true ->
        cc = Path.join(runtime, "cc.sh")
        tmp = out <> ".#{System.unique_integer([:positive])}"
        {_, 0} = System.cmd("sh", [cc, tmp], stderr_to_stdout: true)
        File.rename!(tmp, out)
        {:ok, out}
    end
  end
end
