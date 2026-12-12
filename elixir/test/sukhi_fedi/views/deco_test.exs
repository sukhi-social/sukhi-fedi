# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.DecoTest do
  use SukhiFedi.ViewsCase
  alias SukhiFedi.Views.{Deco, DecoFollower, DecoNote, DecoPref}

  @alice account(2)
  @bob account(3)
  @town account(9)

  # a board found from outside: a Group actor of this server, held like a person
  defp deco!(attrs \\ %{}) do
    {:ok, _} =
      insert(%Actor{}, &Actor.changeset/2, %{
        id: @town,
        ap_id: uri(@town),
        username: "town-deco",
        kind: "Group"
      })

    attrs = Map.merge(%{actor_id: @town, slug: "town", name: "Town", created_by_id: @alice}, attrs)
    insert!(%Deco{}, &Deco.changeset/2, attrs)
  end

  test "a board is one per slug and per actor; a board need not have an actor" do
    town = deco!()
    assert {:error, cs} = insert(%Deco{}, &Deco.changeset/2, %{slug: "town", name: "again"})
    assert cs.errors[:slug]

    assert {:error, _} =
             insert(%Deco{}, &Deco.changeset/2, %{actor_id: @town, slug: "two", name: "2"})

    assert {:ok, %{actor_id: nil}} = insert(%Deco{}, &Deco.changeset/2, %{slug: "quiet", name: "Q"})

    for slug <- ["api", "-x", "Town"] do
      assert {:error, cs} = insert(%Deco{}, &Deco.changeset/2, %{slug: slug, name: "n"})
      assert cs.errors[:slug]
    end

    assert Repo.get(Deco, town.id).kind == "thread"
  end

  test "a board stays when its maker leaves, who made it is forgotten" do
    town = deco!(%{topic: "today", topic_by_id: @alice})
    {:ok, _} = Repo.erase_account(@alice)
    assert %{created_by_id: nil, topic_by_id: nil, topic: "today"} = Repo.get(Deco, town.id)
  end

  test "a board's notes are their makers', and go with the note or the board" do
    town = deco!()
    a = note!(@alice)
    b = note!(@bob)

    place = %{"name" => "park", "lat" => 1.5, "lng" => 2.5}
    {:ok, da} = town |> DecoNote.for_note(a, %{place: place}) |> Repo.insert()

    {:ok, _} = town |> DecoNote.for_note(b, %{as_article: true}) |> Repo.insert()
    assert da.account_id == @alice
    assert Repo.get(DecoNote, da.id).place == Map.put(place, "url", "")
    assert {:error, _} = town |> DecoNote.for_note(a, %{}) |> Repo.insert()

    {:ok, _} = Repo.delete(a)
    assert [%{note_id: bid}] = Repo.all(DecoNote)
    assert bid == b.id

    {:ok, _} =
      insert(%DecoFollower{}, &DecoFollower.changeset/2, %{follower_id: @bob, deco_id: town.id})

    {:ok, _} =
      insert(%DecoPref{}, &DecoPref.changeset/2, %{
        account_id: @bob,
        deco_id: town.id,
        notify: "all"
      })

    {:ok, _} = Repo.delete(town)
    assert [] == Repo.all(DecoNote) ++ Repo.all(DecoFollower) ++ Repo.all(DecoPref)
  end

  test "following and reading a board are one per person" do
    town = deco!()
    f = %{follower_id: @bob, deco_id: town.id}
    {:ok, _} = insert(%DecoFollower{}, &DecoFollower.changeset/2, f)
    assert {:error, _} = insert(%DecoFollower{}, &DecoFollower.changeset/2, f)

    p = %{account_id: @bob, deco_id: town.id}
    {:ok, _} = insert(%DecoPref{}, &DecoPref.changeset/2, p)
    assert {:error, _} = insert(%DecoPref{}, &DecoPref.changeset/2, p)

    assert {:error, cs} =
             insert(
               %DecoPref{},
               &DecoPref.changeset/2,
               %{p | account_id: @alice} |> Map.put(:notify, "loud")
             )

    assert cs.errors[:notify]
  end
end
