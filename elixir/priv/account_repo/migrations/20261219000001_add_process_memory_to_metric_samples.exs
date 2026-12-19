# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AccountRepo.Migrations.AddProcessMemoryToMetricSamples do
  @moduledoc false
  # The OS process's resident memory beside the BEAM's own figures. GHC (hosigraph) and
  # Racket (khana-rkt) share the process and the BEAM never counts them, so beam_total alone
  # understates what the box pays. Nullable: older rows, and hosts without /proc.
  use Ecto.Migration

  def change do
    alter table(:metric_samples) do
      add :process_rss, :bigint
      add :process_hwm, :bigint
    end
  end
end
