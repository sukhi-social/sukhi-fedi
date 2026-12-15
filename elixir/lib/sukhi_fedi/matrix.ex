# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix do
  @moduledoc """
  The names this server goes by in Matrix (the `:matrix` addon).

  The server name is the instance's `DOMAIN`, so a Matrix ID
  (`@alice:sukhi.social`) reads the same as the fediverse name
  (`@alice@sukhi.social`). It goes into every ID and every signature and can
  never change afterwards; that is why the addon runs only when instance.json
  turns it on (docs/MATRIX_POLYJUICE_PLAN.ja.md §4.1).

  Matrix is served on 443 with the rest of the site; the well-known files
  tell other servers and clients so (`SukhiFedi.Matrix.Plug`).
  """

  @doc "The Matrix server name: the instance's `DOMAIN`, port included if it has one."
  @spec server_name() :: String.t()
  def server_name, do: SukhiFedi.Config.domain!()

  @doc """
  Where other servers reach us (`m.server` in `/.well-known/matrix/server`):
  the server name on 443, unless the name already carries a port.
  """
  @spec federation_address() :: String.t()
  def federation_address do
    name = server_name()
    if String.contains?(name, ":"), do: name, else: name <> ":443"
  end

  @doc "Where clients reach us (`m.homeserver.base_url` in `/.well-known/matrix/client`)."
  @spec client_base_url() :: String.t()
  def client_base_url, do: "https://" <> server_name()

  @doc """
  The Matrix ID of a local account (`@alice:sukhi.social`), or nil if its
  username cannot be a Matrix localpart. Local usernames are `[a-z0-9_]`, all
  of which Matrix allows, so nil means something unusual (an imported name).
  """
  @spec user_id(String.t()) :: String.t() | nil
  def user_id(username) when is_binary(username) do
    if Regex.match?(~r{\A[a-z0-9._=\-/+]+\z}, username),
      do: "@" <> username <> ":" <> server_name(),
      else: nil
  end

  @doc "Whether `user_id` names a user of this server."
  @spec local_user?(String.t()) :: boolean()
  def local_user?("@" <> rest), do: String.ends_with?(rest, ":" <> server_name())
  def local_user?(_), do: false
end
