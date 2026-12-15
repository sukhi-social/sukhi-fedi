# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Views.AdminRelay do
  @moduledoc """
  JSON for a relay this server follows (`SukhiFedi.Views.Relay`).
  `state` is what the relay answered: `"pending"` (no answer yet),
  `"accepted"` or `"rejected"`.
  """

  alias SukhiApi.Views.{Id, Timestamp}

  @spec render(map()) :: map()
  def render(relay) do
    %{
      id: Id.encode(relay.id),
      actor_uri: Map.get(relay, :actor_uri),
      inbox_uri: Map.get(relay, :inbox_uri),
      state: Map.get(relay, :state),
      decided_by_id: Id.encode(Map.get(relay, :decided_by_id)),
      created_at: Timestamp.iso8601(Map.get(relay, :registered_at))
    }
  end

  @spec render_list([map()]) :: [map()]
  def render_list(relays) when is_list(relays), do: Enum.map(relays, &render/1)
end
