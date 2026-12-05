# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.List do
  @moduledoc "A person's list of actors, with the gates its timeline applies."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "list")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_final(:account_id)
  hosi_keyword(:replies_policy, ["followed", "list", "none"])
  hosi_keyword(:filter_replies, ["all", "hide", "to_me"])

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "lists" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"list/by"
    field :title, :string, source: :"list/title"
    field :replies_policy, :string, default: "list", source: :"list/replies-policy"
    field :exclusive, :boolean, default: false, source: :"list/exclusive"
    field :filter_only_media, :boolean, default: false, source: :"list/only-media"
    field :filter_hide_boosts, :boolean, default: false, source: :"list/hide-boosts"
    field :filter_hide_sensitive, :boolean, default: false, source: :"list/hide-sensitive"
    field :filter_keyword, :string, source: :"list/keyword"
    field :filter_replies, :string, default: "all", source: :"list/replies"
  end

  def changeset(list, attrs) do
    list
    |> cast(attrs, [
      :account_id,
      :title,
      :replies_policy,
      :exclusive,
      :filter_only_media,
      :filter_hide_boosts,
      :filter_hide_sensitive,
      :filter_keyword,
      :filter_replies
    ])
    |> validate_required([:account_id, :title])
    |> validate_length(:title, min: 1, max: 100)
    |> validate_inclusion(:replies_policy, ["followed", "list", "none"])
    |> validate_inclusion(:filter_replies, ["all", "hide", "to_me"])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
  end
end

defmodule SukhiFedi.Views.ListMember do
  @moduledoc """
  An actor on a list. Made only through `for_list/2`, so its maker is the list's; it goes when the
  list goes.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "list-member")
  hosi_owner(:owner_id)
  hosi_ref(:owner_id, on_delete: :keep)
  hosi_ref(:list_id, on_delete: :cascade)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_final([:owner_id, :list_id, :account_id])
  hosi_unique([:list_id, :account_id], name: "list_members_list_account_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "list_members" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :owner_id, Ecto.Hosi.UUIDv7, source: :"list-member/owner"
    field :list_id, Ecto.Hosi.UUIDv7, source: :"list-member/list"
    field :account_id, Ecto.Hosi.UUIDv7, source: :"list-member/actor"
  end

  @doc "`account_id` on `list`."
  def for_list(list, account_id) do
    %__MODULE__{owner_id: list.account_id, list_id: list.id}
    |> change(account_id: account_id)
    |> validate_required([:owner_id, :list_id, :account_id])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:list_id, :account_id], name: "list_members_list_account_index")
  end
end
