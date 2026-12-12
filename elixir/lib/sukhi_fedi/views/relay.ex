# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Relay do
  @moduledoc """
  A relay this server follows. `follow_activity_id` is the `Follow` sent to it, `state` what came
  back. `decided_by_id` is the name record of who added it.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "relay")
  hosi_owner(:nobody)
  hosi_unique(:actor_uri)
  hosi_keyword(:state, ["pending", "accepted", "rejected"])
  hosi_ref(:decided_by_id, on_delete: :nilify)

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "relays" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)

    field :actor_uri, :string, source: :"relay/actor-uri"
    field :inbox_uri, :string, source: :"relay/inbox-uri"
    field :state, :string, default: "pending", source: :"relay/state"
    field :follow_actor_uri, :string, source: :"relay/follow-actor-uri"
    field :follow_activity_id, :string, source: :"relay/follow-activity-id"
    field :decided_by_id, Ecto.Hosi.UUIDv7, source: :"relay/decided-by"
  end

  def changeset(relay, attrs) do
    relay
    |> cast(attrs, [
      :actor_uri,
      :inbox_uri,
      :state,
      :follow_actor_uri,
      :follow_activity_id,
      :decided_by_id
    ])
    |> validate_required([:actor_uri, :inbox_uri])
    |> validate_inclusion(:state, ["pending", "accepted", "rejected"])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:actor_uri, name: "relays_relay/actor-uri_index")
  end
end
