# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.OwnTest do
  use SukhiFedi.ViewsCase
  alias SukhiFedi.Views.{Draft, List, ListMember, Marker, Scheduled}

  @alice account(2)
  @bob account(3)
  @carol account(4)

  test "a list's members are the list's maker's, one per actor, and go with the list" do
    {:ok, list} = insert(%List{}, &List.changeset/2, %{account_id: @alice, title: "friends"})
    {:ok, _} = list |> ListMember.for_list(@bob) |> Repo.insert()
    {:ok, _} = list |> ListMember.for_list(@carol) |> Repo.insert()

    assert {:error, cs} = list |> ListMember.for_list(@bob) |> Repo.insert()
    assert cs.errors[:list_id]
    assert [@alice, @alice] == Repo.all(from m in ListMember, select: m.owner_id)

    {:ok, _} = Repo.delete(list)
    assert Repo.all(ListMember) == []
  end

  test "a list's gates take known values only" do
    assert {:error, cs} =
             insert(%List{}, &List.changeset/2, %{
               account_id: @alice,
               title: "x",
               replies_policy: "everyone",
               filter_replies: "some"
             })

    assert cs.errors[:replies_policy] && cs.errors[:filter_replies]
  end

  test "one draft per person; one marker per timeline" do
    {:ok, _} = insert(%Draft{}, &Draft.changeset/2, %{account_id: @alice, text: "hm"})
    assert {:error, cs} = insert(%Draft{}, &Draft.changeset/2, %{account_id: @alice})
    assert cs.errors[:account_id]

    marker = %{account_id: @alice, timeline: "home", last_read_id: Ecto.UUID.generate(version: 7)}
    {:ok, _} = insert(%Marker{}, &Marker.changeset/2, marker)
    assert {:error, _} = insert(%Marker{}, &Marker.changeset/2, marker)
    assert {:ok, _} = insert(%Marker{}, &Marker.changeset/2, %{marker | timeline: "notifications"})
    assert {:error, cs} = insert(%Marker{}, &Marker.changeset/2, %{marker | timeline: "local"})
    assert cs.errors[:timeline]
  end

  test "closing an account erases its lists, members, drafts, scheduled posts and markers" do
    {:ok, list} = insert(%List{}, &List.changeset/2, %{account_id: @alice, title: "l"})
    {:ok, _} = list |> ListMember.for_list(@bob) |> Repo.insert()
    {:ok, _} = insert(%Draft{}, &Draft.changeset/2, %{account_id: @alice})

    {:ok, s} =
      insert(%Scheduled{}, &Scheduled.changeset/2, %{
        account_id: @alice,
        params: %{"status" => "later"},
        scheduled_at: ~U[2030-01-01 00:00:00Z],
        oban_job_id: 7
      })

    assert Repo.get(Scheduled, s.id).params == %{"status" => "later"}
    {:ok, theirs} = insert(%List{}, &List.changeset/2, %{account_id: @bob, title: "b"})
    {:ok, _} = theirs |> ListMember.for_list(@alice) |> Repo.insert()

    {:ok, _} = Repo.erase_account(@alice)

    assert [] == Repo.all(Draft) ++ Repo.all(Scheduled) ++ Repo.all(Marker)
    assert [theirs.id] == Repo.all(from l in List, select: l.id)
    # on bob's list, alice stays as her name record's tombstone
    assert [%{account_id: @alice}] = Repo.all(ListMember)
  end
end
