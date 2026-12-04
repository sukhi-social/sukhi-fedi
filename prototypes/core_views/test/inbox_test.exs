# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule CoreViews.InboxTest do
  use CoreViews.Case

  alias CoreViews.{
    FollowInvite,
    FollowRequest,
    Notification,
    Poll,
    PollOption,
    PollVote,
    PushSubscription
  }

  @alice account(2)
  @bob account(3)
  @carol account(4)

  defp notify(attrs), do: insert(%Notification{}, &Notification.changeset/2, attrs)

  test "a notification is one per to, from, kind and note, with or without a note" do
    note = note!(@alice)
    fav = %{account_id: @alice, from_account_id: @bob, kind: "favourite", note_id: note.id}
    follow = %{account_id: @alice, from_account_id: @bob, kind: "follow"}

    for attrs <- [fav, follow] do
      assert {:ok, _} = notify(attrs)
      assert {:error, cs} = notify(attrs)
      assert cs.errors[:account_id]
    end

    assert {:ok, _} = notify(%{follow | from_account_id: @carol})
    assert {:error, cs} = notify(%{follow | kind: "poke"})
    assert cs.errors[:kind]
  end

  test "a notification goes with its note, and when its sender's account is closed" do
    note = note!(@alice)

    {:ok, _} =
      notify(%{account_id: @alice, from_account_id: @bob, kind: "favourite", note_id: note.id})

    {:ok, _} = notify(%{account_id: @alice, from_account_id: @bob, kind: "follow"})
    {:ok, kept} = notify(%{account_id: @alice, from_account_id: @carol, kind: "follow"})

    {:ok, _} = Repo.delete(note)
    assert length(Repo.all(Notification)) == 2

    {:ok, _} = Repo.erase_account(kept(@bob))
    assert [kept.id] == Repo.all(from n in Notification, select: n.id)
  end

  test "a vote is one per choice per voter, and goes with the poll" do
    note = note!(@alice)
    {:ok, poll} = note |> Poll.for_note(%{multiple: true}) |> Repo.insert()
    {:ok, yes} = poll |> PollOption.for_poll(%{title: "yes", position: 0}) |> Repo.insert()
    {:ok, no} = poll |> PollOption.for_poll(%{title: "no", position: 1}) |> Repo.insert()

    vote = fn option ->
      attrs = %{account_id: @bob, poll_id: poll.id, option_id: option.id}
      insert(%PollVote{}, &PollVote.changeset/2, attrs)
    end

    assert {:ok, _} = vote.(yes)
    assert {:ok, _} = vote.(no)
    assert {:error, cs} = vote.(yes)
    assert cs.errors[:account_id]

    {:ok, _} = Repo.delete(note)
    assert Repo.all(PollVote) == []
  end

  test "a follow request is one per pair; the follower's closing erases it, the followee's deletes it" do
    req = fn from, to ->
      insert(%FollowRequest{}, &FollowRequest.changeset/2, %{
        follower_id: from,
        followee_id: to,
        follow_activity: %{"type" => "Follow"}
      })
    end

    {:ok, r} = req.(@bob, @alice)
    assert Repo.get(FollowRequest, r.id).follow_activity == %{"type" => "Follow"}
    assert {:error, _} = req.(@bob, @alice)
    {:ok, _} = req.(@carol, @alice)
    {:ok, _} = req.(@alice, @carol)

    {:ok, _} = Repo.erase_account(kept(@bob))
    assert length(Repo.all(FollowRequest)) == 2

    {:ok, _} = Repo.erase_account(kept(@carol))
    assert Repo.all(FollowRequest) == []
  end

  test "an endpoint and an invite code are each one" do
    sub = %{
      account_id: @alice,
      endpoint: "https://push.test/1",
      p256dh_key: "k",
      auth_key: "a",
      alerts: %{"mention" => true}
    }

    assert {:ok, _} = insert(%PushSubscription{}, &PushSubscription.changeset/2, sub)

    assert {:error, _} =
             insert(%PushSubscription{}, &PushSubscription.changeset/2, %{sub | account_id: @bob})

    assert {:ok, _} =
             insert(%FollowInvite{}, &FollowInvite.changeset/2, %{account_id: @alice, code: "c1"})

    assert {:error, cs} =
             insert(%FollowInvite{}, &FollowInvite.changeset/2, %{account_id: @bob, code: "c1"})

    assert cs.errors[:code]
  end
end
