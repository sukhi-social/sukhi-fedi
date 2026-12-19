# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Reaction do
  @moduledoc "A `Like` with an emoji. `account_id` is `ap/actor`, `note_id` is `ap/object`."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "like")
  hosi_owner(:account_id)

  hosi_unique([:account_id, :note_id, :emoji],
    name: "reactions_account_id_note_id_emoji_index",
    where: [eq: [type: "like"]]
  )

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "reactions" do
    hosi_attributes(SukhiFedi.Views.ActivityPub,
      type: :type,
      ap_id: :uri,
      account_id: {:actor, type: Ecto.Hosi.UUIDv7},
      note_id: {:object, type: Ecto.Hosi.UUIDv7},
      emoji: :content,
      registered_at: :registered_at
    )
  end

  def changeset(reaction, attrs) do
    reaction
    |> cast(attrs, [:id, :ap_id, :account_id, :note_id, :emoji])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:ap_id, name: "reactions_ap/uri_index")
    |> validate_required([:account_id, :note_id, :emoji])
    |> unique_constraint([:account_id, :note_id, :emoji],
      name: "reactions_account_id_note_id_emoji_index"
    )
  end
end
