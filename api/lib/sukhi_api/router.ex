# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Router do
  @moduledoc """
  Entry point for `:rpc.call` from the gateway's `SukhiFedi.Web.PluginPlug`.

  Takes a request map (see `SukhiApi.Capability`), finds the matching
  route via `SukhiApi.Registry`, runs the handler, and returns a
  response map wrapped in `{:ok, _}`. Handler crashes are caught and
  converted to 500 responses so the gateway never sees `{:badrpc, _}`
  for anything other than a truly unreachable node.

  ## Path matching

  Routes support `:name` placeholder segments. For example, a route
  pattern of `/api/v1/monitors/:id` matches `/api/v1/monitors/42` and
  exposes `%{"id" => "42"}` to the handler via `req[:path_params]`.

  ## Authentication

  When a route is declared with a 4-tuple `{method, path, handler, opts}`
  and `opts` contains `scope: "<scope>"`, the router parses the
  `Authorization: Bearer <token>` header, calls
  `SukhiFedi.OAuth.verify_bearer/1` on the gateway, and rejects requests
  with 401 (no/invalid token), 403 (insufficient scope), or 503
  (gateway unreachable). On success, the bound account, app, and
  granted scopes are placed on `req[:assigns]` for the handler.

  ### Admin-only routes

  Right after the scope check, `SukhiApi.AdminAuth.check/2` refuses a
  non-admin account on any route whose scope is an admin scope or whose
  opts carry `admin: true` (403 `admin_required`). It is the only
  "is this an admin?" check on this surface; handlers do not repeat it.
  On those routes the credential is verified afresh (`TokenCache`'s
  `:fresh`), not taken from the 60-second cache, so an account that was
  just demoted is refused on its very next admin request.

  ### The first-party cookie

  With no bearer, the `session_token` cookie (the login cookie the
  gateway mints — `SukhiFedi.Web.Auth.SessionCookie`) names the viewer
  instead, with the site's own scopes (`read write push`) and no app.
  It is what lets the SPA at `natadeco.com` and `travel.natadeco.com`
  share one login without a token in `localStorage`.

  A browser sends that cookie on its own, so it is a *softer*
  credential than a bearer: one that no longer resolves is simply not
  a viewer (anonymous on a public route, 401 on a scoped one) rather
  than a 401 everywhere. And a write (anything but GET/HEAD/OPTIONS)
  counts only with `x-requested-with: natadeco` on the request — the
  one thing a cross-site form or image tag cannot add. Without it, a
  write on a public route runs anonymous and a scoped one is a 403,
  so the cookie can never be ridden from another site. CORS stays
  `*` without `allow-credentials`, so no third-party origin can send
  it either.
  """

  require Logger

  alias SukhiApi.{AdminAuth, Registry, TokenCache, TokenRateLimit}

  @spec handle(map()) :: {:ok, map()}
  def handle(%{} = req) do
    case find_route(req) do
      {:ok, handler, pattern, params, opts} ->
        req = Map.put(req, :path_params, params)

        with {:ok, req} <- authenticate(req, opts),
             :ok <- AdminAuth.check(req, opts) do
          run(handler, req, pattern)
        else
          {:error, status, body} -> {:ok, json(status, body)}
        end

      :not_found ->
        {:ok, json(404, %{error: "not_found", path: Map.get(req, :path)})}
    end
  end

  # Handler crashes become a 500 so the gateway never sees a `:badrpc`.
  defp run(handler, req, pattern) do
    req |> SukhiApi.ApiIds.to_uuids(pattern) |> handler.()
  rescue
    e ->
      Logger.error("capability handler crashed: " <> Exception.format(:error, e, __STACKTRACE__))
      {:ok, json(500, %{error: Exception.message(e)})}
  end

  defp find_route(req) do
    wanted_method = normalize_method(req[:method])
    wanted_path = req[:path] || ""

    Enum.find_value(Registry.routes(), :not_found, fn route ->
      {m, p, h, opts} = normalize_route(route)

      with true <- normalize_method(m) == wanted_method,
           {:ok, params} <- path_match(p, wanted_path) do
        {:ok, h, p, params, opts}
      else
        _ -> false
      end
    end)
  end

  defp normalize_route({m, p, h}), do: {m, p, h, []}
  defp normalize_route({m, p, h, opts}) when is_list(opts), do: {m, p, h, opts}

  defp normalize_method(m) when is_atom(m), do: m |> Atom.to_string() |> String.upcase()
  defp normalize_method(m) when is_binary(m), do: String.upcase(m)

  # ── auth ──────────────────────────────────────────────────────────────────

  # What the site's own web is granted when it comes in on the cookie.
  @cookie_scopes ~w(read write push)
  @same_site_header {"x-requested-with", "natadeco"}

  defp authenticate(req, opts) do
    required_scope = Keyword.get(opts, :scope)

    case credential(req) do
      :none when is_nil(required_scope) ->
        # Public route, no token: anonymous.
        {:ok, req}

      :none ->
        {:error, 401, %{error: "invalid_token", error_description: "missing bearer token"}}

      {:bearer, token} ->
        # Public route, but auth is *optional*, not ignored: a caller
        # presenting a token gets their viewer context (own DMs via
        # /statuses/:id, favourite flags on public timelines, …). A
        # token that is sent but does not verify is still a 401 —
        # silently downgrading a logged-in caller to anonymous would
        # 404 their own posts.
        verify_and_attach(req, token, required_scope, freshness(opts))

      {:cookie, token} ->
        cookie_attach(req, token, required_scope, freshness(opts))

      :cookie_without_header when is_nil(required_scope) ->
        {:ok, req}

      :cookie_without_header ->
        {:error, 403,
         %{
           error: "same_site_required",
           error_description:
             "a write on the session cookie needs the x-requested-with: natadeco header"
         }}
    end
  end

  # The one credential this request is judged by. A bearer always wins
  # (a Mastodon client on a browser that also holds the site's cookie
  # is still that client). The cookie counts on a read, or on a write
  # that carries the same-site header — see the moduledoc.
  defp credential(req) do
    case bearer_token(req) do
      {:ok, token} ->
        {:bearer, token}

      {:error, :missing_token} ->
        case cookie_token(req) do
          nil -> :none
          token ->
            if safe_method?(req) or same_site?(req),
              do: {:cookie, token},
              else: :cookie_without_header
        end
    end
  end

  # Admin-only routes never trust a cached is_admin (see the moduledoc).
  defp freshness(opts) do
    if AdminAuth.admin_only?(opts), do: :fresh, else: TokenCache.default_ttl_ms()
  end

  defp cookie_attach(req, token, required_scope, ttl) do
    with :ok <- charge_rate_limit(token),
         {:ok, account} <- TokenCache.session(token, ttl),
         :ok <- check_scope(required_scope, @cookie_scopes) do
      assigns =
        req
        |> Map.get(:assigns, %{})
        |> Map.merge(%{
          current_account: account,
          current_app: nil,
          scopes: @cookie_scopes,
          auth: :cookie
        })

      {:ok, Map.put(req, :assigns, assigns)}
    else
      {:error, :no_session} when is_nil(required_scope) ->
        {:ok, req}

      {:error, :no_session} ->
        {:error, 401, %{error: "invalid_token", error_description: "session expired"}}

      {:error, :insufficient_scope} ->
        {:error, 403,
         %{
           error: "insufficient_scope",
           error_description: "this endpoint requires scope #{required_scope}",
           scope: required_scope
         }}

      {:unavailable, why} ->
        {:error, 503, SukhiApi.GatewayRpc.unavailable_body(why)}

      {:error, :rate_limited, retry_after} ->
        {:error, 429, %{error: "rate_limited", retry_after: retry_after}}
    end
  end

  defp safe_method?(req), do: normalize_method(req[:method] || "GET") in ~w(GET HEAD OPTIONS)

  defp same_site?(req) do
    {name, value} = @same_site_header
    header(req, name) == value
  end

  defp cookie_token(req) do
    case header(req, "cookie") do
      nil ->
        nil

      cookie ->
        cookie
        |> String.split(";", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.find_value(fn pair ->
          case String.split(pair, "=", parts: 2) do
            ["session_token", value] when value != "" -> value
            _ -> nil
          end
        end)
    end
  end

  defp header(req, name) do
    Enum.find_value(req[:headers] || [], fn {k, v} ->
      if String.downcase(to_string(k)) == name, do: to_string(v)
    end)
  end

  # Verify the bearer token and put `current_account` / `current_app` /
  # `scopes` on assigns. `required_scope` is nil on public routes — a
  # valid token then carries no scope requirement (`check_scope/2`).
  defp verify_and_attach(req, token, required_scope, ttl) do
    with :ok <- charge_rate_limit(token),
         {:ok, %{scopes: granted} = ctx} <- TokenCache.verify(token, ttl),
         :ok <- check_scope(required_scope, granted) do
      assigns =
        req
        |> Map.get(:assigns, %{})
        |> Map.merge(%{
          current_account: ctx.account,
          current_app: ctx.app,
          scopes: granted
        })

      {:ok, Map.put(req, :assigns, assigns)}
    else
      # The router's own failures first: `{:error, _}` is also the shape of
      # the gateway's verdict on the token (revoked, expired, …), below.
      {:error, :insufficient_scope} ->
        {:error, 403,
         %{
           error: "insufficient_scope",
           error_description: "this endpoint requires scope #{required_scope}",
           scope: required_scope
         }}

      {:error, :rate_limited, retry_after} ->
        {:error, 429,
         %{
           error: "rate_limited",
           retry_after: retry_after
         }}

      {:error, reason} ->
        {:error, 401, %{error: "invalid_token", error_description: to_string(reason)}}

      {:unavailable, why} ->
        {:error, 503, SukhiApi.GatewayRpc.unavailable_body(why)}

      # An answer in no shape we know is a refusal, never a pass.
      _ ->
        {:error, 401, %{error: "invalid_token"}}
    end
  end

  # Tests inject :gateway_rpc_impl; under that mode the rate-limiter
  # is bypassed too, otherwise canned responses fail under iteration.
  defp charge_rate_limit(token) do
    if Application.get_env(:sukhi_api, :gateway_rpc_impl) == nil do
      TokenRateLimit.hit(token)
    else
      :ok
    end
  end

  defp bearer_token(req) do
    headers = req[:headers] || []

    case Enum.find(headers, fn {k, _} ->
           String.downcase(to_string(k)) == "authorization"
         end) do
      {_, value} ->
        case String.split(to_string(value), " ", parts: 2) do
          [scheme, token] ->
            if String.downcase(scheme) == "bearer" and token != "",
              do: {:ok, String.trim(token)},
              else: {:error, :missing_token}

          _ ->
            {:error, :missing_token}
        end

      nil ->
        case req[:body] do
          %{"i" => token} when is_binary(token) and token != "" ->
            {:ok, String.trim(token)}

          _ ->
            {:error, :missing_token}
        end
    end
  end

  defp check_scope(nil, _granted), do: :ok

  defp check_scope(required, granted) when is_list(granted) do
    needed = String.split(required, ~r/\s+/, trim: true)
    if Enum.all?(needed, &granted?(&1, granted)), do: :ok, else: {:error, :insufficient_scope}
  end

  defp check_scope(_, _), do: {:error, :insufficient_scope}

  # Mastodon の慣例で `read` は `read:*` を、`write` は `write:*` を
  # 包む umbrella scope。granted に "read" があれば "read:statuses" を
  # 要求するハンドラも通す。
  defp granted?(needed, granted) do
    cond do
      needed in granted -> true
      String.contains?(needed, ":") ->
        [umbrella, _sub] = String.split(needed, ":", parts: 2)
        umbrella in granted
      true -> false
    end
  end

  # ── path matching ─────────────────────────────────────────────────────────

  # Pattern matcher supporting `:name` placeholders.
  #   path_match("/foo/:id", "/foo/42") -> {:ok, %{"id" => "42"}}
  #   path_match("/foo", "/foo")        -> {:ok, %{}}
  #   path_match("/foo/:id", "/bar/42") -> :nomatch
  defp path_match(pattern, path) do
    pat_segs = String.split(pattern, "/", trim: true)
    path_segs = String.split(path, "/", trim: true)

    match_segments(pat_segs, path_segs, %{})
  end

  defp match_segments([], [], acc), do: {:ok, acc}
  defp match_segments([], _, _), do: :nomatch
  defp match_segments(_, [], _), do: :nomatch

  defp match_segments([":" <> name | rest_p], [seg | rest_s], acc) do
    match_segments(rest_p, rest_s, Map.put(acc, name, seg))
  end

  defp match_segments([seg | rest_p], [seg | rest_s], acc) do
    match_segments(rest_p, rest_s, acc)
  end

  defp match_segments(_, _, _), do: :nomatch

  defp json(status, body_map) do
    %{
      status: status,
      body: JSON.encode!(body_map),
      headers: [{"content-type", "application/json"}]
    }
  end
end
