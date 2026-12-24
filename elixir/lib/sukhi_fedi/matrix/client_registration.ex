# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.ClientRegistration do
  @moduledoc """
  A Matrix client registering itself with our OAuth server (RFC 7591, as the
  Client-Server API's "OAuth 2.0 API" narrows it). Element and the others
  arrive knowing nothing of us, so they cannot be registered ahead.

  What a client may register is decided here, once; the app itself is made by
  `SukhiFedi.OAuth.register_public_app/1`. The rules:

    * `client_uri` is an `https` URL. It is who the client says it is, and the
      redirect URIs must belong to it. It may not be on this server's own
      host: a redirect there would be taken for our own web app, which is
      asked no consent (`SukhiApi.Capabilities.OAuth`).
    * `redirect_uris`, for a web client (`application_type` `web`, the
      default): `https` on the `client_uri` host or below it, but not on this
      server's own host, which may be below it (`fedi.example.org` and
      `https://example.org`). For a native
      client: a private-use scheme that is the `client_uri` host (or one below
      it) written backwards (`io.element.app:/callback` for `element.io`), or
      `http` on a loopback address.
    * the client keeps no secret (`token_endpoint_auth_method` `none`), gets
      codes (`response_types` `code`) and refreshes them (`grant_types`
      `authorization_code`, `refresh_token`).

  Anything else in the metadata (logos, policy links) is not kept.

  The app may ask for the Matrix API and name its own device
  (`urn:matrix:client:api:*`; the device scope is checked by
  `SukhiFedi.OAuth`).
  """

  alias SukhiFedi.{Matrix, OAuth}

  @scopes "urn:matrix:client:api:*"
  @max_uris 10
  @max_name 100
  @loopback ["localhost", "127.0.0.1", "::1"]
  @grants ["authorization_code", "refresh_token"]

  @doc """
  Register the client the metadata describes. `{:ok, body}` is the 201 answer
  (RFC 7591 §3.2.1); `{:error, code, description}` the 400 one (§3.2.2).
  """
  @spec register(map()) :: {:ok, map()} | {:error, String.t(), String.t()}
  def register(%{} = meta) do
    with {:ok, client_uri} <- client_uri(meta["client_uri"]),
         {:ok, type} <- application_type(meta["application_type"]),
         {:ok, uris} <- redirect_uris(meta["redirect_uris"], type, client_uri.host),
         :ok <- auth_method(meta["token_endpoint_auth_method"]),
         {:ok, grants} <- grant_types(meta["grant_types"]),
         {:ok, responses} <- response_types(meta["response_types"]),
         name = name(meta["client_name"], client_uri.host),
         {:ok, app} <-
           made(
             OAuth.register_public_app(%{
               name: name,
               redirect_uris: uris,
               scopes: @scopes,
               website: URI.to_string(client_uri)
             })
           ) do
      {:ok,
       %{
         "client_id" => app.client_id,
         "client_id_issued_at" => System.system_time(:second),
         "client_name" => name,
         "client_uri" => URI.to_string(client_uri),
         "application_type" => type,
         "redirect_uris" => uris,
         "token_endpoint_auth_method" => "none",
         "grant_types" => grants,
         "response_types" => responses
       }}
    end
  end

  def register(_), do: metadata("the body must be a JSON object")

  defp client_uri(uri) when is_binary(uri) do
    case URI.new(uri) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil} = parsed} when is_binary(host) and host != "" ->
        if String.downcase(host) == own_host(),
          do: metadata("client_uri may not be on this server"),
          else: {:ok, parsed}

      _ ->
        metadata("client_uri must be an https URL")
    end
  end

  defp client_uri(_), do: metadata("client_uri is required")

  defp own_host, do: Matrix.server_name() |> String.split(":") |> hd() |> String.downcase()

  defp application_type(nil), do: {:ok, "web"}
  defp application_type(type) when type in ["web", "native"], do: {:ok, type}
  defp application_type(_), do: metadata("application_type must be web or native")

  defp redirect_uris([_ | _] = uris, type, host) when length(uris) <= @max_uris do
    if Enum.all?(uris, &(is_binary(&1) and allowed_redirect?(&1, type, String.downcase(host)))),
      do: {:ok, uris},
      else: {:error, "invalid_redirect_uri", "a redirect URI does not belong to client_uri"}
  end

  defp redirect_uris(_, _, _),
    do: {:error, "invalid_redirect_uri", "redirect_uris must list 1 to #{@max_uris} URIs"}

  # The URIs are kept joined by spaces, so none may hold one; and none may
  # carry a fragment (RFC 6749 §3.1.2).
  defp allowed_redirect?(uri, type, host) do
    with false <- String.match?(uri, ~r/\s/),
         {:ok, %URI{fragment: nil, userinfo: nil} = u} <- URI.new(uri) do
      https_below?(u, host) or (type == "native" and (loopback?(u) or private_scheme?(u, host)))
    else
      _ -> false
    end
  end

  defp https_below?(%URI{scheme: "https", host: h}, host) when is_binary(h) do
    h = String.downcase(h)
    h != own_host() and below?(h, host)
  end

  defp https_below?(_, _), do: false

  defp loopback?(%URI{scheme: "http", host: h}), do: h in @loopback
  defp loopback?(_), do: false

  # `io.element.app:/callback`: the scheme read backwards is a name at or
  # below the client's host, and there is no authority part.
  defp private_scheme?(%URI{scheme: scheme, host: nil}, host) when is_binary(scheme) do
    String.contains?(scheme, ".") and
      below?(scheme |> String.downcase() |> String.split(".") |> Enum.reverse() |> Enum.join("."), host)
  end

  defp private_scheme?(_, _), do: false

  defp below?(name, host), do: name == host or String.ends_with?(name, "." <> host)

  defp auth_method("none"), do: :ok
  defp auth_method(_), do: metadata("token_endpoint_auth_method must be none: this server registers only public clients")

  defp grant_types(nil), do: {:ok, ["authorization_code"]}

  defp grant_types(grants) when is_list(grants) do
    if "authorization_code" in grants and Enum.all?(grants, &(&1 in @grants)),
      do: {:ok, Enum.uniq(grants)},
      else: metadata("grant_types may be authorization_code and refresh_token")
  end

  defp grant_types(_), do: metadata("grant_types must be a list")

  defp response_types(nil), do: {:ok, ["code"]}
  defp response_types(["code"]), do: {:ok, ["code"]}
  defp response_types(_), do: metadata("response_types must be [\"code\"]")

  defp name(name, host) when is_binary(name) do
    case String.trim(name) do
      "" -> host
      trimmed -> String.slice(trimmed, 0, @max_name)
    end
  end

  defp name(_, host), do: host

  defp made({:ok, app}), do: {:ok, app}
  defp made({:error, _}), do: metadata("the client could not be registered")

  defp metadata(description), do: {:error, "invalid_client_metadata", description}
end
