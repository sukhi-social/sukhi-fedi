# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AccountRepo.Migrations.AddPublicClientToOauthApps do
  @moduledoc false
  # A public client (RFC 6749 §2.1) holds no secret: an app that runs on the
  # person's own device, like a Matrix client registered on the fly
  # (RFC 7591). It proves itself with PKCE instead. Every app before this
  # column is confidential, so the default is false.
  use Ecto.Migration

  def change do
    alter table(:oauth_apps) do
      add :public_client, :boolean, null: false, default: false
    end
  end
end
