# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AccountRepo.Migrations.CreateMatrixServerKeys do
  @moduledoc false
  # The ed25519 keys this server signs Matrix with (the :matrix addon).
  # Other servers pin events and requests to these keys, so a key is never
  # deleted: when one is retired it loses its slot and gets `expired_at`,
  # and stays listed as an old key. `slot` is "current" on the one key we
  # sign with; it is unique, so two nodes making the first key at once end
  # with one. SukhiFedi.Matrix.ServerKeys is the only reader and writer.
  use Ecto.Migration

  def change do
    create table(:matrix_server_keys, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :key_id, :text, null: false
      add :signing_seed, :binary, null: false
      add :public_key, :text, null: false
      add :slot, :text
      add :expired_at, :utc_datetime_usec
      add :created_at, :utc_datetime_usec, null: false, default: fragment("now()")
    end

    create unique_index(:matrix_server_keys, [:key_id])
    create unique_index(:matrix_server_keys, [:slot])
  end
end
