# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Notification do
  @moduledoc """
  A notification. Its maker is whoever receives it, so it is erased with them. It goes when its
  note goes, and when its sender's account is closed.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  @kinds ~w(mention status reblog follow favourite follow_request poll update)

  hosi_where(type: "notification")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_ref(:from_account_id, on_delete: :cascade)
  hosi_ref(:note_id, on_delete: :cascade)
  hosi_final([:account_id, :from_account_id, :kind, :note_id])
  hosi_keyword(:kind, @kinds)

  # one per (to, from, kind, note); a nil never conflicts, so a notification without a note has
  # its own rule
  hosi_unique([:account_id, :from_account_id, :kind, :note_id],
    name: "notifications_dedup_index"
  )

  hosi_unique([:account_id, :from_account_id, :kind],
    where: [null: [:note_id]],
    name: "notifications_dedup_no_note_index"
  )

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "notifications" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"notification/to"
    field :from_account_id, Ecto.Hosi.UUIDv7, source: :"notification/from"
    field :note_id, Ecto.Hosi.UUIDv7, source: :"notification/note"
    field :kind, :string, source: :"notification/kind"
    field :read_at, :utc_datetime, source: :"notification/read-at"
    field :dismissed_at, :utc_datetime, source: :"notification/dismissed-at"
    # Put on by `SukhiFedi.Notifications` when it reads: the sender's account and the note, and,
    # with grouping on, every member's sender (newest first) and the oldest member's id.
    field :from_account, :any, virtual: true
    field :note, :any, virtual: true
    field :group, {:array, :any}, virtual: true
    field :cursor_id, :string, virtual: true
  end

  def changeset(notification, attrs) do
    notification
    |> cast(attrs, [:account_id, :from_account_id, :note_id, :kind, :read_at, :dismissed_at])
    |> validate_required([:account_id, :kind])
    |> validate_inclusion(:kind, @kinds)
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:account_id, :from_account_id, :kind, :note_id],
      name: "notifications_dedup_index"
    )
    |> unique_constraint([:account_id, :from_account_id, :kind],
      name: "notifications_dedup_no_note_index"
    )
  end
end

defmodule SukhiFedi.Views.PushSubscription do
  @moduledoc "A device that wants Web Push. One per endpoint."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "push-subscription")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_final(:account_id)
  hosi_unique(:endpoint, name: "push_subscriptions_endpoint_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "push_subscriptions" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"push-subscription/by"
    field :endpoint, :string, source: :"push-subscription/endpoint"
    field :p256dh_key, :string, source: :"push-subscription/p256dh"
    field :auth_key, :string, source: :"push-subscription/auth"
    field :alerts, :map, source: :"push-subscription/alerts"
  end

  def changeset(sub, attrs) do
    sub
    |> cast(attrs, [:account_id, :endpoint, :p256dh_key, :auth_key, :alerts])
    |> validate_required([:account_id, :endpoint, :p256dh_key, :auth_key])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:endpoint, name: "push_subscriptions_endpoint_index")
  end
end
