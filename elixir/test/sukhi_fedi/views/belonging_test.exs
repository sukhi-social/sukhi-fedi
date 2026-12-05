# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.BelongingTest do
  use SukhiFedi.ViewsCase

  alias SukhiFedi.Views.{
    AnnouncementDismissal,
    CleanupEntry,
    ConversationParticipant,
    GroupMembership,
    PullEntry,
    PullHead,
    QuoteAuthorization
  }

  @alice account(2)
  @bob account(3)
  @group account(4)

  test "a membership is one per member and group, and goes when the group is wiped" do
    m = %{member_id: @alice, group_id: @group}
    {:ok, _} = insert(%GroupMembership{}, &GroupMembership.changeset/2, m)
    assert {:error, _} = insert(%GroupMembership{}, &GroupMembership.changeset/2, m)

    assert {:error, cs} =
             insert(
               %GroupMembership{},
               &GroupMembership.changeset/2,
               %{m | member_id: @bob} |> Map.put(:state, "maybe")
             )

    assert cs.errors[:state]

    {:ok, _} = Repo.erase_account(@group)
    assert Repo.all(GroupMembership) == []
  end

  test "a quote grant is the quoted note's maker's, one per quoting object, and goes with the note" do
    note = note!(@alice)
    attrs = %{requester_id: @bob, interacting_object_uri: "https://far.test/notes/q"}

    {:ok, q} =
      note |> QuoteAuthorization.for_note(Map.put(attrs, :account_id, @bob)) |> Repo.insert()

    assert {q.account_id, q.state} == {@alice, "approved"}
    assert {:error, _} = note |> QuoteAuthorization.for_note(attrs) |> Repo.insert()

    {:ok, _} = Repo.delete(note)
    assert Repo.all(QuoteAuthorization) == []
  end

  test "a pull log is numbered per actor; its head counts with inc" do
    {:ok, head} = insert(%PullHead{}, &PullHead.changeset/2, %{account_id: @alice})
    assert {:error, _} = insert(%PullHead{}, &PullHead.changeset/2, %{account_id: @alice})

    {1, _} = Repo.update_all(from(h in PullHead, where: h.id == ^head.id), inc: [seq: 1])
    assert Repo.get(PullHead, head.id).seq == 1

    entry = %{
      account_id: @alice,
      seq: 1,
      activity_id: "https://here.test/a/1",
      body: %{"type" => "Create"}
    }

    {:ok, _} = insert(%PullEntry{}, &PullEntry.changeset/2, entry)

    assert {:error, cs} =
             insert(%PullEntry{}, &PullEntry.changeset/2, %{
               entry
               | activity_id: "https://here.test/a/2"
             })

    assert cs.errors[:account_id]

    assert {:ok, _} =
             insert(%PullEntry{}, &PullEntry.changeset/2, %{
               entry
               | account_id: @bob,
                 activity_id: "https://here.test/b/1"
             })
  end

  test "closing an account erases its memberships, conversations, dismissals, cleanup record and pull log" do
    {:ok, _} =
      insert(%GroupMembership{}, &GroupMembership.changeset/2, %{
        member_id: @alice,
        group_id: @group
      })

    {:ok, _} =
      insert(%ConversationParticipant{}, &ConversationParticipant.changeset/2, %{
        account_id: @alice,
        conversation_ap_id: "https://here.test/c/1",
        unread: true
      })

    {:ok, _} =
      insert(%AnnouncementDismissal{}, &AnnouncementDismissal.changeset/2, %{
        account_id: @alice,
        announcement_id: Ecto.UUID.generate(version: 7)
      })

    {:ok, _} =
      insert(%CleanupEntry{}, &CleanupEntry.changeset/2, %{
        account_id: @alice,
        note_id: Ecto.UUID.generate(version: 7),
        note_created_at: ~U[2026-01-01 00:00:00Z],
        deleted_at: ~U[2026-06-01 00:00:00Z],
        reason: "older than 150 days"
      })

    {:ok, _} = insert(%PullHead{}, &PullHead.changeset/2, %{account_id: @alice})

    {:ok, _} =
      insert(%PullEntry{}, &PullEntry.changeset/2, %{
        account_id: @alice,
        seq: 1,
        activity_id: "a",
        body: %{}
      })

    {:ok, bobs} =
      insert(%ConversationParticipant{}, &ConversationParticipant.changeset/2, %{
        account_id: @bob,
        conversation_ap_id: "https://here.test/c/1"
      })

    {:ok, _} = Repo.erase_account(@alice)

    views = [GroupMembership, AnnouncementDismissal, CleanupEntry, PullHead, PullEntry]
    assert Enum.flat_map(views, &Repo.all/1) == []
    assert [bobs.id] == Repo.all(from c in ConversationParticipant, select: c.id)
  end
end
