# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AccountRepo.Migrations.Uuidv7Ids do
  @moduledoc false
  # Every id here becomes a UUIDv7, the same kind as a record id in hosigraph:
  # an account is one id in both. The application makes them (Ecto.UUID,
  # version 7, monotonic), so the sequences go.
  #
  # The tables have to be empty: a number cannot become a UUIDv7 that means
  # anything. Old numbers come back, later, as the compat-id of what is
  # brought over. Not reversible.
  use Ecto.Migration

  @tables ~w(accounts account_deletions admin_audits email_codes invite_codes invite_code_uses
             join_applications oauth_access_tokens oauth_apps oauth_authorization_codes outbox
             sessions webauthn_challenges webauthn_credentials)

  # {table, column, parent, on delete}
  @refs [
    {"accounts", "suspended_by_id", "accounts", "SET NULL"},
    {"oauth_apps", "owner_account_id", "accounts", "SET NULL"},
    {"invite_codes", "issued_by_id", "accounts", "SET NULL"},
    {"invite_codes", "on_behalf_of_id", "accounts", "SET NULL"},
    {"sessions", "account_id", "accounts", "CASCADE"},
    {"oauth_access_tokens", "app_id", "oauth_apps", "CASCADE"},
    {"oauth_access_tokens", "account_id", "accounts", "CASCADE"},
    {"oauth_authorization_codes", "app_id", "oauth_apps", "CASCADE"},
    {"oauth_authorization_codes", "account_id", "accounts", "CASCADE"},
    {"webauthn_credentials", "account_id", "accounts", "CASCADE"},
    {"webauthn_challenges", "account_id", "accounts", "CASCADE"},
    {"email_codes", "account_id", "accounts", "CASCADE"},
    {"invite_code_uses", "invite_code_id", "invite_codes", "CASCADE"},
    {"invite_code_uses", "account_id", "accounts", "SET NULL"},
    {"account_deletions", "account_id", "accounts", "NO ACTION"}
  ]

  def up do
    for t <- @tables do
      execute("""
      DO $$
      BEGIN
        IF EXISTS (SELECT 1 FROM #{t}) THEN
          RAISE EXCEPTION '#{t} has rows: its ids cannot become UUIDv7 here';
        END IF;
      END
      $$
      """)
    end

    # it kept id 1 for hosigraph; a UUIDv7 is never 1
    execute("ALTER TABLE accounts DROP CONSTRAINT accounts_id_above_reserved")

    for {t, c, _, _} <- @refs, do: execute("ALTER TABLE #{t} DROP CONSTRAINT #{t}_#{c}_fkey")

    for t <- @tables do
      execute("ALTER TABLE #{t} ALTER COLUMN id DROP DEFAULT")
      execute("ALTER TABLE #{t} ALTER COLUMN id TYPE uuid USING NULL")
      execute("DROP SEQUENCE #{t}_id_seq")
    end

    for {t, c} <- Enum.map(@refs, &{elem(&1, 0), elem(&1, 1)}) ++
                    [{"admin_audits", "admin_account_id"}, {"admin_audits", "target_account_id"}] do
      execute("ALTER TABLE #{t} ALTER COLUMN #{c} TYPE uuid USING NULL")
    end

    for {t, c, parent, on_delete} <- @refs do
      execute("""
      ALTER TABLE #{t} ADD CONSTRAINT #{t}_#{c}_fkey
        FOREIGN KEY (#{c}) REFERENCES #{parent}(id) ON DELETE #{on_delete}
      """)
    end
  end

  def down do
    raise Ecto.MigrationError,
          "20261203000001 is not reversible: a UUIDv7 does not go back to a number"
  end
end
