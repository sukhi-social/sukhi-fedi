# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.AdminAuth do
  @moduledoc """
  The one place that decides "is this caller an admin?" for the REST
  surface. `SukhiApi.Router` calls `check/2` right after the scope
  check, for every route, so no handler has to remember to.

  A route is admin-only when either

    * its `scope:` names an admin scope (`admin`, `admin:read`,
      `admin:write`, …) — every `/api/admin/*` route, so a new one is
      covered by writing its scope, or
    * its opts carry `admin: true` — for the few admin-only routes that
      ride an ordinary scope (making a deco board, making a bot), where
      the site's own cookie must still be able to reach them.

  On such a route the bound account must have `is_admin: true`;
  anything else is `403 {"error": "admin_required"}`, the shape the
  gov client (`web-gov/src/api.js`) already reads. Handlers on an
  admin-only route take the admin from `req.assigns.current_account`
  and never check it again.

  The scope check comes first, so a token without the admin scope is
  still `insufficient_scope`.
  """

  @spec check(map(), keyword()) :: :ok | {:error, 403, map()}
  def check(req, opts) do
    cond do
      not admin_only?(opts) -> :ok
      admin?(req) -> :ok
      true -> {:error, 403, %{error: "admin_required"}}
    end
  end

  @doc "True when a route's opts make it admin-only (see the moduledoc)."
  @spec admin_only?(keyword()) :: boolean()
  def admin_only?(opts) do
    Keyword.get(opts, :admin) == true or admin_scope?(Keyword.get(opts, :scope))
  end

  defp admin_scope?(scope) when is_binary(scope) do
    scope
    |> String.split(~r/\s+/, trim: true)
    |> Enum.any?(&(&1 == "admin" or String.starts_with?(&1, "admin:")))
  end

  defp admin_scope?(_), do: false

  defp admin?(%{assigns: %{current_account: %{is_admin: true}}}), do: true
  defp admin?(_req), do: false
end
