# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Views.AdminServer do
  @moduledoc """
  JSON for another server (`SukhiFedi.Views.Server`) on one of the admin's
  lists: the bubble, the map. What it runs, and whether we can still
  reach it, said as a state (`"reachable"`, `"failing"`, `"gone_quiet"`,
  `"unknown"`) rather than a bare failure count.
  """

  alias SukhiApi.Views.{Id, Timestamp}

  @spec render(map()) :: map()
  def render(server) do
    %{
      domain: Map.get(server, :domain),
      software: Map.get(server, :software_name),
      version: Map.get(server, :version),
      reach: reach(server),
      consecutive_failures: Map.get(server, :consecutive_failures) || 0,
      last_polled_at: Timestamp.iso8601(Map.get(server, :last_polled_at)),
      decided_by_id: Id.encode(Map.get(server, :decided_by_id)),
      created_at: Timestamp.iso8601(Map.get(server, :registered_at))
    }
  end

  @spec render_list([map()]) :: [map()]
  def render_list(servers) when is_list(servers), do: Enum.map(servers, &render/1)

  defp reach(server) do
    cond do
      Map.get(server, :inactive) == true -> "gone_quiet"
      (Map.get(server, :consecutive_failures) || 0) > 0 -> "failing"
      is_nil(Map.get(server, :last_polled_at)) -> "unknown"
      true -> "reachable"
    end
  end
end
