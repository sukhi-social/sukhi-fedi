# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Timelines do
  @moduledoc """
  The timeline queries over the views: home, a set of authors' boosts, public, bubble and tag,
  with their gates. `SukhiFedi.Timelines` is the door: it reads lists, blocks and mutes into the
  id lists below, and puts on what a page is shown with (authors, media, refs, boosters).

    * `:hidden` – authors blocked, muted or silenced
    * `:excluded` – members of exclusive lists
    * `:gates` – `%{only_media:, hide_boosts:, hide_sensitive:, hide_replies:, replies_to_me:}`
    * `:keywords` – `[{member_ids, keyword}]`
    * `:reply_here` – the `like` pattern of a post on this server
    * `:authors` – for `public/1`, the accounts to read from: the page is found through their
      newest notes, not by filtering every note
    * `:max_id`, `:since_id`, `:min_id` – API IDs (a boost row's is the boost's own). A row's
      place is its id, a UUIDv7: when it was stored here, whatever its server says.
  """
  import Ecto.Query
  alias SukhiFedi.Views.{Boost, Follow, Ids, Note}
  alias SukhiFedi.Repo

  # most places in one step of the index walk: Datalevin fails to compile `id in ^ids` with another
  # condition at 10,240 ids, and a read gives up after 5 s
  @step 2_000

  def home(account_id, actor_uri, opts \\ []),
    do: paged(opts, &home_page(account_id, actor_uri, &1))

  defp home_page(account_id, actor_uri, opts) do
    limit = Map.get(opts, :limit, 20)
    hidden = Map.get(opts, :hidden, [])
    excluded = Map.get(opts, :excluded, [])
    gates = gates(opts)

    following = following(actor_uri)
    mine = if opts[:exclude_self], do: [], else: [account_id]
    note_ids = mine ++ (following -- hidden)
    # What sukhi's comments ask for. `SukhiFedi.Timelines` has `a -- (b -- (c -- d))`, which does
    # not drop `hide_boosts` or hidden boosters (`--` is right-associative).
    boost_ids = mine ++ (((following -- excluded) -- gates.hide_boosts) -- hidden)

    notes =
      newest(Note, note_ids, limit, opts, fn ids ->
        Note
        |> where([n], n.id in ^ids)
        |> skip_shells()
        |> gate(excluded, fn q, m ->
          pattern = Map.fetch!(opts, :reply_here)
          where(q, [n], n.account_id not in ^m or like(n.in_reply_to_ap_id, ^pattern))
        end)
        |> where([n], n.visibility in ^SukhiFedi.Visibility.not_direct())
        |> gate(gates.only_media, fn q, m ->
          where(q, [n], n.account_id not in ^m or not is_nil(n.media_ids))
        end)
        |> gate(gates.hide_sensitive, fn q, m ->
          where(q, [n], n.account_id not in ^m or (n.sensitive == false and is_nil(n.cw)))
        end)
        |> gate(gates.hide_replies, fn q, m ->
          where(q, [n], n.account_id not in ^m or is_nil(n.in_reply_to_ap_id))
        end)
        |> gate(gates.replies_to_me, fn q, m ->
          pattern = Map.fetch!(opts, :reply_here)

          where(
            q,
            [n],
            n.account_id not in ^m or is_nil(n.in_reply_to_ap_id) or
              like(n.in_reply_to_ap_id, ^pattern)
          )
        end)
        |> keyword_gates(Map.get(opts, :keywords, []))
        |> only_media(opts[:only_media])
        |> hide_sensitive(opts[:hide_sensitive])
        |> page(opts)
        |> Repo.all()
      end)

    boosts = if opts[:hide_boosts], do: [], else: boost_page(boost_ids, limit, opts, hidden)

    (notes ++ boosts) |> Enum.sort_by(& &1.id, :desc) |> Enum.take(limit)
  end

  def following(actor_uri) do
    Repo.all(
      from f in Follow,
        where: f.follower_uri == ^actor_uri and f.state == "accepted",
        select: f.followee_id
    )
  end

  @doc "Boosts as `%{id: boost id, booster_id:, published_at:, note:}`."
  def boosts(account_ids, limit, opts, hidden),
    do: paged(opts, &boost_page(account_ids, limit, &1, hidden))

  defp boost_page(account_ids, limit, opts, hidden) do
    newest(Boost, account_ids, limit, opts, fn ids ->
      from(b in Boost,
        join: n in Note,
        on: n.id == b.note_id,
        where: b.id in ^ids,
        where: n.visibility in ^SukhiFedi.Visibility.public_only(),
        where: is_nil(n.hollowed_at),
        order_by: [desc: b.id],
        limit: ^limit,
        select: %{id: b.id, booster_id: b.account_id, published_at: b.published_at, note: n}
      )
      |> gate(hidden, fn q, m -> where(q, [_b, n], n.account_id not in ^m) end)
      |> page_bounds(opts)
      |> Repo.all()
    end)
  end

  def public(opts \\ []), do: paged(opts, &public_page/1)

  # A known set of authors (the local page): their newest notes, then the gates. Asking every
  # note whether it has no domain reads them all.
  defp public_page(%{authors: authors} = opts) do
    limit = Map.get(opts, :limit, 20)

    newest(Note, authors -- Map.get(opts, :hidden, []), limit, opts, fn ids ->
      Note
      |> where([n], n.id in ^ids)
      |> where([n], n.visibility == ^:public)
      |> skip_shells()
      |> only_media(opts[:only_media])
      |> hide_sensitive(opts[:hide_sensitive])
      |> page(opts)
      |> Repo.all()
    end)
    |> Enum.sort_by(& &1.id, :desc)
    |> Enum.take(limit)
  end

  defp public_page(opts) do
    Note
    |> where([n], n.visibility == ^:public)
    |> where([n], n.account_id not in ^Map.get(opts, :hidden, []))
    |> skip_shells()
    |> local_only(Map.get(opts, :local, true))
    |> page(opts)
    |> only_media(opts[:only_media])
    |> hide_sensitive(opts[:hide_sensitive])
    |> Repo.all()
  end

  @doc "Public remote notes from `domains` (the bubble's trusted instances)."
  def bubble(domains, opts \\ []), do: paged(opts, &bubble_page(domains, &1))

  defp bubble_page(domains, opts) do
    Note
    |> where([n], n.visibility == ^:public and n.domain in ^domains)
    |> skip_shells()
    |> gate(Map.get(opts, :hidden, []), fn q, m -> where(q, [n], n.account_id not in ^m) end)
    |> only_media(opts[:only_media])
    |> hide_sensitive(opts[:hide_sensitive])
    |> page(opts)
    |> Repo.all()
  end

  def tag(hashtag, opts \\ []), do: paged(opts, &tag_page(hashtag, &1))

  defp tag_page(hashtag, opts) do
    name = hashtag |> String.trim_leading("#") |> String.downcase()

    Note
    |> where([n], ^name in n.tags and n.visibility == ^:public)
    |> skip_shells()
    |> local_only(Map.get(opts, :local, true))
    |> only_media(opts[:only_media])
    |> hide_sensitive(opts[:hide_sensitive])
    |> page(opts)
    |> Repo.all()
  end

  # the page after places given as API IDs (`Ids.cursor/1`); one that names no place gives an empty
  # page
  defp paged(opts, page) do
    [:max_id, :since_id, :min_id]
    |> Enum.reduce_while(Map.new(opts), fn key, opts ->
      case opts[key] && Ids.cursor(opts[key]) do
        nil -> {:cont, opts}
        {:ok, place} -> {:cont, Map.put(opts, key, place)}
        _ -> {:halt, :error}
      end
    end)
    |> case do
      :error -> []
      opts -> page.(opts)
    end
  end

  # A shell (`SukhiFedi.RemoteRetention`) has no body to show in a list; opening one fills it.
  defp skip_shells(query), do: where(query, [n], is_nil(n.hollowed_at))

  # sukhi's `EXISTS (SELECT 1 FROM note_media ..)`: the note has an attachment
  defp only_media(query, true), do: where(query, [n], not is_nil(n.media_ids))
  defp only_media(query, _), do: query

  defp hide_sensitive(query, true),
    do: where(query, [n], n.sensitive == false and is_nil(n.cw))

  defp hide_sensitive(query, _), do: query

  defp local_only(query, true), do: where(query, [n], is_nil(n.domain))
  defp local_only(query, _), do: query

  defp keyword_gates(query, gates) do
    Enum.reduce(gates, query, fn {members, keyword}, q ->
      pattern = "%" <> String.downcase(keyword) <> "%"
      tag = keyword |> String.trim_leading("#") |> String.downcase()

      where(
        q,
        [n],
        n.account_id not in ^members or is_nil(n.content) or
          like(fragment("lower(?)", n.content), ^pattern) or ^tag in n.tags
      )
    end)
  end

  defp gates(opts) do
    Map.merge(
      %{only_media: [], hide_boosts: [], hide_sensitive: [], hide_replies: [], replies_to_me: []},
      Map.get(opts, :gates, %{})
    )
  end

  defp gate(query, [], _fun), do: query
  defp gate(query, ids, fun), do: fun.(query, ids)

  defp page(query, opts) do
    query |> page_bounds(opts) |> order_by([n], desc: n.id) |> limit(^Map.get(opts, :limit, 20))
  end

  defp page_bounds(query, opts) do
    Enum.reduce([:max_id, :since_id, :min_id], query, fn key, q ->
      case {key, opts[key]} do
        {_, nil} -> q
        {:max_id, id} -> where(q, [n], n.id < ^id)
        {_, id} -> where(q, [n], n.id > ^id)
      end
    end)
  end

  # `SukhiFedi.Timelines.newest/5`: candidates from the (account, registered_at) index while the
  # gates leave fewer than asked. sukhi asks again from the top for twice as many; this goes on from
  # the last place, in steps that stop growing.
  defp newest(_view, [], _limit, _opts, _run), do: []

  defp newest(view, account_ids, limit, opts, run) do
    place =
      case opts[:max_id] do
        nil -> nil
        id -> %{at: Ids.stored_at(id), id: id}
      end

    floor =
      case opts[:since_id] || opts[:min_id] do
        nil -> nil
        id -> Ids.stored_at(id)
      end

    walk(view, account_ids, limit, run, place, floor, max(limit * 2, 40), [])
  end

  defp walk(view, account_ids, limit, run, place, floor, n, found) do
    places = Repo.highest_in(view, {:account_id, :registered_at}, account_ids, n, after: place)
    found = found ++ run.(Enum.map(places, & &1.id))

    cond do
      length(found) >= limit ->
        found

      length(places) < n ->
        found

      floor != nil and DateTime.compare(List.last(places).at, floor) == :lt ->
        found

      true ->
        walk(view, account_ids, limit, run, List.last(places), floor, min(n * 2, @step), found)
    end
  end
end
