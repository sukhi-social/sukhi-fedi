# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Note do
  @moduledoc """
  A note. Compared with `SukhiFedi.Schema.Note`: `ap_id` is `ap/uri`, `account_id` is
  `ap/attributed-to`, and `note_media` and `note_tags` are many-valued facts of the note.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "note")
  hosi_owner(:account_id)
  hosi_tuple(:account_id, :registered_at)

  hosi_tombstone(
    keep: [:ap_id, :account_id, :registered_at],
    set: [type: "tombstone", former_type: "note"],
    mark: :deleted_at
  )

  hosi_keyword(:visibility, ["public", "unlisted", "followers", "direct"])

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "notes" do
    hosi_attributes(SukhiFedi.Views.ActivityPub,
      type: :type,
      former_type: :former_type,
      ap_id: :uri,
      account_id: {:attributed_to, type: Ecto.Hosi.UUIDv7},
      content: :content,
      tags: :tag,
      media_ids: {:attachment, type: Ecto.Hosi.UUIDv7},
      registered_at: :registered_at,
      published_at: :published,
      deleted_at: :deleted
    )

    field :visibility, :string, default: "public"
    field :domain, :string
    field :cw, :string
    field :sensitive, :boolean, default: false
    field :in_reply_to_ap_id, :string

    # came in by backfill: fetched from the author's past, not delivered as it happened
    field :backfilled, :boolean, default: false, source: :"sukhi/backfilled"
  end

  def changeset(note, attrs) do
    note
    |> cast(attrs, [
      :id,
      :ap_id,
      :account_id,
      :content,
      :tags,
      :media_ids,
      :published_at,
      :backfilled,
      :visibility,
      :domain,
      :cw,
      :sensitive,
      :in_reply_to_ap_id
    ])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> put_published()
    |> validate_required([:account_id, :content])
    |> require_uri_if_remote()
    |> unique_constraint(:ap_id, name: "notes_ap/uri_index")
  end

  # a note with a domain came from another server, which named it
  defp require_uri_if_remote(changeset) do
    case get_field(changeset, :domain) do
      nil -> changeset
      _ -> validate_required(changeset, [:ap_id])
    end
  end

  # local: published when stored
  defp put_published(changeset) do
    case get_field(changeset, :published_at) do
      nil -> put_change(changeset, :published_at, get_field(changeset, :registered_at))
      _ -> changeset
    end
  end
end

defmodule SukhiFedi.Views.Tombstone do
  @moduledoc "What is left of a deleted record."
  use Ecto.Schema
  use Ecto.Hosi.View

  hosi_where(type: "tombstone")
  hosi_owner(:nobody)

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "tombstones" do
    hosi_attributes(SukhiFedi.Views.ActivityPub,
      type: :type,
      former_type: :former_type,
      ap_id: :uri,
      account_id: {:attributed_to, type: Ecto.Hosi.UUIDv7},
      deleted_at: :deleted
    )
  end
end
