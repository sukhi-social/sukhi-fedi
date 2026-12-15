# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Views.AdminInvite do
  @moduledoc """
  JSON for an invite code (`SukhiFedi.Schema.InviteCode`, with
  `issued_by`, `on_behalf_of` and `uses: :account` preloaded) in the admin
  API. `state` says at a glance whether it still lets someone in:
  `"open"`, `"used_up"` or `"expired"`.
  """

  alias SukhiApi.Views.{Id, Timestamp}

  @spec render(map(), DateTime.t()) :: map()
  def render(code, now) do
    uses = loaded(Map.get(code, :uses))

    %{
      id: Id.encode(code.id),
      code: Map.get(code, :code),
      note: Map.get(code, :note),
      state: state(code, now),
      max_uses: Map.get(code, :max_uses),
      uses_count: Map.get(code, :uses_count) || 0,
      expires_at: Timestamp.iso8601(Map.get(code, :expires_at)),
      created_at: Timestamp.iso8601(Map.get(code, :created_at)),
      issued_by: person(Map.get(code, :issued_by)),
      on_behalf_of: person(Map.get(code, :on_behalf_of)),
      used_by:
        Enum.map(uses, fn use ->
          %{account: person(Map.get(use, :account)), used_at: Timestamp.iso8601(Map.get(use, :used_at))}
        end)
    }
  end

  @spec render_list([map()], DateTime.t()) :: [map()]
  def render_list(codes, now) when is_list(codes), do: Enum.map(codes, &render(&1, now))

  defp state(code, now) do
    expires_at = Map.get(code, :expires_at)
    max = Map.get(code, :max_uses)
    used = Map.get(code, :uses_count) || 0

    cond do
      match?(%DateTime{}, expires_at) and DateTime.compare(expires_at, now) != :gt -> "expired"
      is_integer(max) and used >= max -> "used_up"
      true -> "open"
    end
  end

  defp person(%{id: id} = account), do: %{id: Id.encode(id), username: Map.get(account, :username)}
  defp person(_), do: nil

  defp loaded(list) when is_list(list), do: list
  defp loaded(_), do: []
end
