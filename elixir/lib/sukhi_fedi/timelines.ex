# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Timelines do
  @moduledoc """
  Timeline reads for the Mastodon REST surface.

  The door: this reads what the viewer has set up (lists, blocks, mutes) and
  what the operator has (silenced and bubble instances) into id lists, hands
  them to `SukhiFedi.Views.Timelines` for the query, and puts on what a page
  is shown with (author, media, refs; a boost's booster). Notes come back as
  `%Note{}`, boosts as `%{__boost__: true, ...}` wrappers.

  A note and a boost each have a UUIDv7 id, made when it was stored here, so
  both sit in one time-sortable id space: a plain id-desc merge is
  chronological, and `max_id`/`since_id` page across both.
  """

  alias SukhiFedi.{Accounts, HotCache, Lists, Repo}
  alias SukhiFedi.Addons.Moderation
  alias SukhiFedi.Notes.{Parts, Read}
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.Note
  alias SukhiFedi.Views.Timelines, as: Query

  @default_limit 20
  @max_limit 40

  @doc """
  Home timeline: notes from accounts the viewer follows (state=accepted),
  plus the viewer's own notes, interleaved with boosts (reblogs) by those
  same accounts. Newest first. Mastodon pagination opts.

  `:exclude_self` drops the viewer's own notes and boosts — for a surface
  that means "what my friends said" rather than "everything I can see".
  """
  @spec home(Account.t(), keyword() | map()) :: [Note.t() | map()]
  def home(%Account{} = account, opts \\ []),
    do: held(fn -> home_query(account, opts) end)

  defp home_query(%Account{id: id, username: username}, opts) do
    opts = normalize_opts(opts)

    # Members of an *exclusive* circle are followed (so their posts arrive)
    # but kept out of home — you read them in the circle's own feed. One
    # exception: their *replies to a post on this server* (in_reply_to points
    # back here, ≈ to you) still surface, so a circle member talking to you is
    # never silently dropped from home. Boosts have no reply notion, so circle
    # members stay fully quiet there.
    #
    # Per-list home gate: members of a (non-exclusive) *gated* list have their
    # posts narrowed in home — a post must pass every condition of every list
    # that holds the author (only_media, hide_sensitive, hide_boosts,
    # hide_replies, replies_to_me, and a keyword). Everyone else is untouched.
    # (Global opts[:*] filters from the timeline dropdown still apply on top.)
    #
    # Accounts the viewer has blocked or muted drop out of their own home
    # feed (and its boosts). Accounts on a `:silence`-severity instance drop
    # out of *everyone's* feed (operator policy, not per-viewer).
    #
    # `:exclude_self` ── 自分の投稿を、自分の読む面から外す。
    #
    # Mastodon の home が自分を抱えているのは、他に置き場が無かった
    # 名残りでもある(出した確認・会話の文脈・振り返り)。natadeco では
    # それぞれに家がある ── 出したことは板で見え、会話の文脈は返信が
    # 親を一段抱えるので読め、振り返りはプロフィール、反応が来たかは
    # 通知。残るのは「反応の付かない自分の投稿を、自分で何度も見る」
    # ことだけなので、外せるようにしておく。
    query_opts =
      Map.merge(opts, %{
        limit: clamp_limit(opts[:limit]),
        hidden: Moderation.hidden_author_ids(id) ++ Moderation.silenced_author_ids(),
        excluded: Lists.excluded_account_ids(id),
        gates: Lists.home_filter_members(id),
        keywords: Lists.keyword_gates(id),
        reply_here: "https://#{SukhiFedi.Config.domain!()}/%"
      })

    id
    |> Query.home(local_actor_uri(username), query_opts)
    |> shown(id)
  end

  @doc """
  Boosts made by a single account, wrapped as reblog rows for that
  account's profile timeline. Same visibility/cursor/paging rules as the
  home feed, so a profile and the home feed agree on what a boost looks
  like and how it pages.
  """
  @spec account_boosts(String.t(), map(), integer(), String.t() | nil) :: [map()]
  def account_boosts(account_id, opts, limit, viewer_id) do
    # A boost carries its boosted note's author into the feed too, so drop
    # boosts of anyone the viewer has muted or blocked, plus anyone on a
    # silenced instance.
    hidden = Moderation.hidden_author_ids(viewer_id) ++ Moderation.silenced_author_ids()

    [account_id]
    |> Query.boosts(limit, normalize_opts(opts), hidden)
    |> shown(viewer_id)
  end

  @doc """
  Public timeline: every public-visibility note authored by a local
  account. Remote posts are excluded by default; pass `local: false` to
  include them (the federated TL).

  Opts: `:max_id`, `:since_id`, `:min_id`, `:limit`, `:local`
  (default `true`), `:only_media`, `:hide_sensitive`.
  """
  @spec public(keyword() | map()) :: [Note.t()]
  def public(opts \\ []) do
    opts = normalize_opts(opts)

    cached_head(:public, opts, :public_timeline, fn ->
      # Silenced instances stay off public too, for everyone (anonymous
      # included). The default `local: true` already drops remote authors, so
      # this only bites the federated TL (`local: false`).
      held(fn ->
        opts
        |> Map.merge(%{limit: clamp_limit(opts[:limit]), hidden: Moderation.silenced_author_ids()})
        |> local_authors()
        |> Query.public()
        |> shown(nil)
      end)
    end)
  end

  @doc """
  Bubble (ご近所) timeline: public-visibility *remote* notes from the small
  admin-curated set of trusted instances (`Moderation.bubble_domains/0`).
  Newest first. A subtractive, curated feed — an empty allow-set means an
  empty bubble, never the firehose.

  `viewer_id` (optional) lets a logged-in reader's own blocks/mutes drop
  out via `Moderation.hidden_author_ids/1`, the same id-subtraction every
  feed uses. A trusted instance that's also silenced still drops out —
  silence wins.

  Opts: `:max_id`, `:since_id`, `:min_id`, `:limit`, `:only_media`,
  `:hide_sensitive`, `:viewer_id`.
  """
  @spec bubble(keyword() | map()) :: [Note.t()]
  def bubble(opts \\ []) do
    opts = normalize_opts(opts)

    cached_head(:bubble, opts, :bubble_timeline, fn ->
      held(fn ->
        viewer_id = Map.get(opts, :viewer_id)
        hidden = Moderation.hidden_author_ids(viewer_id) ++ Moderation.silenced_author_ids()

        Query.bubble(
          Moderation.bubble_domains(),
          Map.merge(opts, %{limit: clamp_limit(opts[:limit]), hidden: hidden})
        )
        |> shown(viewer_id)
      end)
    end)
  end

  @doc """
  Hashtag timeline: public notes tagged with `hashtag` (lower-cased,
  no leading `#`).

  Opts: `:max_id`, `:since_id`, `:min_id`, `:limit`, `:local` (default true).
  """
  @spec tag(String.t(), keyword() | map()) :: [Note.t()]
  def tag(hashtag, opts \\ []) when is_binary(hashtag) do
    opts = normalize_opts(opts)

    cached_head({:tag, hashtag}, opts, :tag_timeline, fn ->
      held(fn ->
        hashtag
        |> Query.tag(Map.put(opts, :limit, clamp_limit(opts[:limit])))
        |> shown(nil)
      end)
    end)
  end

  # ── what a page is shown with ──────────────────────────────────────────

  # Notes, and boosts (`%{id, booster_id, published_at, note}`), in their
  # order. Every note on the page, boosted or not, is read with its parts
  # and refs in one batch; a boost whose booster is gone drops out.
  defp shown(rows, viewer_id) do
    notes =
      rows
      |> Enum.map(fn
        %Note{} = n -> n
        %{note: n} -> n
      end)
      |> Parts.load()
      |> Read.with_refs(viewer_id)

    boosters =
      rows
      |> Enum.flat_map(fn
        %Note{} -> []
        %{booster_id: b} -> [b]
      end)
      |> Accounts.map_by_ids()

    rows
    |> Enum.zip(notes)
    |> Enum.flat_map(fn
      {%Note{}, note} ->
        [note]

      {boost, note} ->
        for a <- List.wrap(boosters[boost.booster_id]) do
          %{
            __boost__: true,
            id: boost.id,
            boost_id: boost.id,
            published_at: boost.published_at,
            account: a,
            note: note
          }
        end
    end)
  end

  # ── one connection, one short cache ─────────────────────────────────────

  # A timeline asks the database ten-odd things in a row (the follow set,
  # hidden authors, the page, then account / media / refs for it). Left
  # alone, each of those checks a connection out of the pool on its own and
  # queues behind every other request's. Under load the pool's queue then
  # drops whichever one is unlucky, and the request dies half-built. Holding
  # one connection for the whole read means one wait, at the door: a request
  # either gets in or fails at once.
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

  # ── helpers ──────────────────────────────────────────────────────────────

  defp local_authors(%{local: false} = opts), do: opts

  defp local_authors(opts),
    do: Map.put(opts, :authors, SukhiFedi.Accounts.local_account_ids())

  defp clamp_limit(n) when is_integer(n) and n > 0 and n <= @max_limit, do: n
  defp clamp_limit(_), do: @default_limit

  defp local_actor_uri(username), do: "https://#{SukhiFedi.Config.domain!()}/users/#{username}"

  defp normalize_opts(opts) when is_list(opts), do: Map.new(opts)
  defp normalize_opts(opts) when is_map(opts), do: opts
end
