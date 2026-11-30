# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AccountRepo.Migrations.AddGroupActorFieldsToAccounts do
  @moduledoc false
  use Ecto.Migration

  def change do
    alter table(:accounts) do
      add(:actor_type, :text)
      add(:group_openness, :text)
      add(:group_accepts_joins, :boolean)
      add(:group_posting_restricted_to_mods, :boolean)
    end
  end
end
