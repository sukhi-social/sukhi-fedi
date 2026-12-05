# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.PreviewCard do
  @moduledoc """
  The link preview (FEP-8967) of a note's first link. Its maker is the note's: it is made only
  through `for_note/2`. It goes when the note goes.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "preview-card")
  hosi_owner(:account_id)
  hosi_ref(:note_id, on_delete: :cascade)
  hosi_final(:note_id)
  hosi_unique(:note_id)
  hosi_keyword(:kind, ["link", "photo", "video", "rich"])

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "preview_cards" do
    hosi_attributes(SukhiFedi.Views.ActivityPub,
      type: :type,
      account_id: {:attributed_to, type: Ecto.Hosi.UUIDv7},
      registered_at: :registered_at
    )

    field :note_id, Ecto.Hosi.UUIDv7, source: :"preview-card/note"
    field :url, :string, source: :"preview-card/url"
    field :title, :string, default: "", source: :"preview-card/title"
    field :description, :string, default: "", source: :"preview-card/description"
    field :image, :string, source: :"preview-card/image"
    field :kind, :string, default: "link", source: :"preview-card/kind"
    field :provider_name, :string, default: "", source: :"preview-card/provider-name"
  end

  @kinds ["link", "photo", "video", "rich"]

  @doc "The card of `note`."
  def for_note(note, attrs) do
    changeset(%__MODULE__{account_id: note.account_id, note_id: note.id}, attrs)
  end

  def changeset(card, attrs) do
    card
    |> cast(attrs, [:id, :url, :title, :description, :image, :kind, :provider_name])
    |> validate_required([:account_id, :note_id, :url])
    |> validate_length(:title, max: 500)
    |> validate_length(:description, max: 1000)
    |> validate_inclusion(:kind, @kinds)
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:note_id, name: "preview_cards_preview-card/note_index")
  end
end
