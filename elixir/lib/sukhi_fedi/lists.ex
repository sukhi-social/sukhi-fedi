# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Lists do
  @moduledoc """
  Lists / circles context.

  Lists are private to the owner: every read / write is scoped to a
  `viewer` account id. Membership is **independent of following** — a
  list is a roster (a "circle"), not a subscription, so any existing
  account can be added regardless of follow state. Following is a
  separate, explicit action; this module never touches `follows`
  (adding nor removing a member changes who you follow).

  An *exclusive* list's members are kept out of the owner's home
  timeline (see `excluded_account_ids/1` + `Timelines.home/2`); they
  surface only in the list's own feed. That is how you follow someone
  for the circle without their posts crowding home.

  All write helpers return either `{:ok, ...}` or `{:error,
  :not_found}`. `:not_found` covers both "no such list" and "list
  belongs to someone else" so we don't leak existence.
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  alias SukhiFedi.Views.ListMember
  import Ecto.Query

  alias SukhiFedi.{Accounts, AccountRepo, Repo}
  alias SukhiFedi.Notes.Parts
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.{List, Note}

  # ── lists CRUD ──────────────────────────────────────────────────────────

  @spec list_for(String.t()) :: [List.t()]
  def list_for(viewer_id) when is_uuid(viewer_id) do
    Repo.all(from l in List, where: l.account_id == ^viewer_id, order_by: [asc: l.id])
  end

  @spec get(String.t(), String.t()) :: {:ok, List.t()} | {:error, :not_found}
  def get(viewer_id, id) do
    # `held/1`: hosigraph refuses an id no record ever had in a condition that has others (here,
    # the owner too).
    case SukhiFedi.Views.Ids.held(id) do
      nil ->
        {:error, :not_found}

      n ->
        case Repo.get_by(List, id: n, account_id: viewer_id) do
          nil -> {:error, :not_found}
          %List{} = l -> {:ok, l}
        end
    end
  end

  @spec create(String.t(), map()) :: {:ok, List.t()} | {:error, Ecto.Changeset.t()}
  def create(viewer_id, attrs) when is_uuid(viewer_id) do
    attrs =
      attrs
      |> Map.new(fn {k, v} -> {to_string(k), v} end)
      |> Map.put("account_id", viewer_id)

    %List{}
    |> List.changeset(attrs)
    |> Repo.insert()
  end

  @spec update(String.t(), String.t(), map()) ::
          {:ok, List.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def update(viewer_id, id, attrs) do
    with {:ok, list} <- get(viewer_id, id) do
      list
      |> List.changeset(stringify(attrs))
      |> Repo.update()
    end
  end

  @spec delete(String.t(), String.t()) ::
          {:ok, List.t()} | {:error, :not_found}
  def delete(viewer_id, id) do
    with {:ok, list} <- get(viewer_id, id) do
      Repo.delete(list)
    end
  end

  # ── membership ──────────────────────────────────────────────────────────

  # What a circle's roster shows of each member.
  @member_fields ~w(id username display_name summary domain actor_uri avatar_url
                    banner_url avatar_decorations is_admin roles)a

  @spec list_accounts(String.t(), String.t()) ::
          {:ok, [map()]} | {:error, :not_found}
  def list_accounts(viewer_id, id) do
    with {:ok, %List{id: lid}} <- get(viewer_id, id) do
      ids =
        Repo.all(
          from la in ListMember, where: la.list_id == ^lid, select: la.account_id
        )

      accounts = Accounts.map_by_ids(ids)
      rows =
        for id <- ids, Map.has_key?(accounts, id), do: Map.take(accounts[id], @member_fields)

      {:ok, rows}
    end
  end

  @doc """
  Add members to a circle. Membership is independent of following:
  any *existing* account may be added (a circle is a roster, not a
  subscription). Ids with no matching account are skipped — they'd
  violate the `list_accounts.account_id` FK otherwise. This never
  follows anyone; following stays a separate, explicit action.
  """
  @spec add_accounts(String.t(), String.t(), [String.t()]) ::
          :ok | {:error, :not_found}
  def add_accounts(viewer_id, id, account_ids) do
    with {:ok, %List{} = list} <- get(viewer_id, id) do
      ids = Enum.map(account_ids, &SukhiFedi.Coercion.parse_uuid/1) |> Enum.reject(&is_nil/1)
      existing = AccountRepo.all(from a in Account, where: a.id in ^ids, select: a.id)

      add_missing(list, Enum.uniq(existing), members_of(list))
    end
  end

  @doc false
  # `members` is who the list had when it was read. A request that wrote meanwhile makes it
  # stale, and the batch then meets its member: look again, once, and write what is still missing.
  def add_missing(%List{} = list, account_ids, members, retried? \\ false) do
    # One batch through the changesets (an insert_all would leave the rows without their time).
    case for(aid <- account_ids, not MapSet.member?(members, aid),
           do: {:insert, {aid, ListMember.for_list(list, aid)}}) do
      [] ->
        :ok

      steps ->
        case Repo.write_batch(steps) do
          {:ok, _} -> :ok
          {:error, _, _} when not retried? -> add_missing(list, account_ids, members_of(list), true)
          {:error, step, what} -> raise "list member #{inspect(step)} failed: #{inspect(what)}"
        end
    end
  end

  defp members_of(%List{id: lid}) do
    Repo.all(from m in ListMember, where: m.list_id == ^lid, select: m.account_id)
    |> MapSet.new()
  end

  @spec remove_accounts(String.t(), String.t(), [String.t()]) ::
          :ok | {:error, :not_found}
  def remove_accounts(viewer_id, id, account_ids) do
    with {:ok, %List{id: lid}} <- get(viewer_id, id) do
      ids = Enum.map(account_ids, &SukhiFedi.Coercion.parse_uuid/1) |> Enum.reject(&is_nil/1)

      Repo.delete_all(
        from la in ListMember,
          where: la.list_id == ^lid and la.account_id in ^ids
      )

      :ok
    end
  end

  # ── timeline ────────────────────────────────────────────────────────────

  @doc """
  List timeline: newest-first notes from list members (public,
  unlisted, followers). Same paging shape as the home timeline.
  """
  @spec timeline(String.t(), String.t(), keyword() | map()) ::
          {:ok, [Note.t()]} | {:error, :not_found}
  def timeline(viewer_id, id, opts \\ []) do
    with {:ok, %List{id: lid}} <- get(viewer_id, id) do
      opts = if is_map(opts), do: opts, else: Map.new(opts)
      limit = clamp(opts[:limit])

      relational_timeline(lid, opts, limit)
    end
  end

  defp relational_timeline(lid, opts, limit) do
    base =
      from n in Note,
        join: la in ListMember,
        on: la.account_id == n.account_id,
        where: la.list_id == ^lid and n.visibility in ^SukhiFedi.Visibility.not_direct(),
        # shells (`SukhiFedi.RemoteRetention`) have no body to list, as in `Views.Timelines`
        where: is_nil(n.hollowed_at)

    results =
      base
      |> maybe_only_media(opts[:only_media])
      |> maybe_hide_sensitive(opts[:hide_sensitive])
      |> maybe_max_id(opts[:max_id])
      |> maybe_since_id(opts[:since_id])
      |> maybe_min_id(opts[:min_id])
      |> order_by([n], desc: n.id)
      |> limit(^limit)
      |> Repo.all()
      |> Parts.load()

    {:ok, results}
  end

  @doc """
  Account ids whose posts are kept out of the owner's home timeline:
  members of any *exclusive* circle the viewer owns. The viewer's own
  id is never included, so home can subtract this set freely. See
  `Timelines.home/2`.
  """
  @spec excluded_account_ids(String.t()) :: [integer()]
  def excluded_account_ids(viewer_id) when is_uuid(viewer_id) do
    Repo.all(
      from la in ListMember,
        join: l in List,
        on: l.id == la.list_id,
        where: l.account_id == ^viewer_id and l.exclusive == true,
        where: la.account_id != ^viewer_id,
        select: la.account_id,
        distinct: true
    )
  end

  @doc """
  Members whose home-timeline posts should be *filtered*, grouped by the
  gate condition their list carries. Only *non-exclusive* lists contribute
  (exclusive ones drop members from home outright). The keyword gate is
  applied directly in SQL by `Timelines.home/2` (it varies per list), so it
  isn't returned here. Used by `Timelines.home/2`.
  """
  @spec home_filter_members(String.t()) :: %{
          only_media: [integer()],
          hide_boosts: [integer()],
          hide_sensitive: [integer()],
          hide_replies: [integer()],
          replies_to_me: [integer()]
        }
  def home_filter_members(viewer_id) when is_uuid(viewer_id) do
    rows =
      Repo.all(
        from la in ListMember,
          join: l in List,
          on: l.id == la.list_id,
          where:
            l.account_id == ^viewer_id and l.exclusive == false and
              (l.filter_only_media or l.filter_hide_boosts or l.filter_hide_sensitive or
                 l.filter_replies != "all"),
          select:
            {la.account_id, l.filter_only_media, l.filter_hide_boosts, l.filter_hide_sensitive,
             l.filter_replies}
      )

    %{
      only_media: for({id, true, _, _, _} <- rows, do: id) |> Enum.uniq(),
      hide_boosts: for({id, _, true, _, _} <- rows, do: id) |> Enum.uniq(),
      hide_sensitive: for({id, _, _, true, _} <- rows, do: id) |> Enum.uniq(),
      hide_replies: for({id, _, _, _, "hide"} <- rows, do: id) |> Enum.uniq(),
      replies_to_me: for({id, _, _, _, "to_me"} <- rows, do: id) |> Enum.uniq()
    }
  end

  @doc """
  The viewer's keyword gates: for each non-exclusive list that carries a
  keyword filter, `{member_account_ids, keyword}`. Home narrows those members'
  posts to ones that match. Most viewers have none, and then the result is `[]`.
  """
  @spec keyword_gates(String.t()) :: [{[integer()], String.t()}]
  def keyword_gates(viewer_id) when is_uuid(viewer_id) do
    lists =
      Repo.all(
        from l in List,
          where:
            l.account_id == ^viewer_id and l.exclusive == false and
              not is_nil(l.filter_keyword) and l.filter_keyword != "",
          select: {l.id, l.filter_keyword}
      )

    members =
      case lists do
        [] ->
          %{}

        _ ->
          Repo.all(
            from la in ListMember,
              where: la.list_id in ^Enum.map(lists, &elem(&1, 0)),
              select: {la.list_id, la.account_id}
          )
          |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      end

    for {id, keyword} <- lists, ids = Map.get(members, id, []), ids != [], do: {ids, keyword}
  end

  # ── helpers ─────────────────────────────────────────────────────────────

  defp stringify(attrs) when is_map(attrs) do
    Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
  end

  defp clamp(n) when is_integer(n) and n > 0 and n <= 40, do: n
  defp clamp(_), do: 20

  # 表示フィルタ(timelines.ex と同じ判定)。メディア付きだけ / sensitive・CW を隠す。
  defp maybe_only_media(q, true), do: where(q, [n], not is_nil(n.media_ids))

  defp maybe_only_media(q, _), do: q

  defp maybe_hide_sensitive(q, true),
    do: where(q, [n], n.sensitive == false and is_nil(n.cw))

  defp maybe_hide_sensitive(q, _), do: q

  # A cursor is a note id (a UUIDv7, so id order is time order), read in one place.
  defp maybe_max_id(q, v), do: SukhiFedi.Views.Ids.after_cursor(q, :lt, v)
  defp maybe_since_id(q, v), do: SukhiFedi.Views.Ids.after_cursor(q, :gt, v)
  defp maybe_min_id(q, v), do: SukhiFedi.Views.Ids.after_cursor(q, :gt, v)
end
