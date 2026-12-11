# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AccountRepo.Migrations.CreateLegacyIds do
  @moduledoc false
  # The numbers the server gave before UUIDv7, and the UUID each record has now. Clients and other
  # servers still hold old ones (a status id, `/users/<name>/notes/<n>`); the boundary turns one
  # into the UUID first (`SukhiFedi.Views.Ids.to_uuid/2`). The old ids were counted per table, so
  # the same number names different records in different tables: the key is the table and the
  # number. The migration tool fills it; nothing here writes it.
  use Ecto.Migration

  def change do
    create table(:legacy_ids, primary_key: false) do
      add :kind, :text, null: false, primary_key: true
      add :old_id, :bigint, null: false, primary_key: true
      add :id, :uuid, null: false
    end
  end
end
