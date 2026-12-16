# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AccountRepo.Migrations.CreateRetentionHolds do
  @moduledoc false
  # What the server must not let go of yet: a note, or every note of an account, held because
  # of a preservation request or a dispute. The nightly care that hollows old remote notes
  # (SukhiFedi.RemoteRetention) leaves these alone. One of note_id / account_id is set; no
  # foreign key, because notes live in the store and a hold may outlive the account's row.
  # `expires_at` nil holds until the row is removed. Written by hand (bin/sukhi_fedi rpc).
  use Ecto.Migration

  def change do
    create table(:retention_holds, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :note_id, :uuid
      add :account_id, :uuid
      add :reason, :text, null: false
      add :placed_by, :text
      add :expires_at, :utc_datetime
      add :created_at, :utc_datetime, null: false, default: fragment("now()")
    end

    create index(:retention_holds, [:note_id])
    create index(:retention_holds, [:account_id])
  end
end
