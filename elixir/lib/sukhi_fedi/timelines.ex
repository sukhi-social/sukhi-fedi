# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Timelines do
  @moduledoc """
  Timeline queries for the Mastodon REST surface.

  Returns `Note` rows directly (not `Object` raw_json rows) so the api
  side can render Status JSON via `MastodonStatus.render/1` without
  parsing JSON-LD.

  The `:feeds` addon's Object-based queries are kept for the legacy
  `objects` table aggregation but are not used here. Once inbound AP
  Create(Note) writes a `notes` row in addition to `objects`, both
  paths can converge.
  """

  alias SukhiFedi.Schema.NoteTag
  import Ecto.Query

  alias SukhiFedi.{Accounts, HotCache, Repo}
  alias SukhiFedi.Store.Ids
  alias SukhiFedi.Lists
  alias SukhiFedi.Addons.Moderation
  alias SukhiFedi.Schema.{Account, Boost, Follow, Note, Tag}

  @default_limit 20
  @max_limit 40

  # A boost has no snowflake id of its own — it's a plain `bigserial` row — so
  # the home feed mints a cursor from the boost's `created_at` via
  # `SukhiFedi.Store.Ids` (the same layout as a note id). That puts boosts and
  # notes in one time-sortable id space, which is what lets us interleave them
  # and keep id-based (`max_id`/`since_id`) pagination working across both.

  @doc """
  Home timeline: notes from accounts the viewer follows (state=accepted),
  plus the viewer's own notes, interleaved with boosts (reblogs) by those
  same accounts. Newest first. Mastodon pagination opts.

  `:exclude_self` drops the viewer's own notes and boosts — for a surface
  that means "what my friends said" rather than "everything I can see".

  Boosts come back as wrapper maps (`%{__boost__: true, ...}`) carrying the
  booster and the already-enriched boosted note; `MastodonStatus.render`
  turns each into a reblog Status. Notes come back as `%Note{}` as before.
  """
  @spec home(Account.t() | integer(), keyword() | map()) :: [Note.t() | map()]
  def home(%Account{} = account, opts \\ []),
    do: held(fn -> home_query(account, opts) end)

  defp home_query(%Account{id: id, username: username}, opts) do
    opts = normalize_opts(opts)
    limit = opts |> Map.get(:limit, @default_limit) |> clamp_limit()

    actor_uri = local_actor_uri(username)
    following_account_ids = following_local_account_ids(actor_uri)

    # Members of an *exclusive* circle are followed (so their posts arrive)
    # but kept out of home — you read them in the circle's own feed. One
    # exception: their *replies to a post on this server* (in_reply_to points
    # back here, ≈ to you) still surface, so a circle member talking to you is
    # never silently dropped from home. Boosts have no reply notion, so circle
    # members stay fully quiet there (boost_account_ids keeps the subtraction).
    excluded = Lists.excluded_account_ids(id)
    reply_here = "https://#{SukhiFedi.Config.domain!()}/%"

    # Per-list home gate: members of a (non-exclusive) *gated* list have their
    # posts narrowed in home — a post must pass every condition of every list
    # that holds the author. only_media members must carry media,
    # hide_sensitive members must be non-sensitive, hide_boosts members' boosts
    # are dropped, hide_replies members' replies are dropped, replies_to_me
    # members' replies must answer a post here, and a keyword member's post
    # must match (applied as the NOT EXISTS gate below, since it varies per
    # list). Everyone else is untouched. (Global opts[:*] filters from the
    # timeline dropdown still apply on top.)
    pl = Lists.home_filter_members(id)

    # Accounts the viewer has blocked or muted drop out of their own home
    # feed (and its boosts). Accounts on a `:silence`-severity instance drop
    # out of *everyone's* feed (operator policy, not per-viewer) — the same
    # id-subtraction, one global set.
    hidden = Moderation.hidden_author_ids(id) ++ Moderation.silenced_author_ids()

    # `:exclude_self` ── 自分の投稿を、自分の読む面から外す。
    #
    # Mastodon の home が自分を抱えているのは、他に置き場が無かった
    # 名残りでもある(出した確認・会話の文脈・振り返り)。natadeco では
    # それぞれに家がある ── 出したことは板で見え、会話の文脈は返信が
    # 親を一段抱えるので読め、振り返りはプロフィール、反応が来たかは
    # 通知。残るのは「反応の付かない自分の投稿を、自分で何度も見る」
    # ことだけなので、外せるようにしておく。
    mine = if opts[:exclude_self], do: [], else: [id]

    note_account_ids = mine ++ (following_account_ids -- hidden)

    # `--` is right-associative: take the three sets away as one list.
    boost_account_ids =
      mine ++ (following_account_ids -- (excluded ++ pl.hide_boosts ++ hidden))

    load_notes = fn ->
      newest(Note, note_account_ids, limit, opts, fn ids ->
        Note
        |> where([n], n.id in ^ids)
        # These five are `account not in <members> or <condition>`. With no
        # members the clause is always true, so `gated/3` leaves it out: on
        # Datalevin an `or` with `like`/`EXISTS` is re-checked in Elixir on
        # every candidate row, ~1.2 s each for someone who follows a lot.
        |> gated(excluded, fn q, ids ->
          where(q, [n], n.account_id not in ^ids or like(n.in_reply_to_ap_id, ^reply_here))
        end)
        |> where([n], n.visibility in ^SukhiFedi.Visibility.not_direct())
        |> gated(pl.only_media, fn q, ids ->
          where(
            q,
            [n],
            n.account_id not in ^ids or
              fragment("EXISTS (SELECT 1 FROM note_media nm WHERE nm.note_id = ?)", n.id)
          )
        end)
        |> gated(pl.hide_sensitive, fn q, ids ->
          where(q, [n], n.account_id not in ^ids or (n.sensitive == false and is_nil(n.cw)))
        end)
        |> gated(pl.hide_replies, fn q, ids ->
          where(q, [n], n.account_id not in ^ids or is_nil(n.in_reply_to_ap_id))
        end)
        |> gated(pl.replies_to_me, fn q, ids ->
          where(
            q,
            [n],
            n.account_id not in ^ids or is_nil(n.in_reply_to_ap_id) or
              like(n.in_reply_to_ap_id, ^reply_here)
          )
        end)
        # Keyword gate: a post from an author who sits in a keyword-carrying
        # (non-exclusive) list of the viewer's must match that keyword — in its
        # content, or as a hashtag when the keyword leads with `#`. Each such
        # list is its own constraint (a violation is a missed keyword), so a post
        # is dropped if *any* containing keyword list goes unmatched.
        |> keyword_gate(id)
        |> maybe_only_media(opts[:only_media])
        |> maybe_hide_sensitive(opts[:hide_sensitive])
        |> apply_paging(opts)
        |> Repo.all()
      end)
      |> Repo.preload([:media, :tags, account: &Accounts.by_ids/1])
      |> SukhiFedi.Notes.with_refs(id)
    end

    # RT(ブースト)を隠すフィルタ。home だけがブーストを混ぜるので、ここで止める。
    # per-list の hide_boosts メンバーは boost_account_ids から既に引いてある。
    load_boosts = fn ->
      if opts[:hide_boosts], do: [], else: home_boosts(boost_account_ids, opts, limit, id, hidden)
    end

    notes = load_notes.()
    boosts = load_boosts.()

    # Both notes (id) and boost wrappers (synthesized id) share one
    # time-sortable id space, so a plain id-desc merge is chronological.
    (notes ++ boosts)
    |> Enum.sort_by(& &1.id, :desc)
    |> Enum.take(limit)
  end

  @doc """
  Boosts made by a single account, wrapped as reblog rows for that
  account's profile timeline. Same visibility/cursor/paging rules as the
  home feed (it's `home_boosts` over a one-account list), so a profile and
  the home feed agree on what a boost looks like and how it pages.
  """
  @spec account_boosts(integer(), map(), integer(), integer() | nil) :: [map()]
  def account_boosts(account_id, opts, limit, viewer_id),
    do: home_boosts([account_id], opts, limit, viewer_id)

  # Boosts by `account_ids`, wrapped for the reblog render. Only reblogs of
  # public/unlisted notes surface — a followers-only or direct note must not
  # leak into the home feed via someone else's boost. Paged in the same
  # id space as notes (see `@snowflake_epoch_ms`).
  defp home_boosts(account_ids, opts, limit, viewer_id, hidden \\ nil) do
    # A boost carries its boosted note's author into the feed too, so drop
    # boosts of anyone the viewer has muted or blocked — the same authors
    # whose own notes are already hidden — plus anyone on a silenced instance.
    # (A muted *booster* is filtered upstream via `account_ids`; this closes
    # the other door, where someone the viewer follows boosts a muted or
    # silenced account's post.)
    hidden = hidden || Moderation.hidden_author_ids(viewer_id) ++ Moderation.silenced_author_ids()

    # The boosted `Note` is a joined (non-leading) binding here, so the
    # visibility rules — hidden authors, public/unlisted — apply as `where`s
    # on `n` rather than through the pipe form.
    rows =
      newest(Boost, account_ids, limit, opts, fn ids ->
        from(b in Boost,
          join: n in Note,
          on: n.id == b.note_id,
          where: b.id in ^ids,
          where: n.visibility in ^SukhiFedi.Visibility.public_only(),
          order_by: [desc: b.created_at],
          limit: ^limit,
          select: %{boost_id: b.id, created_at: b.created_at, booster_id: b.account_id, note: n}
        )
        # Nobody hidden is the usual case, and `not in []` is then always true:
        # on Datalevin it still turned a ~0.3 s query into ~9 s, so leave it out.
        |> gated(hidden, fn q, ids -> where(q, [_b, n], n.account_id not in ^ids) end)
        |> boost_time_bounds(opts)
        |> Repo.all()
      end)

    boosters = Accounts.map_by_ids(Enum.map(rows, & &1.booster_id))

    rows =
      for row <- rows, a <- List.wrap(boosters[row.booster_id]), do: Map.put(row, :booster, a)

    enriched =
      rows
      |> Enum.map(& &1.note)
      |> Repo.preload([:media, :tags, account: &Accounts.by_ids/1])
      |> SukhiFedi.Notes.with_refs(viewer_id)

    rows
    |> Enum.zip(enriched)
    |> Enum.map(fn {row, note} ->
      %{
        __boost__: true,
        id: boost_cursor(row.created_at, row.boost_id),
        boost_id: row.boost_id,
        created_at: row.created_at,
        account: row.booster,
        note: note
      }
    end)
    |> boost_exact_paging(opts)
  end

  # The newest rows of some authors (`account_id`, by `created_at`), through the store's
  # (account_id, created_at) index: about one seek per author, not a scan of everything they ever
  # wrote. `run` gets the ids of that many candidates and returns the rows that pass the gates
  # (visibility, hidden authors, paging…); if that is fewer than `limit` while the candidates
  # filled the page, there may be more further down, so it asks again for twice as many.
  # `created_at` has second precision, so the bounds taken from a cursor are widened by a second;
  # `run` does the exact comparison on ids.
  defp newest(_schema, [], _limit, _opts, _run), do: []

  defp newest(schema, account_ids, limit, opts, run) do
    place =
      case opts[:max_id] do
        id when is_integer(id) -> %{at: bound(id, 1), id: 9_223_372_036_854_775_807}
        _ -> nil
      end

    floor =
      case opts[:since_id] || opts[:min_id] do
        id when is_integer(id) -> bound(id, -1)
        _ -> nil
      end

    newest(schema, account_ids, limit, run, place, floor, max(limit * 2, 40))
  end

  defp newest(schema, account_ids, limit, run, place, floor, n) do
    places = Repo.highest_in(schema, {:account_id, :created_at}, account_ids, n, after: place)
    rows = run.(Enum.map(places, & &1.id))

    cond do
      length(rows) >= limit -> rows
      length(places) < n -> rows
      floor != nil and DateTime.compare(List.last(places).at, floor) != :gt -> rows
      true -> newest(schema, account_ids, limit, run, place, floor, n * 2)
    end
  end

  defp bound(id, seconds),
    do: id |> Ids.to_datetime() |> DateTime.add(seconds, :second) |> DateTime.truncate(:second)

  # Mint a note-id-compatible cursor for a boost from its timestamp.
  defp boost_cursor(%DateTime{} = created_at, boost_id),
    do: Ids.encode(DateTime.to_unix(created_at, :millisecond), boost_id)

  # DB-side pre-filter: bound `created_at` by the millisecond a cursor encodes
  # (inclusive, since the 16-bit counter tail is resolved exactly in Elixir by
  # `boost_exact_paging`). Cheap and keeps the fetched set to one page.
  defp boost_time_bounds(query, opts) do
    query
    |> maybe_boost_upper(opts[:max_id])
    |> maybe_boost_lower(opts[:since_id] || opts[:min_id])
  end

  defp maybe_boost_upper(q, nil), do: q

  defp maybe_boost_upper(q, max_id) when is_integer(max_id),
    do: where(q, [b], b.created_at <= ^Ids.to_datetime(max_id))

  defp maybe_boost_lower(q, nil), do: q

  defp maybe_boost_lower(q, since_id) when is_integer(since_id),
    do: where(q, [b], b.created_at >= ^Ids.to_datetime(since_id))

  # Exact cursor comparison on the synthesized ids (the DB bound was inclusive).
  defp boost_exact_paging(wrappers, opts) do
    wrappers
    |> filter_cursor(opts[:max_id], fn id, c -> c < id end)
    |> filter_cursor(opts[:since_id] || opts[:min_id], fn id, c -> c > id end)
  end

  defp filter_cursor(wrappers, nil, _cmp), do: wrappers

  defp filter_cursor(wrappers, id, cmp) when is_integer(id),
    do: Enum.filter(wrappers, fn w -> cmp.(id, w.id) end)

  @doc """
  Public timeline: every public-visibility note authored by a local
  account. Remote posts (`accounts.domain IS NOT NULL`) are excluded
  by default; pass `local: false` to include them once the federated
  TL is exposed.

  Opts: `:max_id`, `:since_id`, `:min_id`, `:limit`, `:local`
  (default `true`), `:only_media`.
  """
  @spec public(keyword() | map()) :: [Note.t()]
  def public(opts \\ []) do
    opts = normalize_opts(opts)
    cached_head(:public, opts, :public_timeline, fn -> held(fn -> public_query(opts) end) end)
  end

  defp public_query(opts) do
    local? = Map.get(opts, :local, true)

    # Silenced instances stay off public too, for everyone (anonymous
    # included). The default `local: true` already drops remote authors, so
    # this only bites the federated TL (`local: false`); the rule lives in
    # `Moderation.silenced_author_ids/0` either way.
    silenced = Moderation.silenced_author_ids()

    relational_public(opts, local?, silenced)
  end

  defp relational_public(opts, local?, silenced) do
    Note
    |> where([n], n.visibility == "public")
    |> where([n], n.account_id not in ^silenced)
    |> maybe_local_only(local?)
    |> apply_paging(opts)
    |> maybe_only_media(opts[:only_media])
    |> maybe_hide_sensitive(opts[:hide_sensitive])
    |> Repo.all()
    |> Repo.preload([:media, :tags, account: &Accounts.by_ids/1])
    |> SukhiFedi.Notes.with_refs()
  end

  @doc """
  Bubble (ご近所) timeline: public-visibility *remote* notes from the small
  admin-curated set of trusted instances (`Moderation.bubble_domains/0`).
  Newest first. A subtractive, curated feed — an empty allow-set means an
  empty bubble, never the firehose.

  Reuses the public timeline's filters/paging; just narrows the origin to the
  allowed domains. `viewer_id` (optional) lets a logged-in reader's own
  blocks/mutes drop out via `Moderation.hidden_author_ids/1`, the same
  id-subtraction every feed uses.

  Opts: `:max_id`, `:since_id`, `:min_id`, `:limit`, `:only_media`,
  `:hide_sensitive`, `:viewer_id`.
  """
  @spec bubble(keyword() | map()) :: [Note.t()]
  def bubble(opts \\ []) do
    opts = normalize_opts(opts)
    cached_head(:bubble, opts, :bubble_timeline, fn -> held(fn -> bubble_query(opts) end) end)
  end

  defp bubble_query(opts) do
    viewer_id = Map.get(opts, :viewer_id)

    # The allow-set is the one gate (Moderation.bubble_domains/0). A trusted
    # instance that's also silenced still drops out — silence wins, same set
    # public/home subtract — and a viewer's own blocks/mutes drop out too.
    allowed = Moderation.bubble_domains()
    hidden = Moderation.hidden_author_ids(viewer_id) ++ Moderation.silenced_author_ids()

    # `notes.domain IN allowed` already excludes local notes (NULL domain),
    # so this is the local-notes negation for the bubble: remote-only by
    # construction, no separate `local: false` toggle.
    Note
    |> where([n], n.visibility == "public" and n.domain in ^allowed)
    |> where([n], n.account_id not in ^hidden)
    |> maybe_only_media(opts[:only_media])
    |> maybe_hide_sensitive(opts[:hide_sensitive])
    |> apply_paging(opts)
    |> Repo.all()
    |> Repo.preload([:media, :tags, account: &Accounts.by_ids/1])
    |> SukhiFedi.Notes.with_refs(viewer_id)
  end

  # Local-origin notes carry no `ap_id` (it's synthesized on demand), so a
  # mirrored remote post always has one. Filtering on that is equivalent to
  # joining the author and checking `accounts.domain IS NULL`, but drops the
  # join. `SukhiFedi.Notes.local_notes/1` is the shared origin predicate.
  defp maybe_local_only(query, true), do: SukhiFedi.Notes.local_notes(query)

  defp maybe_local_only(query, _), do: query

  @doc """
  Hashtag timeline: public notes tagged with `hashtag` (lower-cased,
  no leading `#`).

  Opts: `:max_id`, `:since_id`, `:min_id`, `:limit`, `:local` (default true).
  """
  @spec tag(String.t(), keyword() | map()) :: [Note.t()]
  def tag(hashtag, opts \\ []) when is_binary(hashtag) do
    opts = normalize_opts(opts)

    cached_head({:tag, hashtag}, opts, :tag_timeline, fn ->
      held(fn -> tag_query(hashtag, opts) end)
    end)
  end

  defp tag_query(hashtag, opts) do
    local? = Map.get(opts, :local, true)
    name = hashtag |> String.trim_leading("#") |> String.downcase()

    relational_tag(name, opts, local?)
  end

  defp relational_tag(name, opts, local?) do
    base =
      from(n in Note,
        join: nt in NoteTag,
        on: nt.note_id == n.id,
        join: t in Tag,
        on: t.id == nt.tag_id,
        where: t.name == ^name and n.visibility == "public"
      )

    base
    |> maybe_local_only(local?)
    |> maybe_only_media(opts[:only_media])
    |> maybe_hide_sensitive(opts[:hide_sensitive])
    |> apply_paging(opts)
    |> Repo.all()
    |> Repo.preload([:media, :tags, account: &Accounts.by_ids/1])
    |> SukhiFedi.Notes.with_refs()
  end

  # ── one connection, one short cache ─────────────────────────────────────

  # A timeline asks the database ten-odd things in a row (the follow set,
  # hidden authors, the page, then account / media / tags / refs for it).
  # Left alone, each of those checks a connection out of the pool on its own
  # and queues behind every other request's — and Ecto runs the preloads in
  # parallel tasks, each taking another. Under load the pool's queue then
  # drops whichever one is unlucky, and the request dies half-built. Holding
  # one connection for the whole read means one wait, at the door: a request
  # either gets in or fails at once, and its preloads run in sequence on the
  # connection it already has.
  defp held(fun), do: Repo.checkout(fun)

  # Public, tag and bubble feeds read the same for everyone, so the first
  # page (no cursor) is kept a second or two (SukhiFedi.HotCache). Cursor
  # pages are not: they are different per client and rarely repeat.
  defp cached_head(kind, opts, ttl_name, fun) do
    if Enum.any?([:max_id, :since_id, :min_id], &(opts[&1] != nil)) do
      fun.()
    else
      HotCache.fetch({:timeline, kind, opts}, HotCache.ttl(ttl_name), fun)
    end
  end

  # ── paging ───────────────────────────────────────────────────────────────

  defp apply_paging(query, opts) do
    limit =
      opts
      |> Map.get(:limit, @default_limit)
      |> clamp_limit()

    query
    |> maybe_max_id(opts[:max_id])
    |> maybe_since_id(opts[:since_id])
    |> maybe_min_id(opts[:min_id])
    |> order_by([n], desc: n.id)
    |> limit(^limit)
  end

  defp maybe_max_id(q, nil), do: q
  defp maybe_max_id(q, v) when is_integer(v), do: where(q, [n], n.id < ^v)

  defp maybe_since_id(q, nil), do: q
  defp maybe_since_id(q, v) when is_integer(v), do: where(q, [n], n.id > ^v)

  defp maybe_min_id(q, nil), do: q
  defp maybe_min_id(q, v) when is_integer(v), do: where(q, [n], n.id > ^v)

  defp maybe_only_media(q, true),
    do: where(q, [n], fragment("EXISTS (SELECT 1 FROM note_media nm WHERE nm.note_id = ?)", n.id))

  defp maybe_only_media(q, _), do: q

  # センシティブ / CW 付きを隠す。sensitive フラグと cw(spoiler)どちらも無い
  # ものだけ残す。
  defp maybe_hide_sensitive(q, true),
    do: where(q, [n], n.sensitive == false and is_nil(n.cw))

  defp maybe_hide_sensitive(q, _), do: q

  defp clamp_limit(n) when is_integer(n) and n > 0 and n <= @max_limit, do: n
  defp clamp_limit(_), do: @default_limit

  # ── helpers ──────────────────────────────────────────────────────────────

  # `fun` adds an `account not in ids [or …]` clause; with no ids that clause
  # is always true, so skip it rather than ask the store to evaluate it.
  defp gated(query, [], _fun), do: query
  defp gated(query, ids, fun), do: fun.(query, ids)

  defp following_local_account_ids(actor_uri) do
    from(f in Follow,
      where: f.follower_uri == ^actor_uri and f.state == "accepted",
      select: f.followee_id
    )
    |> Repo.all()
  end

  defp local_actor_uri(username) do
    domain = SukhiFedi.Config.domain!()
    "https://#{domain}/users/#{username}"
  end

  defp normalize_opts(opts) when is_list(opts), do: Map.new(opts)
  defp normalize_opts(opts) when is_map(opts), do: opts

  # See the keyword-gate note in home/2. One clause per keyword list the
  # viewer owns (none for nearly everyone): the post passes if its author is
  # not on that list, or its content has the keyword, or it carries the tag
  # the keyword names. Plain Ecto, so it reads the same on either store.
  defp keyword_gate(query, viewer_id) do
    Enum.reduce(Lists.keyword_gates(viewer_id), query, fn {members, keyword}, q ->
      pattern = "%" <> String.downcase(keyword) <> "%"
      tag = keyword |> String.trim_leading("#") |> String.downcase()
      # read first, then `in ^ids`: the store has no subquery in a where
      tagged =
        Repo.all(
          from(nt in NoteTag,
            join: t in Tag,
            on: t.id == nt.tag_id,
            where: t.name == ^tag,
            select: nt.note_id
          )
        )

      where(
        q,
        [n],
        n.account_id not in ^members or is_nil(n.content) or
          like(fragment("lower(?)", n.content), ^pattern) or n.id in ^tagged
      )
    end)
  end
end
