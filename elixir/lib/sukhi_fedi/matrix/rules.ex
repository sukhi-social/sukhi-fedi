# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Rules do
  @moduledoc """
  The one place that answers "may this event enter the room?"
  (docs/MATRIX_POLYJUICE_PLAN.ja.md §3).

  Every event a room takes in — one we build for a local user, and later one
  that comes from another server — is checked here and nowhere else. Two
  implementations answer, through the `:matrix_rules` seam of
  `SukhiFedi.Backend`:

    * `SukhiFedi.Matrix.Rules.Polyjuice` — `polyjuice_util`'s auth rules. The
      primary in stage 2: its answer is the one used.
    * `SukhiFedi.Matrix.Rules.Sara` — the rules written in sara, run as a
      resident process (sara/matrix/runtime). A shadow in stage 2: asked the
      same question when `MATRIX_SARA_BIN` names the binary, its disagreements
      logged, its answer never used. It becomes the primary in stage 3, once
      the shadow has been quiet, because state resolution is sara's and
      "may it enter" must be decided in one place.

  What comes in has already passed the edge: the event's shape, its hashes
  and signatures, and that its `auth_events` are the right ones. The rules
  see only the event and the state it is checked against.
  """

  alias SukhiFedi.Backend

  @typedoc "A PDU, as a map of its JSON (with `event_id` from room version 3 on)."
  @type event :: map()

  @typedoc "The state an event is checked against: `{type, state_key}` to the event."
  @type state :: %{optional({String.t(), String.t()}) => event()}

  @type verdict :: :allowed | :rejected

  @doc "May `event` enter, checked against `state`?"
  @callback check(event(), state()) :: verdict()

  @doc "May `event` enter, checked against `state`? The primary's answer."
  @spec check(event(), state()) :: verdict()
  def check(event, state) when is_map(event) and is_map(state),
    do: Backend.call(:matrix_rules, :check, [event, state])

  @doc """
  The room version an event is checked under: from the create event (the
  event itself, or the one in `state`). Room version 1 and versions
  `polyjuice_util` does not know are refused (plan §6 Q4).
  """
  @spec room_version(event(), state()) :: {:ok, String.t()} | :error
  def room_version(event, state) do
    create =
      case event do
        %{"type" => "m.room.create", "state_key" => ""} -> event
        _ -> Map.get(state, {"m.room.create", ""})
      end

    case create do
      %{"content" => %{"room_version" => version}} when is_binary(version) -> supported(version)
      _ -> :error
    end
  end

  defp supported("1"), do: :error

  defp supported(version) do
    if version in Polyjuice.Util.RoomVersion.supported_versions(), do: {:ok, version}, else: :error
  end

  @doc "The state as `{type, state_key} => event`, from a list of state events."
  @spec state_of([event()]) :: state()
  def state_of(events) when is_list(events) do
    Map.new(events, fn %{"type" => type, "state_key" => key} = e -> {{type, key}, e} end)
  end
end
