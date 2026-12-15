# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiDelivery.Outbox.DeliveredInboxesTest do
  @moduledoc """
  A Delete went to the followers and relays only, so the author of the note a
  reply answered, the people it mentioned and its group kept their copy.
  `Recipients.delivered_inboxes/1` names every inbox the Create reached, and
  the Delete and the Update go there too.
  """
  # Needs PostgreSQL (`scripts/test-pgrust.sh`), like test/queue.
  use ExUnit.Case, async: false

  @moduletag :integration

  alias SukhiDelivery.QueueRepo
  alias SukhiDelivery.Outbox.Recipients
  alias SukhiDelivery.Schema.DeliveryReceipt

  setup_all do
    for app <- [:ecto_sql, :postgrex], do: {:ok, _} = Application.ensure_all_started(app)
    start_supervised!(QueueRepo)
    :ok
  end

  setup do
    QueueRepo.delete_all(DeliveryReceipt)
    :ok
  end

  defp receipt!(activity_id, inbox, status) do
    %DeliveryReceipt{}
    |> DeliveryReceipt.changeset(%{activity_id: activity_id, inbox_url: inbox, status: status})
    |> QueueRepo.insert!()
  end

  test "every inbox the activity was delivered to, once each" do
    create = "https://sukhi.test/users/a/notes/1/activity"
    receipt!(create, "https://parent.example/inbox", "delivered")
    receipt!(create, "https://mentioned.example/inbox", "delivered")
    receipt!(create, "https://gone.example/inbox", "gone")
    receipt!(create, "https://down.example/inbox", "failed")
    receipt!("https://sukhi.test/users/a/notes/2/activity", "https://other.example/inbox", "delivered")

    assert Enum.sort(Recipients.delivered_inboxes(create)) ==
             ["https://mentioned.example/inbox", "https://parent.example/inbox"]
  end

  test "no activity id, no inboxes" do
    assert Recipients.delivered_inboxes(nil) == []
  end
end
