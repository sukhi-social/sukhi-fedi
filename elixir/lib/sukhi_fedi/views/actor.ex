# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Actor do
  @moduledoc """
  An actor's name record: who someone is, here or on another server. Its id is the id of the
  account's row in PostgreSQL (secrets, settings and the rest stay there). Records an account
  made point at it, and it owns them.

  It belongs to no one (`:nobody`). When an account is closed, `Repo.erase_account/1` erases what
  it owned and leaves the name record as a tombstone, so the name is not given to anyone again.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "actor")
  hosi_owner(:nobody)

  hosi_tombstone(
    keep: [:ap_id, :username, :domain],
    set: [type: "tombstone", former_type: "actor"],
    mark: :deleted_at
  )

  # Only name records have these attributes, so the rules need no type, and they hold on the
  # tombstone too: a closed account's name stays taken. A nil never conflicts, so a name of this
  # server (no domain) has its own rule.
  hosi_unique(:username, where: [null: [:domain]], name: "actors_username_index")
  hosi_unique([:username, :domain], name: "actors_username_domain_index")

  hosi_keyword(:kind, ["Person", "Service", "Group", "Application"])

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "actors" do
    hosi_attributes(SukhiFedi.Views.ActivityPub,
      type: :type,
      former_type: :former_type,
      ap_id: :uri,
      username: :preferred_username,
      deleted_at: :deleted
    )

    # empty for an actor of this server
    field :domain, :string, source: :"actor/domain"
    field :kind, :string, default: "Person", source: :"actor/kind"
  end

  @doc "`id` is the account's id in PostgreSQL: it is given, never made here."
  def changeset(actor, attrs) do
    actor
    |> cast(attrs, [:id, :ap_id, :username, :domain, :kind])
    |> validate_required([:id, :ap_id, :username])
    |> unique_constraint(:ap_id, name: "actors_ap/uri_index")
    |> unique_constraint(:username, name: "actors_username_index")
    |> unique_constraint([:username, :domain], name: "actors_username_domain_index")
  end
end
