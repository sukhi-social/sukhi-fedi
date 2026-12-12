# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AccountRepo.Migrations.CreateServerStateTables do
  @moduledoc false
  # What this server keeps about itself and its peers, not about anyone's
  # posts: announcements, maintenance runs, metric samples, delivery receipts,
  # and the bookkeeping of pull federation. It was in the store; it has no
  # owner there and is updated in place, so it comes here.
  #
  # Ids are UUIDv7 like every table here. The old natural keys stay, as unique
  # indexes the writers' `conflict_target`s name. Nothing is carried over:
  # these are rebuilt by running (receipts, cursors, counters) or by hand
  # (announcements) — the migration tool says which.
  use Ecto.Migration

  defp no_serial, do: [primary_key: false]

  defp uuid_id, do: add(:id, :uuid, primary_key: true)

  def change do
    create table(:announcements, no_serial()) do
      uuid_id()
      add :content, :text, null: false, default: ""
      add :published, :boolean, null: false, default: false
      add :all_day, :boolean, null: false, default: false
      add :starts_at, :utc_datetime
      add :ends_at, :utc_datetime
      add :published_at, :utc_datetime
      timestamps(type: :utc_datetime, inserted_at: :created_at, updated_at: :updated_at)
    end

    create table(:maintenance_runs, no_serial()) do
      uuid_id()
      add :name, :string, null: false
      add :mode, :string, null: false
      add :state, :string, null: false, default: "running"
      add :stage, :string
      add :total, :integer, null: false, default: 0
      add :done, :integer, null: false, default: 0
      add :failed, :integer, null: false, default: 0
      add :last_error, :text
      add :summary, :map, null: false, default: %{}
      add :started_at, :utc_datetime, null: false
      add :finished_at, :utc_datetime
      add :updated_at, :utc_datetime, null: false
    end

    create index(:maintenance_runs, [:started_at])
    create index(:maintenance_runs, [:state])

    create table(:metric_samples, no_serial()) do
      uuid_id()
      add :sampled_at, :utc_datetime_usec, null: false
      add :cpu_percent, :float
      add :load1, :float
      add :load5, :float
      add :load15, :float
      add :mem_total, :bigint
      add :mem_used, :bigint
      add :mem_available, :bigint
      add :swap_total, :bigint
      add :swap_free, :bigint
      add :beam_total, :bigint
      add :beam_processes, :bigint
      add :beam_binary, :bigint
      add :disk_total, :bigint
      add :disk_used_percent, :float
      add :outbox_dlq_depth, :integer
    end

    create index(:metric_samples, [:sampled_at])

    create table(:delivery_receipts, no_serial()) do
      uuid_id()
      add :activity_id, :text, null: false
      add :inbox_url, :text, null: false
      add :status, :string, null: false
      add :delivered_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false, default: fragment("now()")
    end

    create unique_index(:delivery_receipts, [:activity_id, :inbox_url])

    create table(:peer_capabilities, no_serial()) do
      uuid_id()
      add :host, :text, null: false
      add :hrefs, {:array, :text}, null: false, default: []
      add :seen_at, :utc_datetime_usec, null: false
      add :pull_notify, :text
      add :pull_stream, :text
    end

    create unique_index(:peer_capabilities, [:host])

    # notified_through: the id of the newest pull log entry the host has been
    # told about (a UUIDv7, so ids compare in time order); nil: nothing yet.
    create table(:pull_peers, no_serial()) do
      uuid_id()
      add :host, :text, null: false
      add :notified_through, :uuid
      add :notified_at, :utc_datetime_usec
      add :failures, :integer, null: false, default: 0
      add :last_error, :text
    end

    create unique_index(:pull_peers, [:host])

    create table(:pull_pending, no_serial()) do
      uuid_id()
      add :host, :text, null: false
      add :actor_uri, :text, null: false
      add :head, :bigint, null: false
      add :received_at, :utc_datetime_usec, null: false
    end

    create unique_index(:pull_pending, [:host, :actor_uri])

    create table(:pull_cursors, no_serial()) do
      uuid_id()
      add :actor_uri, :text, null: false
      add :host, :text, null: false
      add :seq, :bigint, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create unique_index(:pull_cursors, [:actor_uri])

    create table(:pull_hosts, no_serial()) do
      uuid_id()
      add :host, :text, null: false
      add :next_pull_at, :utc_datetime_usec, null: false
      add :failures, :integer, null: false, default: 0
      add :last_ok_at, :utc_datetime_usec
      add :last_error, :text
    end

    create unique_index(:pull_hosts, [:host])

    create table(:pull_stats, no_serial()) do
      uuid_id()
      add :bucket, :utc_datetime_usec, null: false
      add :kind, :text, null: false
      add :n, :bigint, null: false, default: 0
      add :sum_ms, :bigint, null: false, default: 0
      add :max_ms, :bigint, null: false, default: 0
    end

    create unique_index(:pull_stats, [:bucket, :kind])

    create table(:pull_peer_stats, no_serial()) do
      uuid_id()
      add :host, :text, null: false
      add :kind, :text, null: false
      add :n, :bigint, null: false, default: 0
      add :last_at, :utc_datetime_usec, null: false
    end

    create unique_index(:pull_peer_stats, [:host, :kind])
  end
end
