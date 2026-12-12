# SPDX-License-Identifier: AGPL-3.0-or-later
# What a person marks for themself: bookmarks, pins, blocks, mutes, hidden hosts and private notes on others.
# Each is the marker's (`hosi_owner`), so closing their account erases it. Each has attributes of
# its own type: a rule belongs to the attribute, and "one per pair" must not reach other records.

defmodule SukhiFedi.Views.Bookmark do
  @moduledoc "A note kept for later. It goes when the note goes."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "bookmark")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_ref(:note_id, on_delete: :cascade)
  hosi_final([:account_id, :note_id])
  hosi_unique([:account_id, :note_id], name: "bookmarks_account_note_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "bookmarks" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"bookmark/by"
    field :note_id, Ecto.Hosi.UUIDv7, source: :"bookmark/note"
  end

  def changeset(bookmark, attrs) do
    bookmark
    |> cast(attrs, [:account_id, :note_id])
    |> validate_required([:account_id, :note_id])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:account_id, :note_id], name: "bookmarks_account_note_index")
  end
end

defmodule SukhiFedi.Views.Pin do
  @moduledoc "A note pinned to its author's profile, at `position`. It goes when the note goes."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "pin")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_ref(:note_id, on_delete: :cascade)
  hosi_final([:account_id, :note_id])
  hosi_unique([:account_id, :note_id], name: "pins_account_note_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "pins" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"pin/by"
    field :note_id, Ecto.Hosi.UUIDv7, source: :"pin/note"
    field :position, :integer, default: 0, source: :"pin/position"
  end

  def changeset(pin, attrs) do
    pin
    |> cast(attrs, [:account_id, :note_id, :position])
    |> validate_required([:account_id, :note_id])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:account_id, :note_id], name: "pins_account_note_index")
  end
end

defmodule SukhiFedi.Views.Block do
  @moduledoc "One actor blocks another. A closed account's name record stays, so the block does."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "block")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_ref(:target_id, on_delete: :keep)
  hosi_final([:account_id, :target_id])
  hosi_unique([:account_id, :target_id], name: "blocks_account_target_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "blocks" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"block/by"
    field :target_id, Ecto.Hosi.UUIDv7, source: :"block/target"
  end

  def changeset(block, attrs) do
    block
    |> cast(attrs, [:account_id, :target_id])
    |> validate_required([:account_id, :target_id])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:account_id, :target_id], name: "blocks_account_target_index")
  end
end

defmodule SukhiFedi.Views.Mute do
  @moduledoc "One actor mutes another, until `expires_at` if it is set."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "mute")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_ref(:target_id, on_delete: :keep)
  hosi_final([:account_id, :target_id])
  hosi_unique([:account_id, :target_id], name: "mutes_account_target_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "mutes" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"mute/by"
    field :target_id, Ecto.Hosi.UUIDv7, source: :"mute/target"
    field :expires_at, :utc_datetime, source: :"mute/expires-at"
  end

  def changeset(mute, attrs) do
    mute
    |> cast(attrs, [:account_id, :target_id, :expires_at])
    |> validate_required([:account_id, :target_id])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:account_id, :target_id], name: "mutes_account_target_index")
  end
end

defmodule SukhiFedi.Views.UserDomainBlock do
  @moduledoc """
  One actor hides a whole host from themself (Mastodon `/api/v1/domain_blocks`). It is theirs
  only. The server-wide block is a `SukhiFedi.Views.Server`'s `block_severity`, which only an
  admin sets, and the two never share a record.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "user-domain-block")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_final([:account_id, :domain])
  hosi_unique([:account_id, :domain], name: "user_domain_blocks_account_domain_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "user_domain_blocks" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"user-domain-block/by"
    field :domain, :string, source: :"user-domain-block/domain"
  end

  def changeset(block, attrs) do
    block
    |> cast(attrs, [:account_id, :domain])
    |> validate_required([:account_id, :domain])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:account_id, :domain], name: "user_domain_blocks_account_domain_index")
  end
end

defmodule SukhiFedi.Views.AccountNote do
  @moduledoc "A private note one actor keeps about another. Only its writer sees it."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "account-note")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_ref(:target_id, on_delete: :keep)
  hosi_final([:account_id, :target_id])
  hosi_unique([:account_id, :target_id], name: "account_notes_account_target_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "account_notes" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"account-note/by"
    field :target_id, Ecto.Hosi.UUIDv7, source: :"account-note/target"
    field :comment, :string, default: "", source: :"account-note/comment"
  end

  def changeset(note, attrs) do
    note
    |> cast(attrs, [:account_id, :target_id, :comment])
    |> validate_required([:account_id, :target_id])
    |> validate_length(:comment, max: 2_000)
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:account_id, :target_id], name: "account_notes_account_target_index")
  end
end
