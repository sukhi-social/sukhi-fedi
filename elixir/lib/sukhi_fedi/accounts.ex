# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Accounts do
  @moduledoc """
  Account context. Reachable from the api plugin node via
  `SukhiApi.GatewayRpc.call(SukhiFedi.Accounts, :fun, [args])`.
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  import Ecto.Query

  alias Ecto.Multi
  alias SukhiFedi.{HotCache, Names, Outbox, AccountRepo, Repo}
  alias SukhiFedi.Schema.{Account, Session}
  alias SukhiFedi.Views.{Follow, Note}

  # ── origin ────────────────────────────────────────────────────────────────

  @doc """
  Compose an origin filter onto an `Account` query — the one place that
  spells "which side a row came from", so the remote wipe/rebuild tooling
  and any caller scoping by origin share it instead of re-spelling the
  predicate. `local` ⇔ `domain IS NULL` (see `by_local_username/1` for why
  `is_nil/1` and not `domain: nil`). Remote rows are mirrored from upstream
  and reconstructible from the inbound archive; local rows are the source
  of truth and can't be re-fetched.
  """
  @spec local_accounts(Ecto.Queryable.t()) :: Ecto.Query.t()
  def local_accounts(query \\ Account), do: from(a in query, where: is_nil(a.domain))

  @doc "The ids of `local_accounts/1`: what the store's notes of this server are found by."
  @spec local_account_ids() :: [String.t()]
  def local_account_ids, do: AccountRepo.all(from(a in local_accounts(), select: a.id))

  @doc """
  The local accounts that are people: a board's Group actor (`{slug}-deco`) is a local row too,
  but it is not someone who signed up, so counts and the admin's list of users leave it out.
  """
  @spec local_people(Ecto.Queryable.t()) :: Ecto.Query.t()
  def local_people(query \\ Account) do
    from(a in local_accounts(query), where: is_nil(a.actor_type) or a.actor_type != "Group")
  end

  @spec remote_accounts(Ecto.Queryable.t()) :: Ecto.Query.t()
  def remote_accounts(query \\ Account), do: from(a in query, where: not is_nil(a.domain))

  # ── one account, by the key it is known by ────────────────────────────────

  # Every read of one account by id, actor URI, handle or monitored domain
  # goes through these. What each returns is what the `Repo` call it stands
  # for returned: `nil` for none, a struct for one, a raise where the bang
  # says so.

  @doc "The account with this id, or `nil`."
  @spec get(integer() | binary()) :: Account.t() | nil
  def get(id), do: AccountRepo.get(Account, id)

  @doc "As `get/1`; raises `Ecto.NoResultsError` when there is none."
  @spec get!(integer() | binary()) :: Account.t()
  def get!(id), do: AccountRepo.get!(Account, id)

  @doc "The account whose `actor_uri` this is (a remote's stored one), or `nil`."
  @spec by_actor_uri(String.t()) :: Account.t() | nil
  def by_actor_uri(actor_uri), do: AccountRepo.get_by(Account, actor_uri: actor_uri)

  @doc "The remote account `username` at `domain`, or `nil`."
  @spec by_handle(String.t(), String.t()) :: Account.t() | nil
  def by_handle(username, domain), do: AccountRepo.get_by(Account, username: username, domain: domain)

  @doc "The monitor actor of this instance `domain`, or `nil`."
  @spec by_monitored_domain(String.t()) :: Account.t() | nil
  def by_monitored_domain(domain), do: AccountRepo.get_by(Account, monitored_domain: domain)

  # ── many accounts ─────────────────────────────────────────────────────────

  # Other tables name accounts by id or actor URI. Read their rows first, then
  # ask here once for the whole batch: nothing joins into `accounts`, which is
  # moving to a database of its own. `by_ids/1` is also the preload function
  # for every association that points at an account.

  @doc "The accounts with these ids, in no particular order. An id with no row is absent."
  @spec by_ids([integer()]) :: [Account.t()]
  def by_ids([]), do: []
  def by_ids(ids), do: AccountRepo.all(from(a in Account, where: a.id in ^ids))

  @doc "`by_ids/1`, keyed by id."
  @spec map_by_ids([integer()]) :: %{integer() => Account.t()}
  def map_by_ids(ids), do: ids |> Enum.uniq() |> by_ids() |> Map.new(&{&1.id, &1})

  @doc "The accounts whose `actor_uri` is one of these, keyed by it."
  @spec map_by_actor_uris([String.t()]) :: %{String.t() => Account.t()}
  def map_by_actor_uris([]), do: %{}

  def map_by_actor_uris(uris) do
    from(a in Account, where: a.actor_uri in ^uris)
    |> AccountRepo.all()
    |> Map.new(&{&1.actor_uri, &1})
  end

  # ── reads ─────────────────────────────────────────────────────────────────

  def get_account_by_username(username), do: by_local_username(username)

  @doc """
  Look up an account by username, restricted to local rows (`domain IS NULL`).

  Used everywhere a caller specifically wants the local user. Stays
  out of `Repo.get_by/2` because Ecto 3.12+ refuses `domain: nil` in
  keyword filters — it warns about the silent-always-false trap of
  `WHERE domain = NULL`. We spell `is_nil/1` here once and let every
  call site reach for this helper instead of repeating the query.
  """
  @spec by_local_username(String.t() | nil) :: Account.t() | nil
  def by_local_username(nil), do: nil

  def by_local_username(username) when is_binary(username) do
    AccountRepo.one(
      from(a in Account,
        where: a.username == ^username and is_nil(a.domain) and is_nil(a.deleted_at),
        limit: 1
      )
    )
  end

  @doc "The live local accounts with one of these usernames, in one read."
  @spec by_local_usernames([String.t()]) :: [Account.t()]
  def by_local_usernames([]), do: []

  def by_local_usernames(usernames) do
    AccountRepo.all(
      from(a in Account,
        where: a.username in ^usernames and is_nil(a.domain) and is_nil(a.deleted_at)
      )
    )
  end

  @doc """
  Whether `username` belonged to a local account its owner closed. The actor
  endpoint answers those with `410 Gone` instead of `404`, which is what a
  remote server needs to accept the actor `Delete` it is verifying.
  """
  @spec closed_local_username?(String.t() | nil) :: boolean()
  def closed_local_username?(username) when is_binary(username) do
    AccountRepo.exists?(
      from(a in Account,
        where: a.username == ^username and is_nil(a.domain) and not is_nil(a.deleted_at)
      )
    )
  end

  def closed_local_username?(_), do: false

  @doc """
  The id of the local account its owner closed under `username`, or `nil`. Its name stays taken,
  so there is at most one.
  """
  @spec closed_local_id(String.t() | nil) :: Ecto.UUID.t() | nil
  def closed_local_id(username) when is_binary(username) do
    AccountRepo.one(
      from(a in Account,
        where: a.username == ^username and is_nil(a.domain) and not is_nil(a.deleted_at),
        select: a.id,
        limit: 1
      )
    )
  end

  def closed_local_id(_), do: nil

  @doc """
  An HTTP-signature identity for signing outbound fetches against
  Mastodon Secure Mode / Misskey auth-fetch-required peers. Returns the
  oldest local account that holds a keypair, or `nil` when none do — in
  which case fetches go out unauthenticated, the same reach as before.

  Any local actor's signature satisfies an auth-fetch check; a
  dedicated instance actor (which wouldn't leak a username) is left
  for later.
  """
  @spec signing_identity() ::
          %{keyId: String.t(), privateJwk: map(), publicJwk: map() | nil} | nil
  def signing_identity do
    query =
      from(a in Account,
        where: is_nil(a.domain) and not is_nil(a.private_key_jwk),
        order_by: [asc: a.id],
        limit: 1
      )

    SukhiFedi.Keys.identity(AccountRepo.one(query), SukhiFedi.Config.domain!())
  end

  @doc """
  The person this server names as its contact (Mastodon's `contact_account`
  in `/api/v1,v2/instance`), with the counts the account view wants, or `nil`.

  `INSTANCE_CONTACT` picks a local username; unset, it is the oldest local
  admin that is still here. The instance document is read by every client
  at startup, so the answer is kept for a minute (`HotCache`) — one lookup
  per minute, not one per client. This is the one place that decides who
  the contact is; the API only renders it.
  """
  @spec site_contact() :: %{account: Account.t(), counts: map()} | nil
  def site_contact do
    HotCache.fetch(:site_contact, HotCache.ttl(:site_contact), fn ->
      case find_site_contact() do
        %Account{} = a -> %{account: a, counts: counts_for(a.id)}
        nil -> nil
      end
    end)
  end

  defp find_site_contact do
    case SukhiFedi.Config.instance_contact() do
      nil -> oldest_admin()
      username -> by_local_username(username) || oldest_admin()
    end
  end

  defp oldest_admin do
    AccountRepo.one(
      from(a in local_accounts(),
        where: a.is_admin == true and is_nil(a.deleted_at),
        order_by: [asc: a.id],
        limit: 1
      )
    )
  end

  @doc """
  Fetch by id. Returns `{:ok, account}` or `{:error, :not_found}`.
  """
  @spec get_account(binary()) :: {:ok, Account.t()} | {:error, :not_found}
  def get_account(id) do
    id =
      case SukhiShared.Uuid.cast(id) do
        {:ok, id} -> id
        :error -> nil
      end

    case id && get(id) do
      nil -> {:error, :not_found}
      %Account{} = a -> {:ok, a}
    end
  end

  @doc """
  Resolve a Mastodon-style `acct:` lookup.

  Default: local-only DB read. Pass `resolve: true` to fan out via
  WebFinger + ActorFetcher and upsert a remote shadow Account on miss
  (Mastodon's `?resolve=true` behaviour).
  """
  @spec lookup_by_acct(String.t(), keyword()) ::
          {:ok, Account.t()} | {:error, :not_found | term()}
  def lookup_by_acct(acct, opts \\ []) when is_binary(acct) do
    bare = String.trim_leading(acct, "@")
    local_domain = SukhiFedi.Config.domain!()
    resolve? = Keyword.get(opts, :resolve, false)

    case String.split(bare, "@", parts: 2) do
      [username] ->
        local_lookup(username)

      [username, host] when host == local_domain ->
        local_lookup(username)

      [username, host] ->
        case by_handle(username, host) do
          %Account{} = a -> {:ok, a}
          nil when resolve? -> resolve_remote(bare)
          nil -> {:error, :not_found}
        end
    end
  end

  defp local_lookup(username) do
    case get_account_by_username(username) do
      nil -> {:error, :not_found}
      a -> {:ok, a}
    end
  end

  defp resolve_remote(handle) do
    alias SukhiFedi.Federation.{ActorFetcher, RemoteAccounts, WebFinger}

    with {:ok, self_url} <- WebFinger.resolve_self(handle),
         {:ok, actor_json} <- ActorFetcher.fetch(self_url),
         {:ok, %Account{} = a} <- RemoteAccounts.upsert_from_actor_json(actor_json, self_url) do
      {:ok, a}
    else
      {:error, _} = e -> e
      _ -> {:error, :resolve_failed}
    end
  end

  @doc """
  Resolve a session cookie value to its bound `Account`. Returns the
  account, or `nil` if the token is unknown / expired.

  Used by the OAuth `/oauth/authorize` capability to confirm that the
  browser has an authenticated session before minting an authorization
  code on the user's behalf.
  """
  def get_account_by_session_token(token) when is_binary(token) and token != "" do
    h = :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    case AccountRepo.get_by(Session, token_hash: h) do
      nil ->
        nil

      %Session{expires_at: exp} = s ->
        if DateTime.compare(exp, now) == :gt do
          get(s.account_id)
        else
          nil
        end
    end
  end

  def get_account_by_session_token(_), do: nil

  # ── counts ───────────────────────────────────────────────────────────────

  @doc """
  Return the three Mastodon profile counters in a single roundtrip.

  The numbers don't need to be perfectly fresh on every profile view,
  so `HotCache` keeps them for 60 s to absorb refresh storms when a
  user is featured/linked. Cache misses fall through to a single
  `SELECT count` per dimension. Acceptable at MVP scale; revisit when a
  Counters table or trigger-maintained aggregate becomes worth the
  complexity.
  """
  @spec counts_for(String.t()) :: %{
          followers: integer(),
          following: integer(),
          statuses: integer()
        }
  def counts_for(account_id) when is_uuid(account_id) do
    HotCache.fetch({:counts, account_id}, HotCache.ttl(:account_counts), fn ->
        actor_uri = local_actor_uri(account_id)

        followers =
          Repo.aggregate(
            from(f in Follow, where: f.followee_id == ^account_id and f.state == "accepted"),
            :count,
            :id
          )

        following =
          if actor_uri do
            Repo.aggregate(
              from(f in Follow, where: f.follower_uri == ^actor_uri and f.state == "accepted"),
              :count,
              :id
            )
          else
            0
          end

        # **DM は数えない。** プロフィールの数は誰でも見られるので、ここに
        # direct を足すと「この人が何通 DM を送ったか」が外から数えられる。
        # 中身は見えなくても、増えかたは見えてしまう。
        #
        # 実際そうなっていた ── 一晩 DM をしていたら、公開のプロフィールが
        # 241 になった。手紙の枚数を、玄関に貼っていたようなもの。
        #
        # ほかは残す。フォロワー限定は「見える人には見える投稿」なので、
        # 投稿ではある。ここは timelines / lists / self_cleanup が既に
        # 使っている切りかたと同じ ── 数えるところだけが揃っていなかった。
        statuses =
          Repo.aggregate(
            from(n in Note,
              where: n.account_id == ^account_id and n.visibility in ^SukhiFedi.Visibility.not_direct()
            ),
            :count,
            :id
          )

        %{followers: followers, following: following, statuses: statuses}
    end)
  end

  # ── update_credentials ───────────────────────────────────────────────────

  @doc """
  Update profile fields (display_name, summary/note, avatar/header,
  bot, locked). Emits `sns.outbox.actor.updated` so federated peers
  can refresh their cached actor JSON.
  """
  @spec update_credentials(Account.t() | integer(), map()) ::
          {:ok, Account.t()} | {:error, :not_found | {:validation, map()}}
  def update_credentials(%Account{} = account, attrs) do
    do_update(account, attrs)
  end

  def update_credentials(account_id, attrs) when is_uuid(account_id) do
    case get(account_id) do
      nil -> {:error, :not_found}
      a -> do_update(a, attrs)
    end
  end

  # How the person likes their notifications paced, how their own timeline
  # looks, and how they like posts translated is theirs alone: it never shows on
  # the actor, so changing only these must not send peers an Update.
  @pace_keys [
    :notification_hold_minutes,
    :notification_grouping,
    :home_filter,
    :boost_hide_name,
    :translate_reads,
    :translate_learns,
    :translate_engine,
    :translate_auto,
    :translate_deepl_key,
    :translate_deepl_key_hint,
    :translate_deepl_key_input,
    :translate_deepl_key_clear
  ]

  defp do_update(%Account{} = account, attrs) do
    cs = account |> Account.changeset_credentials(attrs) |> put_emojis()

    if cs.valid? and Map.keys(cs.changes) -- @pace_keys == [] do
      case AccountRepo.update(cs) do
        {:ok, a} -> {:ok, a}
        {:error, %Ecto.Changeset{} = cs} -> {:error, {:validation, SukhiFedi.Changeset.errors(cs)}}
      end
    else
      do_update_profile(cs)
    end
  end

  defp do_update_profile(cs) do
    Multi.new()
    |> Multi.update(:account, cs)
    |> Outbox.enqueue_multi(
      :outbox_event,
      "sns.outbox.actor.updated",
      "account",
      & &1.account.id,
      fn %{account: a} -> %{account_id: a.id, username: a.username} end
    )
    |> AccountRepo.transaction()
    |> case do
      {:ok, %{account: a}} ->
        # a bot is the name record's kind
        if Map.has_key?(cs.changes, :is_bot), do: {:ok, _} = Names.ensure(a)
        HotCache.forget({:counts, a.id})
        {:ok, a}

      {:error, :account, %Ecto.Changeset{} = cs, _} ->
        {:error, {:validation, SukhiFedi.Changeset.errors(cs)}}

      {:error, _step, reason, _} ->
        {:error, reason}
    end
  end

  # The custom emoji the profile wears — name, bio and field rows — resolved
  # once on write and stored, so the view and the federated actor just echo
  # the list (same as `notes.emojis`). Only when one of those texts changed;
  # a avatar-only edit leaves the stored list alone.
  defp put_emojis(cs) do
    if Enum.any?([:display_name, :summary, :summary_source, :fields], &Map.has_key?(cs.changes, &1)) do
      field_text =
        cs
        |> Ecto.Changeset.get_field(:fields)
        |> Enum.map(fn row -> "#{row["name"]} #{row["value"]}" end)

      text =
        [Ecto.Changeset.get_field(cs, :display_name), Ecto.Changeset.get_field(cs, :summary_source) | field_text]
        |> Enum.join(" ")

      Ecto.Changeset.put_change(cs, :emojis, SukhiFedi.CustomEmojis.extract_from_text(text))
    else
      cs
    end
  end

  @doc """
  Publishes a bare `sns.outbox.actor.updated` event for a local account
  without changing any profile fields. Use this to nudge remote servers
  that have a stale cached copy of our actor JSON — they receive
  `Update {Person}` and refresh their cache (and, importantly, the
  public key they verify our HTTP signatures against).

  Intended for one-off use from `bin/sukhi_fedi eval`:

      SukhiFedi.Accounts.broadcast_actor_update("nyanrus")

  Returns `{:ok, %OutboxEvent{}}` on success, `{:error, :not_found}` if
  the username isn't local.
  """
  @spec broadcast_actor_update(String.t()) ::
          {:ok, SukhiFedi.Schema.OutboxEvent.t()} | {:error, :not_found | term()}
  # an id first: a local username is at most 30 of [a-z0-9_], never a UUID
  def broadcast_actor_update(account_id) when is_uuid(account_id) do
    case get(account_id) do
      nil -> {:error, :not_found}
      %Account{} = a -> emit_actor_updated(a)
    end
  end

  def broadcast_actor_update(username) when is_binary(username) do
    case by_local_username(username) do
      nil -> {:error, :not_found}
      %Account{} = a -> emit_actor_updated(a)
    end
  end


  defp emit_actor_updated(%Account{id: id, username: username}) do
    Outbox.enqueue(
      "sns.outbox.actor.updated",
      "account",
      to_string(id),
      %{account_id: id, username: username}
    )
  end

  # ── admin listing ────────────────────────────────────────────────────────

  @doc """
  List accounts for the admin dashboard with filters and offset pagination.

  Supported filters (all optional):
    * `:suspended` (bool) — only suspended / only non-suspended
    * `:is_admin`  (bool) — only admins / only non-admins
    * `:local`     (bool) — `true` leaves out mirrored remote accounts
    * `:username`  (string) — case-insensitive prefix match

  Pagination: `%{offset: non_neg_integer, limit: pos_integer}`.

  Returns `{:ok, {accounts, total_count}}`. The total is the count that
  would match the filters without the offset/limit, so the caller can
  compute `total_pages`.
  """
  @spec list_accounts(map(), %{offset: non_neg_integer(), limit: pos_integer()}) ::
          {:ok, {[Account.t()], non_neg_integer()}}
  def list_accounts(filter, %{offset: offset, limit: limit})
      when is_map(filter) and is_integer(offset) and is_integer(limit) do
    base = filter_accounts(Account, filter)

    total = AccountRepo.aggregate(base, :count, :id)

    accounts =
      base
      |> order_by([a], desc: a.id)
      |> offset(^offset)
      |> limit(^limit)
      |> AccountRepo.all()

    {:ok, {accounts, total}}
  end

  defp filter_accounts(query, filter) do
    Enum.reduce(filter, query, fn
      {:suspended, true}, q ->
        from(a in q, where: not is_nil(a.suspended_at))

      {:suspended, false}, q ->
        from(a in q, where: is_nil(a.suspended_at))

      {:is_admin, true}, q ->
        from(a in q, where: a.is_admin == true)

      {:is_admin, false}, q ->
        from(a in q, where: a.is_admin == false)

      {:local, true}, q ->
        local_accounts(q)

      {:username, <<_, _::binary>> = prefix}, q ->
        like = String.downcase(prefix) <> "%"
        from(a in q, where: like(fragment("lower(?)", a.username), ^like))

      _, q ->
        q
    end)
  end

  @doc """
  Toggle an account's `is_admin` flag. Emits
  `sns.outbox.admin.role_changed` so operator tooling and caches can react.
  `by_id` is the admin performing the change (recorded in the event payload).
  """
  @spec set_admin(String.t(), String.t(), boolean()) ::
          {:ok, Account.t()} | {:error, :not_found}
  def set_admin(account_id, by_id, flag)
      when is_uuid(account_id) and is_uuid(by_id) and is_boolean(flag) do
    case get(account_id) do
      nil ->
        {:error, :not_found}

      %Account{} = account ->
        Multi.new()
        |> Multi.update(:account, Ecto.Changeset.change(account, %{is_admin: flag}))
        |> Multi.insert(
          :audit,
          fn %{account: a} ->
            SukhiFedi.Schema.AdminAudit.changeset(%{
              action: "role_changed",
              admin_account_id: by_id,
              target_account_id: a.id,
              metadata: %{is_admin: a.is_admin}
            })
          end
        )
        |> Outbox.enqueue_multi(
          :outbox_event,
          "sns.outbox.admin.role_changed",
          "account",
          & &1.account.id,
          fn %{account: a} ->
            %{account_id: a.id, by_id: by_id, is_admin: a.is_admin}
          end
        )
        |> AccountRepo.transaction()
        |> case do
          {:ok, %{account: a}} ->
            # who counts as the contact may just have changed
            HotCache.forget(:site_contact)
            {:ok, a}

          {:error, _step, reason, _} ->
            {:error, reason}
        end
    end
  end

  @doc """
  Replace a local account's public badges with `rows` (`[%{"name", "color"}]`,
  cleaned by `Account.changeset_roles/2`). Recorded in the audit trail with the
  resulting names. Remote accounts are refused: their roles are not ours.
  """
  @spec set_roles(String.t(), String.t(), list()) ::
          {:ok, Account.t()} | {:error, :not_found}
  def set_roles(account_id, by_id, rows) when is_uuid(account_id) and is_uuid(by_id) do
    case get(account_id) do
      %Account{domain: nil} = account ->
        Multi.new()
        |> Multi.update(:account, Account.changeset_roles(account, rows))
        |> Multi.insert(:audit, fn %{account: a} ->
          SukhiFedi.Schema.AdminAudit.changeset(%{
            action: "roles_changed",
            admin_account_id: by_id,
            target_account_id: a.id,
            metadata: %{roles: Enum.map(a.roles, & &1["name"])}
          })
        end)
        |> AccountRepo.transaction()
        |> case do
          {:ok, %{account: a}} -> {:ok, a}
          {:error, _step, reason, _} -> {:error, reason}
        end

      _ ->
        {:error, :not_found}
    end
  end

  # ── statuses by account ──────────────────────────────────────────────────

  @doc """
  List notes by an account, with Mastodon pagination opts and filters.

  Opts (all optional):
    * `:max_id`, `:since_id`, `:min_id`, `:limit`
    * `:exclude_replies` — drop notes with `in_reply_to_ap_id`
    * `:exclude_reblogs` — drop the account's boosts (which are otherwise
      interleaved as reblog rows, the same shape the home feed uses)
    * `:only_media` — keep only notes with at least one attached Media
      (boosts are not surfaced on the media tab)

  Returns the page as a list (newest first).
  """
  @spec list_statuses(integer(), keyword() | map()) :: [Note.t()]
  def list_statuses(account_id, opts \\ []) do
    opts = normalize_opts(opts)
    viewer_id = Map.get(opts, :viewer_id)

    base =
      if Map.get(opts, :pinned, false) do
        # ピン留め（featured collection）。id カーソルではなく position 順の
        # 固定の並び。Mastodon クライアントはプロフィール先頭にこれを出す。
        from(n in Note,
          join: p in SukhiFedi.Views.Pin,
          on: p.note_id == n.id and p.account_id == ^account_id,
          where: n.account_id == ^account_id,
          order_by: [asc: p.position, asc: p.id]
        )
      else
        from(n in Note,
          where: n.account_id == ^account_id,
          order_by: [desc: n.id]
        )
      end

    # Per-note visibility, applied in SQL so pagination counts only the
    # statuses this viewer is allowed to see (followers-only/direct never
    # leak to strangers). Single source of truth: SukhiFedi.Notes.
    base = SukhiFedi.Notes.scope_profile_statuses(base, account_id, viewer_id)

    query =
      Enum.reduce(opts, base, fn
        {:max_id, v}, q when not is_nil(v) -> SukhiFedi.Views.Ids.after_cursor(q, :lt, v)
        {:since_id, v}, q when not is_nil(v) -> SukhiFedi.Views.Ids.after_cursor(q, :gt, v)
        {:min_id, v}, q when not is_nil(v) -> SukhiFedi.Views.Ids.after_cursor(q, :gt, v)
        {:exclude_replies, true}, q -> from(n in q, where: is_nil(n.in_reply_to_ap_id))
        {:only_articles, true}, q -> from(n in q, where: not is_nil(n.title))
        _, q -> q
      end)

    limit = Map.get(opts, :limit, 20)

    notes =
      query
      |> limit(^limit)
      |> Repo.all()
      |> SukhiFedi.Notes.Parts.load()
      |> SukhiFedi.Notes.with_refs()

    cond do
      # Media tab: own media only, no boosts (matches Mastodon).
      Map.get(opts, :only_media, false) ->
        Enum.filter(notes, fn n -> length(n.media || []) > 0 end)

      # Pinned (position order), reblog-excluded, and the Articles tab stay
      # notes-only — no boost interleave.
      Map.get(opts, :pinned, false) or Map.get(opts, :exclude_reblogs, false) or
          Map.get(opts, :only_articles, false) ->
        notes

      # Default profile feed: interleave the account's boosts as reblog rows,
      # sharing one time-sortable id space with notes so id paging holds.
      true ->
        boosts = SukhiFedi.Timelines.account_boosts(account_id, opts, limit, viewer_id)

        (notes ++ boosts)
        |> Enum.sort_by(& &1.id, :desc)
        |> Enum.take(limit)
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp local_actor_uri(account_id) do
    case get(account_id) do
      nil ->
        nil

      %Account{username: u} ->
        domain = SukhiFedi.Config.domain!()
        "https://#{domain}/users/#{u}"
    end
  end

  defp normalize_opts(opts) when is_list(opts), do: Map.new(opts)
  defp normalize_opts(opts) when is_map(opts), do: opts
end
