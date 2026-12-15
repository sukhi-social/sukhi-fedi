# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Addons.Moderation do
  @moduledoc """
  Moderation addon — mutes, blocks, reports, instance blocks, account
  suspension. Pure Ecto context; no supervision children.

  Admin-visible mutations (suspend/unsuspend, resolve_report,
  block/unblock instance, set_admin via `SukhiFedi.Accounts`) emit
  `sns.outbox.admin.*` events via the transactional outbox. That event
  stream doubles as the audit trail until a queryable `admin_audits`
  table is introduced.
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  use SukhiFedi.Addon, id: :moderation

  import Ecto.Query
  alias SukhiFedi.Accounts
  alias Ecto.Multi
  alias SukhiFedi.{Audit, Outbox, AccountRepo, Repo}
  alias SukhiFedi.Schema.{Account, AdminAudit}
  alias SukhiFedi.Servers
  alias SukhiFedi.Views.{Block, Mute, Note, Report, Server, UserDomainBlock}

  # ── user-level mutes / blocks (no admin outbox) ──────────────────────────

  def mute(account_id, target_id, expires_at \\ nil) do
    %Mute{}
    |> Mute.changeset(%{account_id: account_id, target_id: target_id, expires_at: expires_at})
    |> SukhiFedi.Views.Upsert.put([:account_id, :target_id], :nothing)
    |> SukhiFedi.Views.Upsert.ok()
  end

  def unmute(account_id, target_id) do
    Repo.delete_all(from m in Mute, where: m.account_id == ^account_id and m.target_id == ^target_id)
  end

  def muted?(account_id, target_id) do
    Repo.exists?(
      from m in Mute,
        where:
          m.account_id == ^account_id and m.target_id == ^target_id and
            (is_nil(m.expires_at) or m.expires_at > ^DateTime.utc_now())
    )
  end

  @doc """
  `account_id` blocks `target_id`. Follows between the two go too, both
  ways (`SukhiFedi.Social.sever/2`); no `Block` activity is sent.
  Idempotent.
  """
  def block(account_id, target_id) do
    with {:ok, block} <-
           %Block{}
           |> Block.changeset(%{account_id: account_id, target_id: target_id})
           |> SukhiFedi.Views.Upsert.put([:account_id, :target_id], :nothing)
           |> SukhiFedi.Views.Upsert.ok() do
      # Not in one transaction with the block: the block is a store record and
      # an Undo(Follow) goes through the PG outbox (docs/CODE_STYLE.md §9).
      # Blocking again cuts whatever is left.
      SukhiFedi.Social.sever(account_id, target_id)
      {:ok, block}
    end
  end

  def unblock(account_id, target_id) do
    Repo.delete_all(from b in Block, where: b.account_id == ^account_id and b.target_id == ^target_id)
  end

  def blocked?(account_id, target_id) do
    Repo.exists?(from b in Block, where: b.account_id == ^account_id and b.target_id == ^target_id)
  end

  @doc "Account ids that `account_id` has blocked."
  def blocked_target_ids(account_id) when is_uuid(account_id) do
    Repo.all(from b in Block, where: b.account_id == ^account_id, select: b.target_id)
  end

  @doc "Account ids that `account_id` is currently muting (skips expired)."
  def muted_target_ids(account_id) when is_uuid(account_id) do
    now = DateTime.utc_now()

    Repo.all(
      from m in Mute,
        where:
          m.account_id == ^account_id and (is_nil(m.expires_at) or m.expires_at > ^now),
        select: m.target_id
    )
  end

  @doc """
  Account ids whose content a viewer should never see — everyone they've
  blocked or muted, and every account on a host they've blocked for
  themselves. This is the one place that says "hidden from a viewer";
  timelines hide both these authors' own notes and their notes surfaced by
  someone else's boost. `nil` (an anonymous viewer) hides no one.
  """
  def hidden_author_ids(nil), do: []

  def hidden_author_ids(account_id) when is_uuid(account_id) do
    # Blocks, live mutes and own domain blocks: reads merged here. The store
    # has no UNION.
    now = DateTime.utc_now()

    blocks = Repo.all(from b in Block, where: b.account_id == ^account_id, select: b.target_id)

    mutes =
      Repo.all(
        from m in Mute,
          where: m.account_id == ^account_id and (is_nil(m.expires_at) or m.expires_at > ^now),
          select: m.target_id
      )

    Enum.uniq(mutes ++ blocks ++ domain_blocked_author_ids(account_id))
  end

  @doc "Subset of `target_ids` that have blocked `account_id` (reverse blocks)."
  def blocked_by_ids(account_id, target_ids) when is_uuid(account_id) and is_list(target_ids) do
    Repo.all(
      from b in Block,
        where: b.target_id == ^account_id and b.account_id in ^target_ids,
        select: b.account_id
    )
  end

  # What `list_blocks/1` and `list_mutes/1` show of an account. Public-safe only.
  @listed_fields ~w(id username display_name summary domain actor_uri avatar_url banner_url)a

  @doc "Hydrated list of accounts the viewer has blocked. Public-safe fields only."
  def list_blocks(account_id) when is_uuid(account_id) do
    Repo.all(from b in Block, where: b.account_id == ^account_id, select: b.target_id)
    |> listed()
  end

  @doc "Hydrated list of accounts the viewer has muted (skips expired entries)."
  def list_mutes(account_id) when is_uuid(account_id) do
    now = DateTime.utc_now()

    Repo.all(
      from m in Mute,
        where:
          m.account_id == ^account_id and
            (is_nil(m.expires_at) or m.expires_at > ^now),
        select: m.target_id
    )
    |> listed()
  end

  defp listed(ids) do
    accounts = Accounts.map_by_ids(ids)
    for id <- ids, a <- List.wrap(accounts[id]), do: Map.take(a, @listed_fields)
  end

  # ── reports ──────────────────────────────────────────────────────────────

  def create_report(attrs) do
    %Report{}
    |> Ecto.Changeset.cast(attrs, [:account_id, :target_id, :note_id, :comment])
    |> Ecto.Changeset.validate_required([:target_id])
    |> Ecto.Changeset.put_change(:status, "open")
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> Repo.insert()
  end

  @spec get_report(binary()) :: {:ok, map()} | {:error, :not_found}
  def get_report(id) do
    case coerce_id(id) && Repo.get(Report, coerce_id(id)) do
      nil -> {:error, :not_found}
      %Report{} = report -> {:ok, report |> List.wrap() |> with_names() |> hd()}
    end
  end

  @context_limit 20

  @doc """
  What an admin wants beside a report before acting on it
  (`docs/GOV_PLAN.ja.md` §3b, 2): the other reports about the same
  account, and what admins already did to that account or its server.

      %{
        reports: %{open: n, total: n, recent: [%{id, status, comment, registered_at}]},
        actions: [%{action, reason, metadata, created_at, admin_account_id, target_domain}]
      }

  `recent` and `actions` are the newest #{@context_limit}, newest first. A
  report whose account is gone has nothing to add: both are empty.
  """
  @spec report_context(binary()) :: {:ok, map()} | {:error, :not_found}
  def report_context(report_id) do
    case coerce_id(report_id) && Repo.get(Report, coerce_id(report_id)) do
      nil -> {:error, :not_found}
      %Report{target_id: nil} -> {:ok, %{reports: %{open: 0, total: 0, recent: []}, actions: []}}
      %Report{} = report -> {:ok, %{reports: other_reports(report), actions: past_actions(report.target_id)}}
    end
  end

  defp other_reports(%Report{id: id, target_id: target_id}) do
    base = from r in Report, where: r.target_id == ^target_id and r.id != ^id

    recent =
      base
      |> order_by([r], desc: r.id)
      |> limit(@context_limit)
      |> Repo.all()
      |> Enum.map(&Map.take(&1, [:id, :status, :comment, :registered_at]))

    %{
      open: Repo.aggregate(where(base, [r], r.status == "open"), :count, :id),
      total: Repo.aggregate(base, :count, :id),
      recent: recent
    }
  end

  # What was done to the account, and to its server when it is a remote one
  # (a block, a silence).
  defp past_actions(target_id) do
    domain =
      case Accounts.map_by_ids([target_id]) do
        %{^target_id => %{domain: d}} when is_binary(d) -> String.downcase(d)
        _ -> nil
      end

    query =
      if domain,
        do: from(a in AdminAudit, where: a.target_account_id == ^target_id or a.target_domain == ^domain),
        else: from(a in AdminAudit, where: a.target_account_id == ^target_id)

    query
    |> order_by([a], desc: a.created_at, desc: a.id)
    |> limit(@context_limit)
    |> AccountRepo.all()
    |> Enum.map(&Map.take(&1, [:action, :reason, :metadata, :created_at, :admin_account_id, :target_domain]))
  end

  @doc "Reports no admin has resolved yet, as a query (`SukhiFedi.Today`)."
  @spec open_reports_query() :: Ecto.Query.t()
  def open_reports_query, do: from(r in Report, where: r.status == "open")

  @doc """
  List reports filtered by status with offset pagination. Returns
  `{:ok, {reports, total}}`. Each report comes with `account`
  (reporter), `target`, `note`, and `resolved_by` (`with_names/1`).
  """
  @spec list_reports(String.t(), %{offset: non_neg_integer(), limit: pos_integer()}) ::
          {:ok, {[map()], non_neg_integer()}}
  def list_reports(status, %{offset: offset, limit: limit})
      when is_binary(status) and is_integer(offset) and is_integer(limit) do
    base = from r in Report, where: r.status == ^status

    total = Repo.aggregate(base, :count, :id)

    reports =
      base
      |> order_by([r], desc: r.id)
      |> offset(^offset)
      |> limit(^limit)
      |> Repo.all()
      |> with_names()

    {:ok, {reports, total}}
  end

  # A report holds only ids. The accounts (PostgreSQL) and the notes (the store) it names are
  # read once for the whole page, and each report comes back as a map that carries them.
  defp with_names(reports) do
    accounts =
      reports
      |> Enum.flat_map(&[&1.account_id, &1.target_id, &1.resolved_by_id])
      |> Enum.reject(&is_nil/1)
      |> Accounts.map_by_ids()

    notes =
      case reports |> Enum.map(& &1.note_id) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
        [] -> %{}
        ids -> Repo.all(from n in Note, where: n.id in ^ids) |> Map.new(&{&1.id, &1})
      end

    for r <- reports do
      r
      |> Map.from_struct()
      |> Map.delete(:__meta__)
      |> Map.merge(%{
        account: accounts[r.account_id],
        target: accounts[r.target_id],
        resolved_by: accounts[r.resolved_by_id],
        note: notes[r.note_id]
      })
    end
  end

  @spec resolve_report(binary(), String.t()) ::
          {:ok, map()} | {:error, :not_found}
  def resolve_report(report_id, resolved_by_id) when is_uuid(resolved_by_id) do
    case coerce_id(report_id) && Repo.get(Report, coerce_id(report_id)) do
      nil ->
        {:error, :not_found}

      %Report{} = report ->
        changeset =
          Ecto.Changeset.change(report, %{
            status: "resolved",
            resolved_at: DateTime.utc_now() |> DateTime.truncate(:second),
            resolved_by_id: resolved_by_id
          })

        Multi.new()
        |> Multi.update(:report, changeset)
        |> Outbox.enqueue_multi(
          :outbox_event,
          "sns.outbox.admin.report_resolved",
          "report",
          & &1.report.id,
          fn %{report: r} ->
            %{report_id: r.id, target_id: r.target_id, by_id: resolved_by_id}
          end
        )
        |> Audit.add_multi(fn %{report: r} ->
          %{
            action: "report_resolved",
            admin_account_id: resolved_by_id,
            target_account_id: r.target_id,
            metadata: %{report_id: r.id}
          }
        end)
        |> Repo.transaction()
        |> case do
          {:ok, %{report: r}} -> {:ok, r |> List.wrap() |> with_names() |> hd()}
          {:error, _, reason, _} -> {:error, reason}
        end
    end
  end

  # ── user-level domain blocks (one viewer's own; no admin outbox) ───────

  @doc """
  Block `domain` for `account_id` only (Mastodon `POST /api/v1/domain_blocks`).

  This never touches the server-wide block: that is an admin's, and only
  `block_instance/4` writes it. Idempotent.
  """
  @spec block_domain(String.t(), String.t()) ::
          {:ok, %UserDomainBlock{}} | {:error, :invalid_domain | term()}
  def block_domain(account_id, domain) when is_uuid(account_id) and is_binary(domain) do
    case normalize_user_domain(domain) do
      nil ->
        {:error, :invalid_domain}

      d ->
        %UserDomainBlock{}
        |> UserDomainBlock.changeset(%{account_id: account_id, domain: d})
        |> SukhiFedi.Views.Upsert.put([:account_id, :domain], :nothing)
        |> SukhiFedi.Views.Upsert.ok()
    end
  end

  @doc "Lift `account_id`'s own block of `domain`. Idempotent."
  @spec unblock_domain(String.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, :invalid_domain}
  def unblock_domain(account_id, domain) when is_uuid(account_id) and is_binary(domain) do
    case normalize_user_domain(domain) do
      nil ->
        {:error, :invalid_domain}

      d ->
        {n, _} =
          Repo.delete_all(
            from u in UserDomainBlock, where: u.account_id == ^account_id and u.domain == ^d
          )

        {:ok, n}
    end
  end

  @doc """
  Has `account_id` blocked `domain` for themselves? The one question
  `SukhiFedi.RelationGate` asks of a user's own domain blocks.
  """
  @spec domain_blocked_by?(String.t(), String.t()) :: boolean()
  def domain_blocked_by?(account_id, domain) when is_uuid(account_id) and is_binary(domain) do
    case normalize_user_domain(domain) do
      nil ->
        false

      d ->
        Repo.exists?(
          from u in UserDomainBlock, where: u.account_id == ^account_id and u.domain == ^d
        )
    end
  end

  def domain_blocked_by?(_, _), do: false

  @doc "The domains `account_id` has blocked for themselves, newest first."
  @spec list_domain_blocks(String.t()) :: {:ok, [String.t()]}
  def list_domain_blocks(account_id) when is_uuid(account_id) do
    # The id is a UUIDv7, so it sorts by when the block was made.
    {:ok,
     Repo.all(
       from u in UserDomainBlock,
         where: u.account_id == ^account_id,
         order_by: [desc: u.id],
         select: u.domain
     )}
  end

  # Remote account ids on the hosts `account_id` has blocked for themselves.
  # Part of `hidden_author_ids/1`, so every surface that already drops a
  # viewer's blocks and mutes drops these too.
  defp domain_blocked_author_ids(account_id) do
    domains =
      Repo.all(from u in UserDomainBlock, where: u.account_id == ^account_id, select: u.domain)

    # An account's `domain` is kept as its actor URI spells it, and the blocks are lower-cased.
    if domains == [],
      do: [],
      else:
        AccountRepo.all(
          from a in Account, where: fragment("lower(?)", a.domain) in ^domains, select: a.id
        )
  end

  # A bare host name, lower-cased. Anything that is more than the host of a URI
  # (a scheme, port, path, query, fragment, user part) or has a space is refused
  # rather than guessed at.
  defp normalize_user_domain(domain) do
    d = domain |> String.trim() |> String.downcase()

    if d != "" and URI.parse("https://" <> d).host == d and not String.contains?(d, " "),
      do: d,
      else: nil
  end

  # ── instance blocks ──────────────────────────────────────────────────────

  @spec block_instance(String.t(), String.t(), String.t() | nil, String.t()) ::
          {:ok, %Server{}} | {:error, term()}
  def block_instance(domain, severity, reason, by_id)
      when is_binary(domain) and is_binary(severity) and is_uuid(by_id) do
    # A domain already blocked keeps its block as it was (unblock first to change it).
    changeset =
      case Servers.get(domain) do
        %Server{block_severity: s} = server when is_binary(s) ->
          Ecto.Changeset.change(server)

        _ ->
          domain
          |> Servers.put(%{block_severity: severity, block_reason: reason, decided_by_id: by_id})
          |> Ecto.Changeset.validate_required([:block_severity])
      end

    Multi.new()
    |> Multi.insert_or_update(:block, changeset)
    |> Outbox.enqueue_multi(
      :outbox_event,
      "sns.outbox.admin.instance_blocked",
      "instance_block",
      & &1.block.id,
      fn %{block: b} ->
        %{domain: b.domain, severity: b.block_severity, reason: b.block_reason, by_id: by_id}
      end
    )
    |> Audit.add_multi(fn _ ->
      %{
        action: "instance_blocked",
        admin_account_id: by_id,
        target_domain: domain,
        reason: reason,
        metadata: %{severity: severity}
      }
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{block: b}} -> {:ok, b}
      {:error, _, reason, _} -> {:error, reason}
    end
  end

  @spec unblock_instance(String.t(), String.t()) ::
          {:ok, %{domain: String.t()}} | {:error, :not_found}
  def unblock_instance(domain, by_id) when is_binary(domain) and is_uuid(by_id) do
    case Servers.get(domain) do
      %Server{block_severity: s} = block when is_binary(s) ->
        cleared = %{block_severity: nil, block_reason: nil, decided_by_id: by_id}

        Multi.new()
        |> Multi.update(:block, Ecto.Changeset.change(block, cleared))
        |> Outbox.enqueue_multi(
          :outbox_event,
          "sns.outbox.admin.instance_unblocked",
          "instance_block",
          & &1.block.id,
          fn %{block: b} -> %{domain: b.domain, by_id: by_id} end
        )
        |> Audit.add_multi(fn _ ->
          %{
            action: "instance_unblocked",
            admin_account_id: by_id,
            target_domain: block.domain
          }
        end)
        |> Repo.transaction()
        |> case do
          {:ok, %{block: b}} -> {:ok, %{domain: b.domain}}
          {:error, _, reason, _} -> {:error, reason}
        end

      _ ->
        {:error, :not_found}
    end
  end

  def instance_blocked?(domain) do
    Repo.exists?(from s in Server, where: s.domain == ^domain and not is_nil(s.block_severity))
  end

  @doc """
  Inbound federation policy for `host` — the one place that turns a stored
  instance-block severity into a decision. `:reject` drops the activity at
  the door (accept-and-drop, see the inbox gate); `:silence` lets it in but
  keeps its notes off the home/public surfaces (via `silenced_author_ids/0`,
  the same id-subtraction circles use); `:pass` is the default for an
  unblocked host (observe and surface normally).

  Signature and proof checks are crypto-trust, not operator policy, so they
  stay ahead of this in the inbox and are unaffected.
  """
  @spec instance_policy(String.t() | nil) :: :reject | :silence | :pass
  def instance_policy(host) when is_binary(host) do
    case Repo.one(from s in Server, where: s.domain == ^host, select: s.block_severity) do
      "silence" -> :silence
      "suspend" -> :reject
      _ -> :pass
    end
  end

  def instance_policy(_), do: :pass

  @doc """
  Local account ids authored by `:silence`-severity instances. The global
  sibling of `hidden_author_ids/1`: home and public subtract this set so a
  silenced instance's posts are materialized (and federate/archive) but
  never surface, for every viewer including anonymous ones.
  """
  @spec silenced_author_ids() :: [integer()]
  def silenced_author_ids do
    # Same for every viewer and read on every timeline request, so it is
    # kept a few seconds (SukhiFedi.HotCache) — a new silence takes effect
    # within that window.
    SukhiFedi.HotCache.fetch(:silenced_author_ids, SukhiFedi.HotCache.ttl(:moderation_sets), fn ->
      domains =
        Repo.all(from s in Server, where: s.block_severity == "silence", select: s.domain)

      if domains == [],
        do: [],
        else: AccountRepo.all(from a in Account, where: a.domain in ^domains, select: a.id)
    end)
  end

  @doc """
  List federated domain blocks with offset pagination. Returns
  `{:ok, {blocks, total}}`.
  """
  @spec list_instance_blocks(%{offset: non_neg_integer(), limit: pos_integer()}) ::
          {:ok, {[%Server{}], non_neg_integer()}}
  def list_instance_blocks(%{offset: offset, limit: limit})
      when is_integer(offset) and is_integer(limit) do
    base = from(s in Server, where: not is_nil(s.block_severity))
    total = Repo.aggregate(base, :count, :id)

    blocks =
      from(s in base, order_by: [desc: s.id])
      |> offset(^offset)
      |> limit(^limit)
      |> Repo.all()

    {:ok, {blocks, total}}
  end

  # ── bubble (ご近所) allow-list ────────────────────────────────────────────

  @doc """
  The trusted-instance allow-set behind the bubble (ご近所) timeline — the one
  place that says "which remote hosts are in the neighbourhood". The bubble
  feed (`SukhiFedi.Timelines.bubble/1`) surfaces public posts only from these
  domains; an empty set means an empty bubble (curated, not a firehose). The
  sibling of `silenced_author_ids/0`: that subtracts hosts globally, this
  admits a small chosen set.
  """
  @spec bubble_domains() :: [String.t()]
  def bubble_domains do
    SukhiFedi.HotCache.fetch(:bubble_domains, SukhiFedi.HotCache.ttl(:moderation_sets), fn ->
      Repo.all(from s in Server, where: s.bubble == true, select: s.domain)
    end)
  end

  @spec add_bubble_instance(String.t(), String.t()) ::
          {:ok, %Server{}} | {:error, term()}
  def add_bubble_instance(domain, created_by_id)
      when is_binary(domain) and is_uuid(created_by_id) do
    changeset = Servers.put(domain, %{bubble: true, decided_by_id: created_by_id})

    Multi.new()
    |> Multi.insert_or_update(:bubble, changeset)
    |> Outbox.enqueue_multi(
      :outbox_event,
      "sns.outbox.admin.bubble_instance_added",
      "bubble_instance",
      & &1.bubble.id,
      fn %{bubble: b} -> %{domain: b.domain, by_id: created_by_id} end
    )
    |> Audit.add_multi(fn _ ->
      %{
        action: "bubble_instance_added",
        admin_account_id: created_by_id,
        target_domain: domain
      }
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{bubble: b}} -> {:ok, b}
      {:error, _, reason, _} -> {:error, reason}
    end
  end

  @spec remove_bubble_instance(String.t(), String.t()) ::
          {:ok, %{domain: String.t()}} | {:error, :not_found}
  def remove_bubble_instance(domain, by_id) when is_binary(domain) and is_uuid(by_id) do
    case Servers.get(domain) do
      %Server{bubble: true} = bubble ->
        Multi.new()
        |> Multi.update(:bubble, Ecto.Changeset.change(bubble, bubble: false, decided_by_id: by_id))
        |> Outbox.enqueue_multi(
          :outbox_event,
          "sns.outbox.admin.bubble_instance_removed",
          "bubble_instance",
          & &1.bubble.id,
          fn %{bubble: b} -> %{domain: b.domain, by_id: by_id} end
        )
        |> Audit.add_multi(fn _ ->
          %{
            action: "bubble_instance_removed",
            admin_account_id: by_id,
            target_domain: bubble.domain
          }
        end)
        |> Repo.transaction()
        |> case do
          {:ok, %{bubble: b}} -> {:ok, %{domain: b.domain}}
          {:error, _, reason, _} -> {:error, reason}
        end

      _ ->
        {:error, :not_found}
    end
  end

  @doc """
  The bubble allow-list as full rows (domain + when it was added), newest
  first — for the admin page. `bubble_domains/0` stays the lean string-only
  read the timeline hot path uses.
  """
  @spec list_bubble_instances() :: [%Server{}]
  def list_bubble_instances do
    Repo.all(from s in Server, where: s.bubble == true, order_by: [desc: s.id])
  end

  @doc """
  Remote hosts we've already talked to — the distinct domains of the remote
  accounts we've stored. Powers the bubble admin's "pick from a host you
  already federate with" search: `query` is a light case-insensitive
  substring match over the domain (blank → the first `:limit` alphabetically).
  Local accounts (`domain IS NULL`) are excluded by construction.
  """
  @spec known_domains(String.t() | nil, keyword()) :: [String.t()]
  def known_domains(query \\ nil, opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)

    base =
      from a in Account,
        where: not is_nil(a.domain),
        distinct: true,
        select: a.domain,
        order_by: a.domain,
        limit: ^limit

    query
    |> trimmed()
    |> case do
      nil -> base
      q -> from a in base, where: ilike(a.domain, ^("%" <> escape_like(q) <> "%"))
    end
    |> AccountRepo.all()
  end

  defp trimmed(s) when is_binary(s) do
    case String.trim(s) do
      "" -> nil
      v -> v
    end
  end

  defp trimmed(_), do: nil

  # Neutralise LIKE wildcards in user input so a search for "a_b" or "50%"
  # is a literal substring, not a pattern. Backslash is the default LIKE
  # escape character in Postgres — escape it first so we don't double-escape
  # the backslashes we add for % and _.
  defp escape_like(s) do
    s
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  # ── account suspension ───────────────────────────────────────────────────

  @spec suspend_account(binary(), String.t(), String.t() | nil) ::
          {:ok, Account.t()} | {:error, :not_found}
  def suspend_account(account_id, suspended_by_id, reason) when is_uuid(suspended_by_id) do
    case SukhiFedi.Coercion.parse_uuid(account_id) && Accounts.get(SukhiFedi.Coercion.parse_uuid(account_id)) do
      nil ->
        {:error, :not_found}

      %Account{} = account ->
        changeset =
          Ecto.Changeset.change(account, %{
            suspended_at: DateTime.utc_now() |> DateTime.truncate(:second),
            suspended_by_id: suspended_by_id,
            suspension_reason: reason
          })

        Multi.new()
        |> Multi.update(:account, changeset)
        |> Multi.insert(
          :audit,
          fn %{account: a} ->
            AdminAudit.changeset(%{
              action: "account_suspended",
              admin_account_id: suspended_by_id,
              target_account_id: a.id,
              reason: reason
            })
          end
        )
        |> Outbox.enqueue_multi(
          :outbox_event,
          "sns.outbox.admin.account_suspended",
          "account",
          & &1.account.id,
          fn %{account: a} ->
            %{account_id: a.id, by_id: suspended_by_id, reason: reason}
          end
        )
        |> AccountRepo.transaction()
        |> case do
          {:ok, %{account: a}} -> {:ok, a}
          {:error, _, reason, _} -> {:error, reason}
        end
    end
  end

  @spec unsuspend_account(binary(), String.t()) ::
          {:ok, Account.t()} | {:error, :not_found}
  def unsuspend_account(account_id, by_id) when is_uuid(by_id) do
    case SukhiFedi.Coercion.parse_uuid(account_id) && Accounts.get(SukhiFedi.Coercion.parse_uuid(account_id)) do
      nil ->
        {:error, :not_found}

      %Account{} = account ->
        changeset =
          Ecto.Changeset.change(account, %{
            suspended_at: nil,
            suspended_by_id: nil,
            suspension_reason: nil
          })

        Multi.new()
        |> Multi.update(:account, changeset)
        |> Multi.insert(
          :audit,
          fn %{account: a} ->
            AdminAudit.changeset(%{
              action: "account_unsuspended",
              admin_account_id: by_id,
              target_account_id: a.id
            })
          end
        )
        |> Outbox.enqueue_multi(
          :outbox_event,
          "sns.outbox.admin.account_unsuspended",
          "account",
          & &1.account.id,
          fn %{account: a} -> %{account_id: a.id, by_id: by_id} end
        )
        |> AccountRepo.transaction()
        |> case do
          {:ok, %{account: a}} -> {:ok, a}
          {:error, _, reason, _} -> {:error, reason}
        end
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp coerce_id(id), do: SukhiFedi.Coercion.parse_uuid(id)
end
