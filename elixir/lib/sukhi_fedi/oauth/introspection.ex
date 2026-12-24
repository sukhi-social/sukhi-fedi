# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.OAuth.Introspection do
  @moduledoc """
  Token introspection (RFC 7662) for one confidential client: a resource
  server that takes our tokens but does not share our database (sukhi-matrix).
  The same client may ask for a local account's public profile, and for the
  Matrix devices it is signed in on.

  The client is set by `OAUTH_INTROSPECTION_CLIENT_ID` and
  `OAUTH_INTROSPECTION_CLIENT_SECRET`; unset, there is no such endpoint. This
  is the one place that says who may ask and what they are told.
  """

  alias SukhiFedi.{Accounts, MatrixServer, OAuth}

  @doc "Whether an introspection client is set."
  @spec configured?() :: boolean()
  def configured?, do: client() != nil

  @doc "Whether `authorization` (the header's value) is the client's Basic credentials."
  @spec client?(String.t() | nil) :: boolean()
  def client?(authorization) when is_binary(authorization) do
    # The scheme's name is case-insensitive (RFC 9110 §11.1). The values are
    # compared as sent: config/runtime.exs keeps them to characters that
    # form-encoding (RFC 6749 §2.3.1) leaves unchanged.
    with [scheme, given] <- String.split(authorization, " ", parts: 2),
         "basic" <- String.downcase(scheme),
         {id, secret} <- client() do
      Plug.Crypto.secure_compare(given, Base.encode64(id <> ":" <> secret))
    else
      _ -> false
    end
  end

  def client?(_), do: false

  @doc """
  Whether `conn` is the client itself asking. The gateway's rate limit and
  admission queue let it through: it asks once for every request it serves,
  all from one address, and does not wait in line.
  """
  @spec request?(Plug.Conn.t()) :: boolean()
  def request?(%Plug.Conn{request_path: "/oauth/introspect"} = conn), do: from_client?(conn)

  def request?(%Plug.Conn{method: "GET", path_info: ["oauth", "resource", "users", _ | rest]} = conn)
      when rest in [[], ["devices"]],
      do: from_client?(conn)

  def request?(_), do: false

  defp from_client?(conn),
    do: conn |> Plug.Conn.get_req_header("authorization") |> List.first() |> client?()

  @doc """
  Answer the client about `token`. Anything that is not a live token of a
  local account in good standing is `%{"active" => false}`, with no reason.
  """
  @spec introspect(String.t() | nil, term()) :: {:ok, map()} | {:error, :off | :unauthorized}
  def introspect(authorization, token), do: as_client(authorization, fn -> claims(token) end)

  @doc """
  The name and picture of the local account `username`, for the client. An
  account that is suspended or closed, and one that never was, are all
  `:not_found`.
  """
  @spec profile(String.t() | nil, term()) ::
          {:ok, map() | :not_found} | {:error, :off | :unauthorized}
  def profile(authorization, username),
    do: as_client(authorization, fn -> public_profile(username) end)

  @doc """
  The Matrix devices the local account `username` is signed in on, for the
  client: `%{"username", "devices" => [%{"device_id", "display_name", "last_seen_ts"}]}`,
  the name being the app's. `:not_found` as for `profile/2`.
  """
  @spec devices(String.t() | nil, term()) ::
          {:ok, map() | :not_found} | {:error, :off | :unauthorized}
  def devices(authorization, username),
    do: as_client(authorization, fn -> signed_in_devices(username) end)

  defp as_client(authorization, answer) do
    cond do
      not configured?() -> {:error, :off}
      not client?(authorization) -> {:error, :unauthorized}
      true -> {:ok, answer.()}
    end
  end

  defp public_profile(username) do
    with %{} = account <- in_good_standing(username) do
      %{
        "username" => account.username,
        "display_name" => account.display_name,
        "avatar_url" => account.avatar_url
      }
    end
  end

  defp signed_in_devices(username) do
    with %{} = account <- in_good_standing(username),
         do: %{"username" => account.username, "devices" => MatrixServer.devices(account.id)}
  end

  defp in_good_standing(username) when is_binary(username) and username != "" do
    case Accounts.by_local_username(username) do
      %{suspended_at: nil} = account -> account
      _ -> :not_found
    end
  end

  defp in_good_standing(_), do: :not_found

  # Only a token answered as active counts as used.
  defp claims(token) when is_binary(token) and token != "" do
    case OAuth.peek_bearer(token) do
      {:ok, %{account: %{domain: nil, suspended_at: nil} = account} = found} ->
        OAuth.touch_token(found.token_id)

        %{
          "active" => true,
          "sub" => account.id,
          "username" => account.username,
          "scope" => Enum.join(found.scopes, " "),
          "client_id" => found.app.client_id,
          "token_type" => "Bearer"
        }

      _ ->
        inactive()
    end
  end

  defp claims(_), do: inactive()

  defp inactive, do: %{"active" => false}

  defp client, do: Application.get_env(:sukhi_fedi, :introspection_client)
end
