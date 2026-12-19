# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Draft do
  @moduledoc "The composer's draft: one per person, the small text fields only."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "draft")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_final(:account_id)
  hosi_unique(:account_id, name: "drafts_account_index")
  hosi_keyword(:visibility, ["public", "unlisted", "private", "direct"])

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "drafts" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"draft/by"
    field :text, :string, default: "", source: :"draft/text"
    field :spoiler, :string, default: "", source: :"draft/spoiler"
    field :sensitive, :boolean, default: false, source: :"draft/sensitive"
    field :visibility, :string, default: "public", source: :"draft/visibility"
    # when it was last written (the changeset stamps it)
    field :updated_at, :utc_datetime, source: :"draft/updated-at"
  end

  def changeset(draft, attrs) do
    draft
    |> cast(attrs, [:account_id, :text, :spoiler, :sensitive, :visibility])
    |> validate_required([:account_id])
    |> validate_inclusion(:visibility, ["public", "unlisted", "private", "direct"])
    |> put_change(:updated_at, DateTime.utc_now() |> DateTime.truncate(:second))
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:account_id, name: "drafts_account_index")
  end
end

defmodule SukhiFedi.Views.Scheduled do
  @moduledoc """
  A status to publish later: the create params as they came, when, and the Oban job that will
  publish it. The note's own checks run when the job replays the params.

  `note_id` is the id the note will take, fixed before the first try, so a try that runs again
  finds the note the last one made instead of making a second. `failed` is why it could not be
  published, kept so the author sees it (the job does not try again).
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "scheduled")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_final(:account_id)

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "scheduled" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"scheduled/by"
    field :params, :map, default: %{}, source: :"scheduled/params"
    field :scheduled_at, :utc_datetime, source: :"scheduled/at"
    field :oban_job_id, :integer, source: :"scheduled/oban-job"
    field :note_id, Ecto.UUID, source: :"scheduled/note"
    field :failed, :string, source: :"scheduled/failed"
  end

  def changeset(scheduled, attrs) do
    scheduled
    |> cast(attrs, [:account_id, :params, :scheduled_at, :oban_job_id, :note_id, :failed])
    |> validate_required([:account_id, :params, :scheduled_at])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
  end
end

defmodule SukhiFedi.Views.Marker do
  @moduledoc "Where a person stopped reading a timeline (Mastodon markers)."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "marker")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_final([:account_id, :timeline])
  hosi_unique([:account_id, :timeline], name: "markers_account_timeline_index")
  hosi_keyword(:timeline, ["home", "notifications"])

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "markers" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"marker/by"
    field :timeline, :string, source: :"marker/timeline"
    # an id the client sent back: a record's, or an old number, so it is kept as text
    field :last_read_id, :string, source: :"marker/last-read"
    field :version, :integer, default: 1, source: :"marker/version"
    # when it was last written (the changeset stamps it)
    field :updated_at, :utc_datetime, source: :"marker/updated-at"
  end

  def changeset(marker, attrs) do
    marker
    |> cast(attrs, [:account_id, :timeline, :last_read_id, :version])
    |> validate_required([:account_id, :timeline, :last_read_id])
    |> validate_inclusion(:timeline, ["home", "notifications"])
    |> put_change(:updated_at, DateTime.utc_now() |> DateTime.truncate(:second))
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:account_id, :timeline], name: "markers_account_timeline_index")
  end
end
