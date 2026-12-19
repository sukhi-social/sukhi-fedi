# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.PollVote do
  @moduledoc "A vote: one per choice per voter. It goes when the choice or the poll goes."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "poll-vote")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_ref(:poll_id, on_delete: :cascade)
  hosi_ref(:option_id, on_delete: :cascade)
  hosi_final([:account_id, :poll_id, :option_id])
  hosi_unique([:account_id, :poll_id, :option_id], name: "poll_votes_account_poll_option_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "poll_votes" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"poll-vote/by"
    field :poll_id, Ecto.Hosi.UUIDv7, source: :"poll-vote/poll"
    field :option_id, Ecto.Hosi.UUIDv7, source: :"poll-vote/option"
  end

  def changeset(vote, attrs) do
    vote
    |> cast(attrs, [:account_id, :poll_id, :option_id])
    |> validate_required([:account_id, :poll_id, :option_id])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:account_id, :poll_id, :option_id],
      name: "poll_votes_account_poll_option_index"
    )
  end
end

defmodule SukhiFedi.Views.FollowRequest do
  @moduledoc """
  A follow waiting for a locked account to say yes. The follower is a name record now (it was a
  URI); the `Follow` activity is kept as it came, to answer it. The follower's inbox is on its
  profile.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "follow-request")
  hosi_owner(:follower_id)
  hosi_ref(:follower_id, on_delete: :keep)
  hosi_ref(:followee_id, on_delete: :cascade)
  hosi_final([:follower_id, :followee_id])
  hosi_unique([:followee_id, :follower_id], name: "follow_requests_followee_follower_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "follow_requests" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :follower_id, Ecto.Hosi.UUIDv7, source: :"follow-request/from"
    field :followee_id, Ecto.Hosi.UUIDv7, source: :"follow-request/to"
    field :follow_activity, :map, source: :"follow-request/activity"
  end

  def changeset(request, attrs) do
    request
    |> cast(attrs, [:follower_id, :followee_id, :follow_activity])
    |> validate_required([:follower_id, :followee_id])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:followee_id, :follower_id],
      name: "follow_requests_followee_follower_index"
    )
  end
end

defmodule SukhiFedi.Views.FollowInvite do
  @moduledoc """
  A follow invite code (FEP-bebd) of a locked account: a `Follow` that shows it is accepted
  without waiting.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "follow-invite")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_final([:account_id, :code])
  hosi_unique(:code, name: "follow_invites_code_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "follow_invites" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"follow-invite/by"
    field :code, :string, source: :"follow-invite/code"
  end

  def changeset(invite, attrs) do
    invite
    |> cast(attrs, [:account_id, :code])
    |> validate_required([:account_id, :code])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:code, name: "follow_invites_code_index")
  end
end
