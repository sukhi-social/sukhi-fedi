# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Federation.OutboxBackfill do
  @moduledoc """
  こちらから remote を follow して `Accept` が返ったとき、相手の
  `outbox` を辿って過去の投稿を `notes` に取り込む（backfill）。

  これが無いと、新しく follow した相手のプロフィールは「まだ `Create` が
  届いていないぶん」だけの頁になる ── Mastodon は follow 時に相手の
  outbox を引くので、そこだけ挙動が違っていた。

  ## signed fetch が要る

  相手が authorized fetch / Mastodon Secure Mode を立てていると、署名の
  無い outbox 取得は 401/403 で弾かれる（`ff.lapy.link` は実際そう）。
  `CollectionFetcher.fetch/2` に `SukhiFedi.Accounts.signing_identity/0`
  を渡し、note の取得と同じ身元で引く。

  ## 取り込むもの、取り込まないもの

  DM 以外の `Create(Note|Article|Question)` ── `public` / `unlisted` /
  followers-only。followers-only を含めるのは、こちらから follow して
  いる相手の「フォロワー向け」を、フォローしている人が見られない理由が
  無いから。見せる範囲は `notes.visibility` にそのまま残り、既存の
  viewer 判定（`Notes.scope_profile_statuses` / home / public TL）が
  引き受けるので、フォロワー以外には漏れない。

  `direct`（本当の DM）と `Announce`（相手のブースト＝他所の note）は
  ここでは辿らない。

  ## followers-only は outbox に無い

  Misskey 系（`ff.lapy.link` の Iceshrimp 等）は outbox に followers-only
  を載せない ── 何頁辿っても出てこない。だから outbox だけでは
  followers-only は戻せない。代わりに、inbox に**配達されて保管**されて
  いる分を `Maintenance.RebuildFromArchive.recreate_for_actor/2` で
  再生する（こちらが follow しているのだから、その人の新規投稿は
  必ず届いている）。outbox の後に一度だけ走らせる。

  `ap_id` の unique index と `on_conflict: :nothing` で冪等 ── 何度
  走らせても増えない。

  ## 進行状態

  「その影の row の outbox を引いたか」は `accounts.backfill_*` に残す
  （`backfill_state` は `nil`/`"pending"`/`"running"`/`"done"`/`"failed"`）。
  `/admin/backfill` がこれを読む。再起動のたびに `pending_existing/0` が
  未着手と失敗を拾い直すので、古い follow も放っておけば追いつく。
  """

  use Oban.Worker, queue: :backfill, max_attempts: 3

  import Ecto.Query, only: [from: 2]

  require Logger

  alias SukhiFedi.Accounts
  alias SukhiFedi.AP.Instructions.{Extract, Mirror}
  alias SukhiFedi.Federation.{ActorFetcher, CollectionFetcher}
  alias SukhiFedi.Maintenance.RebuildFromArchive
  alias SukhiFedi.AccountRepo
  alias SukhiFedi.Repo
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.Follow

  # 1 回で辿る頁と件数の上限。相手の outbox は数千件あることもあるので
  # 頭から数十件だけ。もっと要るならもう一度 enqueue する。
  @pages 3
  @items 60
  @unique_period_seconds 3_600

  @pending "pending"
  @running "running"
  @done "done"
  @failed "failed"

  # ── enqueue ──────────────────────────────────────────────────────────────

  @doc """
  `actor_uri` の outbox backfill を enqueue する。同じ相手の job が
  1 時間以内に居れば束ねる。未着手 / 失敗の row だけ `"pending"` に印を
  付ける（走っている最中に `"running"` を `"pending"` へ戻さない）。
  """
  @spec enqueue(String.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(actor_uri) when is_binary(actor_uri) do
    # Insert first, mark after: if the insert raises, the row must stay
    # untouched/failed so the boot sweep retries it. Marking first would
    # strand it in `pending` with no job behind it.
    case %{"actor_uri" => actor_uri}
         |> new(unique: [period: @unique_period_seconds, keys: [:actor_uri]])
         |> then(&Oban.insert(SukhiFedi.Oban, &1)) do
      {:ok, _job} = ok ->
        mark_pending(actor_uri)
        ok

      {:error, _} = err ->
        err
    end
  end

  @doc """
  未着手 / 失敗の row だけ `"pending"` に印を付ける（走っている最中に
  `"running"` を `"pending"` へ戻さない）。`enqueue/1` と release task が使う。
  """
  @spec mark_pending(String.t()) :: :ok
  def mark_pending(actor_uri) when is_binary(actor_uri) do
    from(a in Account,
      where:
        a.actor_uri == ^actor_uri and (is_nil(a.backfill_state) or a.backfill_state == @failed)
    )
    |> AccountRepo.update_all(set: [backfill_state: @pending, backfill_attempted_at: now()])

    :ok
  end

  @doc """
  未着手と失敗の followee を拾い直して enqueue する。

  古い follow は `maybe_handle_follow_accept/1` を通っていないので、
  これを一度走らせないと永久に静かなままになる。冪等 ── 何度呼んでも
  取り込みは増えない。
  """
  @spec pending_existing() :: :ok | {:error, term()}
  def pending_existing do
    from(a in followed_remote(),
      where:
        not is_nil(a.actor_uri) and
          (is_nil(a.backfill_state) or a.backfill_state in [@pending, @failed]),
      select: a.actor_uri
    )
    |> AccountRepo.all()
    |> Enum.each(&enqueue/1)

    :ok
  rescue
    error -> {:error, error}
  end

  @doc """
  起動時の一撃。boot 直後は `SukhiFedi.Oban` の registry がまだ
  登録されていないことがあるので、少し間を置いて数回粘る。全部駄目なら
  ログに残して次回の起動に任せる（`SukhiFedi.Application` が
  fire-and-forget で呼ぶ）。
  """
  @spec pending_existing_on_boot() :: :ok | {:error, term()}
  def pending_existing_on_boot do
    Enum.reduce_while(1..5, :ok, fn attempt, _acc ->
      Process.sleep(attempt * 500)

      case pending_existing() do
        :ok -> {:halt, :ok}
        {:error, _} = err when attempt == 5 -> {:halt, err}
        {:error, _} -> {:cont, :ok}
      end
    end)
    |> case do
      {:error, error} ->
        Logger.warning("OutboxBackfill: pending_existing_on_boot failed: #{inspect(error)}")
        {:error, error}

      other ->
        other
    end
  end

  # ── worker ───────────────────────────────────────────────────────────────

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"actor_uri" => actor_uri}}) do
    case Accounts.by_actor_uri(actor_uri) do
      nil ->
        :ok

      account ->
        mark(account, @running, mirrored: 0, error: nil)

        case run(actor_uri) do
          {:ok, mirrored} ->
            mark(account, @done, mirrored: mirrored, error: nil)
            :ok

          {:error, reason} ->
            mark(account, @failed, mirrored: 0, error: inspect(reason))
            {:error, reason}
        end
    end
  end

  @doc """
  同期実行。`perform/1` のほか、手元や IEx からその場で引くときにも使う。
  """
  @spec run(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def run(actor_uri) when is_binary(actor_uri) do
    with {:ok, outbox} <- outbox_of(actor_uri),
         {:ok, items, meta} <- fetch_outbox(outbox),
         :ok <- reached_outbox(meta) do
      {mirrored, seen} =
        Enum.reduce(items, {0, 0}, fn item, {mirrored, seen} ->
          if mirrorable?(item) do
            Mirror.maybe_mirror_create_note(item, false)
            {mirrored + 1, seen + 1}
          else
            {mirrored, seen + 1}
          end
        end)

      # The outbox omits followers-only, so recover those (and anything else
      # we dropped) from the inbound archive — the posts were delivered to us
      # because we follow the author. Bounded, indexed, idempotent.
      archived = RebuildFromArchive.recreate_for_actor(actor_uri)
      recreated = Map.get(archived, :recreated, 0) + Map.get(archived, :would_recreate, 0)

      Logger.info(
        "OutboxBackfill: #{actor_uri} mirrored #{mirrored}/#{seen}, archive recreated #{recreated}"
      )

      {:ok, mirrored + recreated}
    end
  end

  # `CollectionFetcher` returns whatever it managed to read, and an empty
  # list when the *first* page couldn't be fetched at all (`pages: 0`).
  # That is not "an empty outbox": treat it as a failure so the account is
  # retried, not stamped `done` with zero mirrored.
  defp reached_outbox(%{pages: 0}), do: {:error, :outbox_unreachable}
  defp reached_outbox(_meta), do: :ok

  defp outbox_of(actor_uri) do
    case ActorFetcher.fetch(actor_uri) do
      {:ok, %{"outbox" => outbox}} when is_binary(outbox) -> {:ok, outbox}
      {:ok, _} -> {:error, :no_outbox}
      {:error, _} = err -> err
    end
  end

  defp fetch_outbox(outbox) do
    CollectionFetcher.fetch(outbox,
      pages: @pages,
      items: @items,
      sign_as: SukhiFedi.Accounts.signing_identity()
    )
  end

  @doc false
  # outbox の 1 件が、取り込むべき `Create(Note|Article|Question)` か。
  # DM 以外（public / unlisted / followers-only）。followers-only を含める
  # のは、こちらから follow している相手の「フォロワー向け」を、フォロー
  # している人が見られない理由が無いから ── 見せる範囲は `notes` の
  # `visibility` に残り、`scope_profile_statuses` / home / public TL の
  # 既存の viewer 判定が引き受ける。direct（本当の DM）だけ除く。
  @spec mirrorable?(term()) :: boolean()
  def mirrorable?(%{"type" => "Create", "object" => %{"type" => type} = note} = activity)
      when type in ["Note", "Article", "Question"] do
    authors = Extract.authors(note) ++ Extract.authors(activity)
    Extract.visibility_from(note, authors) in SukhiFedi.Visibility.not_direct()
  end

  def mirrorable?(_), do: false

  # ── 進行状態（/admin/backfill） ──────────────────────────────────────────

  @doc "Follow している remote の backfill 進行状態。admin の頁が読む。"
  @spec list() :: [Account.t()]
  def list do
    followed_remote()
    |> AccountRepo.all()
    # 手を打つ順に。終わったものより、まだ引けていないものを上に。
    |> Enum.sort_by(&{state_rank(&1.backfill_state), &1.username})
  end

  # Remote accounts someone here follows (accepted). The follows are read first.
  defp followed_remote do
    ids =
      Repo.all(from(f in Follow, where: f.state == "accepted", select: f.followee_id))
      |> Enum.uniq()

    from(a in Account, where: a.id in ^ids and not is_nil(a.domain))
  end

  defp state_rank("failed"), do: 0
  defp state_rank(nil), do: 1
  defp state_rank("pending"), do: 2
  defp state_rank("running"), do: 3
  defp state_rank(_done), do: 4

  @doc "状態ごとの件数（未着手 = `nil`）。"
  @spec counts() :: %{atom() => non_neg_integer()}
  def counts do
    by_state =
      from(a in followed_remote(),
        group_by: a.backfill_state,
        select: {a.backfill_state, count(a.id, :distinct)}
      )
      |> AccountRepo.all()
      |> Map.new()

    %{
      untouched: Map.get(by_state, nil, 0),
      pending: Map.get(by_state, @pending, 0),
      running: Map.get(by_state, @running, 0),
      done: Map.get(by_state, @done, 0),
      failed: Map.get(by_state, @failed, 0)
    }
  end

  @doc """
  gov の「様子」が読む形(`GET /api/admin/backfill`)。状態ごとの件数と、
  まだ取り終えていない相手。取り終えた相手は数だけで、名前は並べない
  (見て手を打つことが無いので)。普通の map だけで返す(api ノードへ RPC で渡る)。
  """
  @spec progress() :: %{counts: map(), unfinished: [map()]}
  def progress, do: progress_of(list(), counts())

  @unfinished_shown 200

  @doc false
  # progress/0 の形づくり。DB に触らない。
  def progress_of(accounts, counts) do
    unfinished =
      accounts
      |> Enum.reject(&(&1.backfill_state == @done))
      |> Enum.take(@unfinished_shown)
      |> Enum.map(fn a ->
        %{
          username: a.username,
          domain: a.domain,
          actor_uri: a.actor_uri,
          state: a.backfill_state || "untouched",
          mirrored: a.backfill_mirrored || 0,
          attempted_at: a.backfill_attempted_at,
          error: a.backfill_error
        }
      end)

    %{counts: counts, unfinished: unfinished}
  end

  defp mark(%Account{id: id}, state, opts) do
    AccountRepo.update_all(
      from(a in Account, where: a.id == ^id),
      set: [
        backfill_state: state,
        backfill_attempted_at: now(),
        backfill_mirrored: Keyword.get(opts, :mirrored, 0),
        backfill_error: Keyword.get(opts, :error)
      ]
    )

    :ok
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
