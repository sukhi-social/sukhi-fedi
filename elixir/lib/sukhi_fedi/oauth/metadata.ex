# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.OAuth.Metadata do
  @moduledoc """
  What this authorization server says about itself (RFC 8414). The one
  document: `GET /.well-known/oauth-authorization-server` gives it, and so
  does Matrix's `auth_metadata` (`SukhiFedi.Matrix.Client`).

  The registration and account-page entries are Matrix's. They are there in
  two cases (`matrix_sign_in/0`): the `:matrix` addon is on (the homeserver is
  inside sukhi), or an introspection client is set, which is how sukhi-matrix,
  the separate homeserver, is connected. The account page is where a user
  looks after their Matrix devices and keys (`SukhiFedi.MatrixAccount`); a
  sukhi-matrix that asks us but that we cannot ask (no `MATRIX_SERVER_URL`)
  has no such page, so it is the security settings then, and no action is
  named. The introspection endpoint is there only where it is served and a
  client is set for it (`SukhiFedi.OAuth.Introspection`).
  """

  alias SukhiFedi.Matrix.AccountManagement
  alias SukhiFedi.OAuth.Introspection

  @doc "The path Matrix clients register at (RFC 7591)."
  @spec registration_path() :: String.t()
  def registration_path, do: "/oauth/register"

  @doc """
  Whether Matrix clients sign in with this server, and how: `:addon` (the
  `:matrix` addon is on), `:remote` (an introspection client is set: a
  separate homeserver takes our tokens), or `false`.

  An explicit setting decides, not a guess: registration is open to anyone
  (RFC 7591 has no credential to ask for), so it is offered only where an
  operator has connected a homeserver on purpose.
  """
  @spec matrix_sign_in() :: :addon | :remote | false
  def matrix_sign_in do
    cond do
      SukhiFedi.Addon.Registry.enabled?(:matrix) -> :addon
      Introspection.configured?() -> :remote
      true -> false
    end
  end

  @doc "The document. `matrix?` is `matrix_sign_in/0`'s answer (`true` is `:addon`)."
  @spec document(boolean() | :addon | :remote) :: map()
  def document(matrix?) do
    base = "https://" <> SukhiFedi.Config.domain!()

    %{
      "issuer" => base <> "/",
      "authorization_endpoint" => base <> "/oauth/authorize",
      "token_endpoint" => base <> "/oauth/token",
      "revocation_endpoint" => base <> "/oauth/revoke",
      # Credentials are read from the body only; left out, a client would
      # assume Basic (RFC 8414 §2). Public clients send none.
      "token_endpoint_auth_methods_supported" => ["client_secret_post", "none"],
      "revocation_endpoint_auth_methods_supported" => ["client_secret_post", "none"],
      "response_types_supported" => ["code"],
      "response_modes_supported" => ["query", "fragment"],
      "grant_types_supported" => ["authorization_code", "refresh_token"],
      "code_challenge_methods_supported" => ["S256"]
    }
    |> Map.merge(introspection(base))
    |> Map.merge(matrix(base, matrix?))
  end

  defp introspection(base) do
    # The route is the api node's, with the rest of /oauth (:mastodon_api).
    if Introspection.configured?() and mastodon_api?() do
      %{
        "introspection_endpoint" => base <> "/oauth/introspect",
        "introspection_endpoint_auth_methods_supported" => ["client_secret_basic"]
      }
    else
      %{}
    end
  end

  # The same reading of the lists as the api node's registry.
  defp mastodon_api? do
    enabled = Application.get_env(:sukhi_fedi, :enabled_addons, :all)
    disabled = Application.get_env(:sukhi_fedi, :disabled_addons, [])
    (enabled == :all or :mastodon_api in enabled) and :mastodon_api not in disabled
  end

  defp matrix(_base, false), do: %{}

  defp matrix(base, :remote) do
    if SukhiFedi.MatrixServer.connected?(),
      do: matrix(base, :addon),
      else: %{
        "registration_endpoint" => base <> registration_path(),
        "account_management_uri" => base <> "/settings/security"
      }
  end

  defp matrix(base, true), do: matrix(base, :addon)

  defp matrix(base, :addon) do
    %{
      "registration_endpoint" => base <> registration_path(),
      "account_management_uri" => AccountManagement.page(),
      "account_management_actions_supported" => AccountManagement.actions()
    }
  end
end
