# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Boost do
  @moduledoc "An `Announce`. `account_id` is `ap/actor`, `note_id` is `ap/object`."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "announce")
  hosi_owner(:account_id)
  hosi_tuple(:account_id, :registered_at)

  # one per actor and note. `ap/actor` + `ap/object` are shared with reactions, so the rule says
  # which records it is about; that makes it a rule the adapter keeps, not a hosigraph tuple.
  hosi_unique([:account_id, :note_id],
    name: "boosts_account_id_note_id_index",
    where: [eq: [type: "announce"]]
  )

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "boosts" do
    hosi_attributes(SukhiFedi.Views.ActivityPub,
      type: :type,
      ap_id: :uri,
      account_id: {:actor, type: Ecto.Hosi.UUIDv7},
      note_id: {:object, type: Ecto.Hosi.UUIDv7},
      published_at: :published
    )

    # When it was stored here (the time in its id). Its own attribute, not `ap/registered-at`:
    # the (actor, time) index holds every record that has both, so reactions would sit in it and
    # be read past one by one.
    field :registered_at, :utc_datetime, source: :"announce/at"

    # came in by backfill: fetched from the booster's past, not delivered as it happened
    field :backfilled, :boolean, default: false, source: :"sukhi/backfilled"

    # Ids of the earlier Announces this record replaced (`Views.Upsert`'s `:renew`): one of them
    # delivered again is not a newer boost.
    field :superseded_ap_ids, {:array, :string}, default: [], source: :"announce/superseded"
  end

  def changeset(boost, attrs) do
    boost
    |> cast(attrs, [:id, :ap_id, :account_id, :note_id, :published_at, :backfilled])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> put_published()
    |> unique_constraint(:ap_id, name: "boosts_ap/uri_index")
    |> validate_required([:account_id, :note_id])
    |> unique_constraint([:account_id, :note_id], name: "boosts_account_id_note_id_index")
  end

  # local: published when stored
  defp put_published(changeset) do
    case get_field(changeset, :published_at) do
      nil -> put_change(changeset, :published_at, get_field(changeset, :registered_at))
      _ -> changeset
    end
  end
end
