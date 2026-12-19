# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.OAuth.Introspection do
  @moduledoc """
  Token introspection (RFC 7662) for one confidential client: a resource
  server that takes our tokens but does not share our database (sukhi-matrix).

  The client is set by `OAUTH_INTROSPECTION_CLIENT_ID` and
  `OAUTH_INTROSPECTION_CLIENT_SECRET`; unset, there is no such endpoint. This
  is the one place that says who may ask and what they are told.
  """

  alias SukhiFedi.OAuth

  @doc "Whether an introspection client is set."
  @spec configured?() :: boolean()
  def configured?, do: client() != nil

  @doc "Whether `authorization` (the header's value) is the client's Basic credentials."
  @spec client?(String.t() | nil) :: boolean()
  def client?("Basic " <> given) do
    case client() do
      {id, secret} -> Plug.Crypto.secure_compare(given, Base.encode64(id <> ":" <> secret))
      nil -> false
    end
  end

  def client?(_), do: false

  @doc """
  Answer the client about `token`. Anything that is not a live token of a
  local account in good standing is `%{"active" => false}`, with no reason.
  """
  @spec introspect(String.t() | nil, term()) :: {:ok, map()} | {:error, :off | :unauthorized}
  def introspect(authorization, token) do
    cond do
      not configured?() -> {:error, :off}
      not client?(authorization) -> {:error, :unauthorized}
      true -> {:ok, claims(token)}
    end
  end

  defp claims(token) when is_binary(token) and token != "" do
    case OAuth.verify_bearer(token) do
      {:ok, %{account: %{domain: nil, suspended_at: nil} = account, app: app, scopes: scopes}} ->
        %{
          "active" => true,
          "sub" => account.id,
          "username" => account.username,
          "scope" => Enum.join(scopes, " "),
          "client_id" => app.client_id,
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
