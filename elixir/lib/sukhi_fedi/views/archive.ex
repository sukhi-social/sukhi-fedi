# SPDX-License-Identifier: AGPL-3.0-or-later
# Index records over the archived federation originals. Each is its actor's, so an erase reaches
# what that actor wrote. The actor's name record is made before the event is recorded (the inbox
# has fetched the actor already, to check the signature); an event whose signature fails is not
# recorded.

defmodule SukhiFedi.Views.InboundEvent do
  @moduledoc "One archived inbound original: who sent what, and where its body is kept."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "inbound-event")
  hosi_owner(:actor_id)
  hosi_ref(:actor_id, on_delete: :keep)
  hosi_final([:actor_id, :body_sha256, :object_key])
  hosi_unique(:body_sha256, name: "inbound_events_body_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "inbound_events" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :actor_id, Ecto.Hosi.UUIDv7, source: :"inbound-event/actor"
    field :received_at, :utc_datetime_usec, source: :"inbound-event/received-at"
    field :activity_type, :string, source: :"inbound-event/activity-type"
    field :activity_id, :string, source: :"inbound-event/activity"
    field :object_key, :string, source: :"inbound-event/object-key"
    field :body_sha256, :string, source: :"inbound-event/body-sha256"
    field :inbox, :string, source: :"inbound-event/inbox"
  end

  def changeset(event, attrs) do
    event
    |> cast(attrs, [
      :actor_id,
      :received_at,
      :activity_type,
      :activity_id,
      :object_key,
      :body_sha256,
      :inbox
    ])
    |> validate_required([:actor_id, :received_at, :object_key, :body_sha256])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:body_sha256, name: "inbound_events_body_index")
  end
end

defmodule SukhiFedi.Views.OutboundEvent do
  @moduledoc "One delivery of an archived outbound original, and what the inbox answered."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "outbound-event")
  hosi_owner(:actor_id)
  hosi_ref(:actor_id, on_delete: :keep)
  hosi_final([:actor_id, :activity_id, :inbox_url])
  hosi_unique([:activity_id, :inbox_url], name: "outbound_events_activity_inbox_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "outbound_events" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :actor_id, Ecto.Hosi.UUIDv7, source: :"outbound-event/actor"
    field :delivered_at, :utc_datetime_usec, source: :"outbound-event/delivered-at"
    field :activity_id, :string, source: :"outbound-event/activity"
    field :inbox_url, :string, source: :"outbound-event/inbox"
    field :status, :string, source: :"outbound-event/status"
    field :response_status, :integer, source: :"outbound-event/response-status"
    field :object_key, :string, source: :"outbound-event/object-key"
    field :body_sha256, :string, source: :"outbound-event/body-sha256"
  end

  def changeset(event, attrs) do
    event
    |> cast(attrs, [
      :actor_id,
      :delivered_at,
      :activity_id,
      :inbox_url,
      :status,
      :response_status,
      :object_key,
      :body_sha256
    ])
    |> validate_required([:actor_id, :activity_id, :inbox_url])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:activity_id, :inbox_url], name: "outbound_events_activity_inbox_index")
  end
end
