# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Follow do
  @moduledoc """
  A `Follow`. `followee_id` is `ap/object`, `follower_id` (`ap/actor`) the follower's account
  id: the owner of a follow is its maker (D13), and an owner is an id. `follower_uri` is the
  follower's actor URI, what the follow edges are matched on.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "follow")
  hosi_owner(:follower_id)

  hosi_unique([:follower_uri, :followee_id],
    name: "follows_follower_uri_followee_id_index",
    where: [eq: [type: "follow"]]
  )

  hosi_keyword(:state, ["pending", "accepted"])

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "follows" do
    hosi_attributes(SukhiFedi.Views.ActivityPub,
      type: :type,
      ap_id: :uri,
      follower_id: {:actor, type: Ecto.Hosi.UUIDv7},
      followee_id: {:object, type: Ecto.Hosi.UUIDv7},
      registered_at: :registered_at
    )

    field :follower_uri, :string, source: :"follow/actor-uri"
    field :state, :string, default: "pending", source: :"follow/state"

    # Ids of the earlier Follows this record replaced (`Views.Upsert`'s `:renew`): one of them
    # delivered again is not a newer follow.
    field :superseded_ap_ids, {:array, :string}, default: [], source: :"follow/superseded"
  end

  def changeset(follow, attrs) do
    follow
    |> cast(attrs, [:id, :ap_id, :follower_id, :follower_uri, :followee_id, :state])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:ap_id, name: "follows_ap/uri_index")
    |> validate_required([:follower_uri, :followee_id])
    |> unique_constraint([:follower_uri, :followee_id],
      name: "follows_follower_uri_followee_id_index"
    )
  end
end
