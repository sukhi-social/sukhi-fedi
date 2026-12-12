# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.TimelinesTest do
  use SukhiFedi.ViewsCase

  @me account(2)
  @friend account(3)
  @other account(4)
  @here "https://here.test/%"

  setup do
    follow!(@me, @friend)
    follow!(@me, @other, "pending")
    :ok
  end

  defp home(opts \\ []),
    do: Timelines.home(@me, uri(@me), Keyword.put_new(opts, :reply_here, @here))

  defp ids(rows), do: Enum.map(rows, & &1.id)

  defp attachments(n) do
    for _ <- 1..n,
        do: insert!(%SukhiFedi.Views.Media{}, &SukhiFedi.Views.Media.changeset/2, %{account_id: @friend, url: "https://here.test/media/a.png"}).id
  end

  test "home: my notes and accepted follows', newest first, without direct notes" do
    a = note!(@me)
    b = note!(@friend, visibility: "followers")
    note!(@friend, visibility: "direct")
    note!(@other)

    assert ids(home()) == [b.id, a.id]
    assert ids(home(exclude_self: true)) == [b.id]
    assert ids(home(hidden: [@friend])) == [a.id]
  end

  test "home: boosts of public notes are interleaved by time" do
    old = DateTime.add(DateTime.utc_now(:second), -60)
    theirs = note!(@other, id: SukhiFedi.Views.Ids.id_at(old))
    quiet = note!(@other, visibility: "followers", id: SukhiFedi.Views.Ids.id_at(old))
    mine = note!(@me)
    boost = boost!(@friend, theirs)
    boost!(@friend, quiet)

    assert [%{id: id, booster_id: @friend, note: %{id: theirs_id}}, %Note{id: mine_id} | _] =
             home()

    assert {id, theirs_id, mine_id} == {boost.id, theirs.id, mine.id}
    # `theirs` itself is not in home: its author is not followed
    assert length(home()) == 2
    assert length(home(hide_boosts: true)) == 1
    assert length(home(gates: %{hide_boosts: [@friend]})) == 1
    assert length(home(excluded: [@friend])) == 1
    assert length(home(hidden: [@friend])) == 1
  end

  test "home: the list gates" do
    plain = note!(@friend)
    media = note!(@friend, media_ids: attachments(2))
    sensitive = note!(@friend, sensitive: true)
    reply_far = note!(@friend, in_reply_to_ap_id: "https://far.test/notes/1")
    reply_here = note!(@friend, in_reply_to_ap_id: "https://here.test/notes/1")
    all = [reply_here, reply_far, sensitive, media, plain] |> ids()

    assert ids(home()) == all
    assert ids(home(gates: %{only_media: [@friend]})) == [media.id]
    assert ids(home(only_media: true)) == [media.id]
    assert ids(home(gates: %{hide_sensitive: [@friend]})) == all -- [sensitive.id]
    assert ids(home(hide_sensitive: true)) == all -- [sensitive.id]
    assert ids(home(gates: %{hide_replies: [@friend]})) == all -- [reply_here.id, reply_far.id]
    assert ids(home(gates: %{replies_to_me: [@friend]})) == all -- [reply_far.id]
    assert ids(home(excluded: [@friend])) == [reply_here.id]
  end

  test "home: the keyword gate matches the text or a tag" do
    text = note!(@friend, content: "About Elixir today")
    # tags come from the text
    tagged = note!(@friend, content: "no word #elixir")
    note!(@friend, content: "nothing")
    mine = note!(@me, content: "nothing of mine")

    assert ids(home(keywords: [{[@friend], "#Elixir"}])) == [mine.id, tagged.id]
    assert ids(home(keywords: [{[@friend], "elixir"}])) == [mine.id, tagged.id, text.id]
  end

  test "home: paging by id" do
    notes = for _ <- 1..7, do: note!(@friend)
    newest = notes |> ids() |> Enum.reverse()

    first = home(limit: 3)
    second = home(limit: 3, max_id: List.last(first).id)

    assert ids(first) == Enum.take(newest, 3)
    assert ids(second) == newest |> Enum.drop(3) |> Enum.take(3)
    third = Enum.find(notes, &(&1.id == Enum.at(newest, 2)))
    assert ids(home(since_id: third.id)) == Enum.take(newest, 2)
  end

  test "home: pages by id over local notes, remote notes and boosts" do
    old = DateTime.add(DateTime.utc_now(:second), -60)
    theirs = note!(@other, id: SukhiFedi.Views.Ids.id_at(old))
    first = note!(@friend)
    # stored now, published long ago by its server: placed by when it came
    far =
      note!(@friend,
        domain: "far.test",
        ap_id: "https://far.test/notes/2",
        published_at: ~U[2020-01-01 00:00:00Z]
      )

    boost = boost!(@friend, theirs)
    last = note!(@friend)
    all = [last.id, boost.id, far.id, first.id]

    assert ids(home()) == all

    pages =
      Stream.unfold(nil, fn after_ ->
        case home(limit: 1, max_id: after_) do
          [row] -> {row.id, row.id}
          [] -> nil
        end
      end)

    assert Enum.take(pages, 10) == all
    assert ids(home(max_id: SukhiFedi.Views.Ids.s1(boost.id, "xa"))) == [far.id, first.id]

    # an undone boost still names its place; something that is not an id names none
    Repo.delete!(boost)
    assert ids(home(max_id: boost.id)) == [far.id, first.id]
    assert home(max_id: "12345") == []
  end

  test "home: asks the index again while the gates leave too few" do
    wanted = for _ <- 1..3, do: note!(@friend, media_ids: attachments(1))
    for _ <- 1..60, do: note!(@friend)

    assert ids(home(only_media: true, limit: 3)) == wanted |> ids() |> Enum.reverse()
  end

  # the widening asks about more and more ids; unchunked, Datalevin failed to compile the query
  @tag :real
  test "home: finds nothing among many posts without failing" do
    now = DateTime.utc_now(:second)

    # a second apart: among thousands of equal times a step of the walk nears the 5 s limit (README)
    rows =
      for i <- 1..11_000,
          do: %{account_id: @friend, content: "n", id: SukhiFedi.Views.Ids.id_at(DateTime.add(now, -i))}

    insert_many(%Note{}, &Note.changeset/2, rows)

    assert home(only_media: true) == []
  end

  # reactions share `ap/actor`; the boost index must not make the walk read them
  @tag :real
  test "home: an account's boosts are found behind many newer reactions" do
    old = DateTime.add(DateTime.utc_now(:second), -60)
    theirs = note!(@other, id: SukhiFedi.Views.Ids.id_at(old))
    boost = boost!(@friend, theirs, id: SukhiFedi.Views.Ids.id_at(old))

    notes = for _ <- 1..3_000, do: %{account_id: @other, content: "n"}
    rows = insert_many(%Note{}, &Note.changeset/2, notes)

    reactions = for %{id: id} <- rows, do: %{account_id: @friend, note_id: id, emoji: "a"}
    insert_many(%Reaction{}, &Reaction.changeset/2, reactions)

    assert [%{id: found}] = home()
    assert found == boost.id
  end

  test "public from known authors: their public notes, newest first, with gates and pages" do
    a = note!(@me)
    note!(@friend, visibility: "unlisted")
    b = note!(@friend, sensitive: true)
    note!(@other)
    c = note!(@me)
    authors = [@me, @friend]

    assert ids(Timelines.public(authors: authors)) == [c.id, b.id, a.id]
    assert ids(Timelines.public(authors: authors, hidden: [@friend])) == [c.id, a.id]
    assert ids(Timelines.public(authors: authors, hide_sensitive: true)) == [c.id, a.id]
    assert ids(Timelines.public(authors: authors, limit: 2)) == [c.id, b.id]
    assert ids(Timelines.public(authors: authors, max_id: b.id)) == [a.id]
    assert ids(Timelines.public(authors: authors, since_id: a.id)) == [c.id, b.id]
    assert Timelines.public(authors: []) == []
  end

  test "public and tag: local public notes only" do
    local = note!(@friend, content: "#xy")
    remote = note!(@other, content: "#xy", ap_id: "https://far.test/notes/9")
    note!(@friend, visibility: "unlisted", content: "#xy")
    gone = note!(@friend, content: "#xy")
    {:ok, _} = Repo.delete(gone)

    assert ids(Timelines.public()) == [local.id]
    assert ids(Timelines.public(local: false)) == [remote.id, local.id]
    assert ids(Timelines.public(local: false, hidden: [@other])) == [local.id]
    assert ids(Timelines.tag("#XY")) == [local.id]
    assert ids(Timelines.tag("xy", local: false)) == [remote.id, local.id]
    assert Timelines.tag("zz") == []
  end
end
