# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Emoji do
  @moduledoc """
  A custom emoji, of this server (no `domain`) or another. A shortcode is one emoji per server:
  a nil never conflicts, so this server's shortcodes have a rule of their own.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "emoji")
  hosi_owner(:nobody)
  hosi_unique(:shortcode, where: [null: [:domain]], name: "emojis_shortcode_index")
  hosi_unique([:shortcode, :domain], name: "emojis_shortcode_domain_index")
  hosi_many([:aliases])

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "emojis" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)

    field :shortcode, :string, source: :"emoji/shortcode"
    field :domain, :string, source: :"emoji/domain"
    field :image_url, :string, source: :"emoji/image-url"
    field :static_url, :string, source: :"emoji/static-url"
    field :category, :string, source: :"emoji/category"
    field :aliases, {:array, :string}, default: [], source: :"emoji/alias"
    field :visible_in_picker, :boolean, default: true, source: :"emoji/visible-in-picker"
    # Who drew it and on what terms: a name, and a licence name or the URL of the terms.
    field :author, :string, source: :"emoji/author"
    field :license, :string, source: :"emoji/license"
    field :last_fetched_at, :utc_datetime, source: :"emoji/last-fetched-at"
  end

  def changeset(emoji, attrs) do
    emoji
    |> cast(attrs, [
      :shortcode,
      :domain,
      :image_url,
      :static_url,
      :category,
      :aliases,
      :visible_in_picker,
      :author,
      :license,
      :last_fetched_at
    ])
    |> validate_required([:shortcode, :image_url])
    |> validate_length(:author, max: 200)
    |> validate_length(:license, max: 500)
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:shortcode, name: "emojis_shortcode_index")
    |> unique_constraint([:shortcode, :domain], name: "emojis_shortcode_domain_index")
  end
end
