# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.AdminInvites do
  @moduledoc """
  Invite codes for gov.sukhi.social (`/admin/invite_codes` until gov
  takes over). Transport only: the codes, and the audit row each new one
  writes, are `SukhiFedi.InviteCodes`'.

    * `GET  /api/admin/invite_codes` — the newest 100, each with who
      issued it, in whose name, how many have used it and who
    * `POST /api/admin/invite_codes` — mint one, issued by the admin
      calling. JSON body, every key optional:
      `max_uses` (a whole number, 1 or more; default 1),
      `on_behalf` (a local username, `@` optional: the invite greets in
      their name), `note`, `expires_at` (ISO 8601, in the future).
      Answers the new code.

  The list is a bare array: there are rarely more than a few dozen codes,
  and the newest are the ones an admin looks for. Admin-only through its
  scope (the router, `SukhiApi.AdminAuth`).
  """

  use SukhiApi.Capability

  alias SukhiApi.GatewayRpc
  alias SukhiApi.Views.AdminInvite

  @limit 100

  @impl true
  def routes do
    [
      {:get, "/api/admin/invite_codes", &list/1, scope: "admin:read"},
      {:post, "/api/admin/invite_codes", &create/1, scope: "admin:write"}
    ]
  end

  def list(_req) do
    case GatewayRpc.run(SukhiFedi.InviteCodes, :list, [[limit: @limit]]) do
      {:ok, codes} when is_list(codes) -> ok(200, AdminInvite.render_list(codes, DateTime.utc_now()))
      {:unavailable, why} -> ok(503, GatewayRpc.unavailable_body(why))
      _ -> ok(500, %{error: "internal_error"})
    end
  end

  def create(req) do
    admin = req.assigns.current_account

    with {:ok, opts} <- options(decode_body(req)),
         {:ok, opts} <- on_behalf(opts),
         {:ok, code} <- GatewayRpc.run(SukhiFedi.InviteCodes, :issue, [admin.id, opts]) do
      ok(200, AdminInvite.render(code, DateTime.utc_now()))
    else
      {:invalid, field, message} -> ok(422, %{error: "validation_failed", details: %{field => [message]}})
      {:unavailable, why} -> ok(503, GatewayRpc.unavailable_body(why))
      _ -> ok(500, %{error: "internal_error"})
    end
  end

  # The body, checked: what `InviteCodes.issue/2` takes, plus the handle
  # still to be looked up.
  defp options(body) do
    with {:ok, max_uses} <- max_uses(Map.get(body, "max_uses")),
         {:ok, expires_at} <- expires_at(Map.get(body, "expires_at")) do
      {:ok,
       [
         max_uses: max_uses,
         expires_at: expires_at,
         note: text(Map.get(body, "note")),
         on_behalf: handle(Map.get(body, "on_behalf"))
       ]}
    end
  end

  defp max_uses(nil), do: {:ok, 1}
  defp max_uses(n) when is_integer(n) and n >= 1, do: {:ok, n}
  defp max_uses(_), do: {:invalid, :max_uses, "must be a whole number, 1 or more"}

  defp expires_at(nil), do: {:ok, nil}

  defp expires_at(s) when is_binary(s) do
    with {:ok, at, _offset} <- DateTime.from_iso8601(s),
         :gt <- DateTime.compare(at, DateTime.utc_now()) do
      {:ok, DateTime.truncate(at, :second)}
    else
      _ -> {:invalid, :expires_at, "must be a time in the future (ISO 8601)"}
    end
  end

  defp expires_at(_), do: {:invalid, :expires_at, "must be a time in the future (ISO 8601)"}

  defp text(s) when is_binary(s) do
    case String.trim(s) do
      "" -> nil
      t -> t
    end
  end

  defp text(_), do: nil

  defp handle(s) when is_binary(s) do
    case s |> String.trim() |> String.trim_leading("@") |> String.downcase() do
      "" -> nil
      h -> h
    end
  end

  defp handle(_), do: nil

  # An empty `on_behalf` is the admin's own name. A name that is given must
  # be a local account: a code that greets a visitor with a blank is no use.
  defp on_behalf(opts) do
    case Keyword.pop(opts, :on_behalf) do
      {nil, opts} ->
        {:ok, opts}

      {name, opts} ->
        case GatewayRpc.run(SukhiFedi.Accounts, :by_local_username, [name]) do
          {:ok, %{id: id}} -> {:ok, Keyword.put(opts, :on_behalf_of_id, id)}
          {:ok, nil} -> {:invalid, :on_behalf, "no local account has that name"}
          other -> other
        end
    end
  end

  defp decode_body(req) do
    case JSON.decode(req[:body] || "") do
      {:ok, %{} = body} -> body
      _ -> %{}
    end
  end

  defp ok(status, body) do
    {:ok, %{status: status, body: JSON.encode!(body), headers: [{"content-type", "application/json"}]}}
  end
end
