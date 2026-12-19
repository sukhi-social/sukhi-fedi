# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.CleanupEntry do
  @moduledoc """
  One note removed by self-cleanup: when it was born, when it went, who and why. The note is
  gone, so `note_id` is a value, not a reference. It is the person's, so closing their account
  erases these too. Written once, never changed.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "cleanup-entry")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_final([:account_id, :note_id, :note_created_at, :deleted_at, :reason])
  hosi_unique(:note_id, name: "cleanup_entries_note_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "cleanup_entries" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"cleanup-entry/by"
    field :note_id, Ecto.UUID, source: :"cleanup-entry/note"
    field :note_created_at, :utc_datetime, source: :"cleanup-entry/note-created-at"
    field :deleted_at, :utc_datetime, source: :"cleanup-entry/deleted-at"
    field :reason, :string, source: :"cleanup-entry/reason"
  end

  def changeset(entry, attrs) do
    entry
    |> cast(attrs, [:account_id, :note_id, :note_created_at, :deleted_at, :reason])
    |> validate_required([:account_id, :note_id, :note_created_at, :deleted_at])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:note_id, name: "cleanup_entries_note_index")
  end
end

defmodule SukhiFedi.Views.PullEntry do
  @moduledoc """
  One entry of a local actor's pull log: what pull peers read, numbered per actor by `seq`. The
  actor's, so closing the account erases its log.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "pull-entry")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_final([:account_id, :seq, :activity_id])
  hosi_unique([:account_id, :seq], name: "pull_entries_account_seq_index")
  hosi_unique(:activity_id, name: "pull_entries_activity_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "pull_entries" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"pull-entry/by"
    field :seq, :integer, source: :"pull-entry/seq"
    field :activity_id, :string, source: :"pull-entry/activity"
    field :body, :map, source: :"pull-entry/body"
  end

  def changeset(entry, attrs) do
    entry
    |> cast(attrs, [:account_id, :seq, :activity_id, :body])
    |> validate_required([:account_id, :seq, :activity_id, :body])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:account_id, :seq], name: "pull_entries_account_seq_index")
    |> unique_constraint(:activity_id, name: "pull_entries_activity_index")
  end
end

defmodule SukhiFedi.Views.PullHead do
  @moduledoc "Where a local actor's pull log stands: the last `seq`, and how far it was pruned."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "pull-head")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_final(:account_id)
  hosi_unique(:account_id, name: "pull_heads_account_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "pull_heads" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"pull-head/by"
    field :seq, :integer, default: 0, source: :"pull-head/seq"
    field :pruned_through, :integer, default: 0, source: :"pull-head/pruned-through"
  end

  def changeset(head, attrs) do
    head
    |> cast(attrs, [:account_id, :seq, :pruned_through])
    |> validate_required([:account_id])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:account_id, name: "pull_heads_account_index")
  end
end
