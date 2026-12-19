# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.GroupMembership do
  @moduledoc """
  Membership in a remote group: `pending` from our `Join`, `accepted` once the group says so. A
  `Reject` or a `Leave` deletes it. Member and group are name records (they were a URI and an id).
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "group-membership")
  hosi_owner(:member_id)
  hosi_ref(:member_id, on_delete: :keep)
  hosi_ref(:group_id, on_delete: :cascade)
  hosi_final([:member_id, :group_id])
  hosi_unique([:member_id, :group_id], name: "group_memberships_member_group_index")
  hosi_keyword(:state, ["pending", "accepted"])

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "group_memberships" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :member_id, Ecto.Hosi.UUIDv7, source: :"group-membership/member"
    field :group_id, Ecto.Hosi.UUIDv7, source: :"group-membership/group"
    field :state, :string, default: "pending", source: :"group-membership/state"
  end

  def changeset(membership, attrs) do
    membership
    |> cast(attrs, [:member_id, :group_id, :state])
    |> validate_required([:member_id, :group_id])
    |> validate_inclusion(:state, ["pending", "accepted"])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:member_id, :group_id], name: "group_memberships_member_group_index")
  end
end

defmodule SukhiFedi.Views.ConversationParticipant do
  @moduledoc "A person's place in a direct conversation (by its AP id), and whether it is unread."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "conversation-participant")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_final([:account_id, :conversation_ap_id])

  hosi_unique([:conversation_ap_id, :account_id],
    name: "conversation_participants_conversation_account_index"
  )

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "conversation_participants" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"conversation-participant/by"
    field :conversation_ap_id, :string, source: :"conversation-participant/conversation"
    field :unread, :boolean, default: false, source: :"conversation-participant/unread"
  end

  def changeset(participant, attrs) do
    participant
    |> cast(attrs, [:account_id, :conversation_ap_id, :unread])
    |> validate_required([:account_id, :conversation_ap_id])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:conversation_ap_id, :account_id],
      name: "conversation_participants_conversation_account_index"
    )
  end
end

defmodule SukhiFedi.Views.AnnouncementDismissal do
  @moduledoc """
  A person has dismissed an announcement. Announcements are rows in PostgreSQL, so
  `announcement_id` is a value here, not a reference: deleting an announcement leaves its
  dismissals behind, and they match nothing.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "announcement-dismissal")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_final([:account_id, :announcement_id])

  hosi_unique([:announcement_id, :account_id],
    name: "announcement_dismissals_announcement_account_index"
  )

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "announcement_dismissals" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"announcement-dismissal/by"
    field :announcement_id, Ecto.UUID, source: :"announcement-dismissal/announcement"
  end

  def changeset(dismissal, attrs) do
    dismissal
    |> cast(attrs, [:account_id, :announcement_id])
    |> validate_required([:account_id, :announcement_id])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:announcement_id, :account_id],
      name: "announcement_dismissals_announcement_account_index"
    )
  end
end

defmodule SukhiFedi.Views.QuoteAuthorization do
  @moduledoc """
  A FEP-044f `QuoteAuthorization` we granted: a remote actor may quote one of our notes. Made only
  through `for_note/2`, so it is the quoted note's maker's. It goes when the note goes. The
  requester is a name record (it was a URI); the object that quotes stays a URI.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "quote-authorization")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_ref(:note_id, on_delete: :cascade)
  hosi_ref(:requester_id, on_delete: :keep)
  hosi_final([:account_id, :note_id, :requester_id, :interacting_object_uri])

  hosi_unique([:note_id, :interacting_object_uri],
    name: "quote_authorizations_note_object_index"
  )

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "quote_authorizations" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"quote-authorization/by"
    field :note_id, Ecto.Hosi.UUIDv7, source: :"quote-authorization/note"
    field :requester_id, Ecto.Hosi.UUIDv7, source: :"quote-authorization/requester"
    field :interacting_object_uri, :string, source: :"quote-authorization/object"
    field :state, :string, default: "approved", source: :"quote-authorization/state"
  end

  @doc "A grant to quote `note`."
  def for_note(note, attrs) do
    %__MODULE__{account_id: note.account_id, note_id: note.id}
    |> cast(attrs, [:requester_id, :interacting_object_uri, :state])
    |> validate_required([:account_id, :note_id, :requester_id, :interacting_object_uri])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:note_id, :interacting_object_uri],
      name: "quote_authorizations_note_object_index"
    )
  end
end
