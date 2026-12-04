# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule CoreViews.OperatorsTest do
  use CoreViews.Case
  alias CoreViews.{Feedback, InboundEvent, OutboundEvent, Report}

  @alice account(2)
  @bob account(3)
  @mod account(4)

  test "a report stays; reporter, reported, note and moderator are forgotten as they go" do
    note = note!(@bob)

    {:ok, r} =
      insert(%Report{}, &Report.changeset/2, %{
        account_id: @alice,
        target_id: @bob,
        note_id: note.id,
        comment: "spam",
        resolved_by_id: @mod,
        status: "resolved"
      })

    assert {:error, cs} =
             insert(%Report{}, &Report.changeset/2, %{target_id: @bob, status: "maybe"})

    assert cs.errors[:status]

    {:ok, _} = Repo.erase_account(kept(@alice))
    {:ok, _} = Repo.erase_account(kept(@mod))
    assert %{account_id: nil, resolved_by_id: nil, target_id: @bob} = Repo.get(Report, r.id)

    {:ok, _} = Repo.erase_account(kept(@bob))
    assert %{target_id: nil, note_id: nil, comment: "spam"} = Repo.get(Report, r.id)
  end

  test "feedback stays when its sender leaves" do
    {:ok, f} =
      insert(%Feedback{}, &Feedback.changeset/2, %{
        account_id: @alice,
        body: "hi",
        handled_by_id: @mod
      })

    {:ok, _} = Repo.erase_account(kept(@alice))
    assert %{account_id: nil, handled_by_id: @mod, body: "hi"} = Repo.get(Feedback, f.id)
  end

  test "the federation archive's index is its actor's, erased with them" do
    now = DateTime.utc_now()

    inbound = %{
      actor_id: @bob,
      received_at: now,
      object_key: "in/1",
      body_sha256: "aa",
      activity_type: "Create"
    }

    {:ok, _} = insert(%InboundEvent{}, &InboundEvent.changeset/2, inbound)

    assert {:error, cs} =
             insert(%InboundEvent{}, &InboundEvent.changeset/2, %{inbound | object_key: "in/2"})

    assert cs.errors[:body_sha256]

    out = %{
      actor_id: @alice,
      activity_id: "https://here.test/a/1",
      inbox_url: "https://far.test/inbox",
      status: "ok",
      response_status: 202
    }

    {:ok, _} = insert(%OutboundEvent{}, &OutboundEvent.changeset/2, out)
    assert {:error, _} = insert(%OutboundEvent{}, &OutboundEvent.changeset/2, out)

    {:ok, _} =
      insert(%OutboundEvent{}, &OutboundEvent.changeset/2, %{
        out
        | inbox_url: "https://other.test/inbox"
      })

    {:ok, _} = Repo.erase_account(kept(@bob))
    assert Repo.all(InboundEvent) == []
    assert length(Repo.all(OutboundEvent)) == 2
  end
end
