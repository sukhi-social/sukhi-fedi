# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Profile do
  @moduledoc """
  An actor's public face: what its server shows and federates (name, bio, emojis, fields,
  pictures, public keys, inboxes, a move). One per actor. Its maker is the actor, so closing the
  account erases it, history and all, and the name record stays as a tombstone.

  What is not public stays in PostgreSQL: secrets (private keys, password, TOTP), settings
  (notifications, filters, translation) and what the server keeps for running (suspension,
  backfill state, when a remote actor was fetched). A bot is the name record's `kind`
  (`Service`), so there is no flag here.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "profile")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_final(:account_id)
  hosi_unique(:account_id, name: "profiles_account_index")
  hosi_many([:aliases])
  hosi_keyword(:group_openness, ["open", "moderated", "invite_only"])

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "profiles" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)

    # its own attribute, not `ap/attributed-to`: a rule belongs to the attribute, and "one per
    # actor" must not hold for notes
    field :account_id, Ecto.Hosi.UUIDv7, source: :"profile/actor"

    field :display_name, :string, source: :"profile/name"
    field :summary, :string, source: :"profile/summary"
    # what the person typed, before it became HTML
    field :summary_source, :string, source: :"profile/summary-source"
    field :emojis, {:array, :map}, default: [], source: :"profile/emojis"
    field :fields, {:array, :map}, default: [], source: :"profile/fields"
    field :avatar_url, :string, source: :"profile/avatar"
    field :banner_url, :string, source: :"profile/banner"
    field :avatar_decorations, {:array, :map}, default: [], source: :"profile/avatar-decorations"
    field :roles, {:array, :map}, default: [], source: :"profile/roles"
    field :location, :string, source: :"profile/location"
    field :birthday, :date, source: :"profile/birthday"
    field :locked, :boolean, default: false, source: :"profile/locked"
    field :discoverable, :boolean, default: false, source: :"profile/discoverable"
    field :indexable, :boolean, default: false, source: :"profile/indexable"

    field :public_key_id, :string, source: :"profile/public-key-id"
    field :public_key_pem, :string, source: :"profile/public-key-pem"
    field :public_key_jwk, :map, source: :"profile/public-key-jwk"
    field :ed25519_public_multibase, :string, source: :"profile/ed25519-public-multibase"

    field :inbox_url, :string, source: :"profile/inbox"
    field :shared_inbox_url, :string, source: :"profile/shared-inbox"
    # other identities it says are also it (AP `alsoKnownAs`), and where it moved to
    field :aliases, {:array, :string}, default: [], source: :"profile/also-known-as"
    field :moved_to_uri, :string, source: :"profile/moved-to"

    # what a Group says about joining and posting
    field :group_openness, :string, source: :"profile/group-openness"
    field :group_accepts_joins, :boolean, source: :"profile/group-accepts-joins"
    field :group_posting_restricted_to_mods, :boolean, source: :"profile/group-mods-post"
  end

  @fields [
    :display_name,
    :summary,
    :summary_source,
    :emojis,
    :fields,
    :avatar_url,
    :banner_url,
    :avatar_decorations,
    :roles,
    :location,
    :birthday,
    :locked,
    :discoverable,
    :indexable,
    :public_key_id,
    :public_key_pem,
    :public_key_jwk,
    :ed25519_public_multibase,
    :inbox_url,
    :shared_inbox_url,
    :aliases,
    :moved_to_uri,
    :group_openness,
    :group_accepts_joins,
    :group_posting_restricted_to_mods
  ]

  @doc "The profile of `actor` (its name record)."
  def for_actor(actor, attrs), do: changeset(%__MODULE__{account_id: actor.id}, attrs)

  def changeset(profile, attrs) do
    profile
    |> cast(attrs, @fields)
    |> validate_required([:account_id])
    |> validate_inclusion(:group_openness, ["open", "moderated", "invite_only"])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:account_id, name: "profiles_account_index")
  end
end
