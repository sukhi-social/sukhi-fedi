# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Media do
  @moduledoc """
  An uploaded or fetched file. A note names it in `ap/attachment`. `url` is the file here:
  `Repo.erase_account/2` hands it to `delete_files:`.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "media")
  hosi_owner(:account_id)
  hosi_file(:url)
  hosi_many([:tags])
  hosi_keyword(:kind, ["image", "video", "audio", "gifv", "unknown"])

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "media" do
    hosi_attributes(SukhiFedi.Views.ActivityPub,
      type: :type,
      account_id: {:attributed_to, type: Ecto.Hosi.UUIDv7},
      registered_at: :registered_at
    )

    field :url, :string, source: :"media/url"
    field :remote_url, :string, source: :"media/remote-url"
    field :kind, :string, default: "unknown", source: :"media/kind"
    field :blurhash, :string, source: :"media/blurhash"
    field :description, :string, source: :"media/description"
    field :filename, :string, source: :"media/filename"
    field :width, :integer, source: :"media/width"
    field :height, :integer, source: :"media/height"
    field :size, :integer, source: :"media/size"
    field :tags, {:array, :string}, default: [], source: :"media/tags"
    field :attached_at, :utc_datetime, source: :"media/attached-at"
  end

  @kinds ["image", "video", "audio", "gifv", "unknown"]

  def changeset(media, attrs) do
    media
    |> cast(attrs, [
      :id,
      :account_id,
      :url,
      :remote_url,
      :kind,
      :blurhash,
      :description,
      :filename,
      :width,
      :height,
      :size,
      :tags,
      :attached_at
    ])
    |> validate_required([:account_id, :url])
    |> validate_inclusion(:kind, @kinds)
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
  end

  @doc "The description and tags only: what `PUT /api/v1/media/:id` may change."
  def changeset_update(media, attrs) do
    media
    |> cast(attrs, [:description, :tags])
    |> validate_length(:description, max: 1500)
  end
end
