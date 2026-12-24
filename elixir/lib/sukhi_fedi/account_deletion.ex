# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AccountDeletion do
  @moduledoc """
  Closing an account — as easy as opening one.

  The decisions (docs/MUZAI_NO_SHICHISE.md §房舎施):

    * **One day's grace.** `request/1` books the closing for 24
      hours later. Until then the owner can `cancel/1` by signing in; nothing
      is sent to the fediverse during the grace.
    * **A mail at both ends** — when it is booked and when it is done — to
      the verified address, if there is one.
    * **The handle is retired for good.** The `accounts` row is kept with
      `deleted_at` set, so the local-username unique index refuses the name
      forever, to everyone. Every personal column is blanked.

  `finish_step/1` (driven by `AccountDeletion.Worker`) does the closing in
  small steps: first the account stops being usable (credentials, sessions,
  tokens, profile gone, in one transaction), then the rest of what it keeps
  (bookmarks, mutes, drafts, …) is removed, then its notes go in batches —
  each through the same `Notes.Create.delete_note_for_cleanup/3` that
  self-cleanup uses, so every `Delete(Note)` federates — and last one
  actor `Delete`, enqueued with the "finished" mark in one transaction.

  Follow records are kept on purpose: the actor `Delete` is fanned out to
  the followers' inboxes *after* this runs, and reads them. Once it is
  queued for every inbox, the delivery node asks the store to erase what the
  account made (`SukhiShared.Store.erase_account/1`); its name record stays
  as a tombstone.
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  import Ecto.Query

  alias SukhiFedi.Accounts
  alias SukhiFedi.{AccountRepo, Mailer, OAuth, Outbox, Repo}
  alias SukhiFedi.Notes.Create
  alias SukhiFedi.Schema.{Account, AccountDeletion}
  alias SukhiFedi.Views.Note

  @grace_seconds 86_400
  @batch 50

  @spec grace_seconds() :: pos_integer()
  def grace_seconds, do: @grace_seconds

  @doc "The live request for this account, or `nil`."
  @spec pending(Account.t() | Ecto.UUID.t()) :: AccountDeletion.t() | nil
  def pending(%Account{id: id}), do: pending(id)

  def pending(account_id) when is_uuid(account_id) do
    AccountRepo.one(from(d in live(), where: d.account_id == ^account_id, limit: 1))
  end

  @doc """
  Book the closing for one day from `now`. Asking again while one is
  booked returns the booking as it is (the clock is not pushed back).
  `{:ok, nil}` when it was taken back before this call could read it:
  there is no booking, and none is made again.
  """
  @spec request(Account.t(), DateTime.t()) ::
          {:ok, AccountDeletion.t() | nil} | {:error, :closed | :remote}
  def request(account, now \\ now())

  def request(%Account{deleted_at: %DateTime{}}, _now), do: {:error, :closed}
  def request(%Account{domain: d}, _now) when is_binary(d), do: {:error, :remote}

  def request(%Account{id: id} = account, %DateTime{} = now) do
    case pending(id) do
      %AccountDeletion{} = d ->
        {:ok, d}

      nil ->
        row = %AccountDeletion{
          account_id: id,
          requested_at: now,
          scheduled_for: DateTime.add(now, @grace_seconds, :second)
        }

        # The id is made here, so a lost race still comes back with one. What
        # is stored says whose row it is; only the one that wrote it mails.
        {:ok, mine} = AccountRepo.insert(row, on_conflict: :nothing)

        case pending(id) do
          %AccountDeletion{id: stored_id} = stored when stored_id == mine.id ->
            mail_requested(account, stored)
            {:ok, stored}

          stored ->
            {:ok, stored}
        end
    end
  end

  @doc "Take the request back. Only possible before the work has started."
  @spec cancel(Account.t(), DateTime.t()) :: :ok | {:error, :none | :started}
  def cancel(%Account{id: id}, now \\ now()) do
    case pending(id) do
      nil ->
        {:error, :none}

      %AccountDeletion{started_at: %DateTime{}} ->
        {:error, :started}

      %AccountDeletion{} = d ->
        {1, _} =
          AccountRepo.update_all(from(x in AccountDeletion, where: x.id == ^d.id),
            set: [cancelled_at: now]
          )

        :ok
    end
  end

  @doc "Requests whose day is up (or that are already under way)."
  @spec due(DateTime.t()) :: [AccountDeletion.t()]
  def due(now \\ now()) do
    AccountRepo.all(
      from(d in live(),
        where: d.scheduled_for <= ^now or not is_nil(d.started_at),
        order_by: d.id
      )
    )
  end

  @doc """
  One step of the closing. `:more` means call again; `:done` means the
  account is closed and the actor `Delete` is queued.
  """
  @spec finish_step(AccountDeletion.t(), DateTime.t()) :: :more | :done | {:error, term()}
  def finish_step(%AccountDeletion{} = d, now \\ now()) do
    d = AccountRepo.get!(AccountDeletion, d.id)

    cond do
      d.finished_at != nil or d.cancelled_at != nil -> :done
      d.started_at == nil -> start(d, now)
      true -> next_notes_or_finish(d, now)
    end
  end

  # ── steps ────────────────────────────────────────────────────────────────

  # The account stops being usable *now*: the sign-in rows, the personal
  # columns and the started mark are one transaction. The rows it keeps
  # elsewhere are removed after it, and again before every later step, so a
  # stop in between is made up. The address is read first (the mail is sent
  # to it afterwards) and then blanked.
  defp start(%AccountDeletion{} = d, now) do
    account = Accounts.get!(d.account_id)
    email = if account.email_verified_at, do: account.email

    AccountRepo.transaction(fn ->
      AccountRepo.update_all(from(x in AccountDeletion, where: x.id == ^d.id), set: [started_at: now])
      # revoked before the rows go: a Matrix device's homeserver hears of it from there
      OAuth.revoke_account_tokens(account.id)
      blank(account.id, now)
    end)

    clear_kept_rows(account.id)

    if is_binary(email), do: mail_done(email, account.username)
    :more
  end

  @sign_in_rows [
    SukhiFedi.Schema.Session,
    SukhiFedi.Schema.OauthAccessToken,
    SukhiFedi.Schema.OauthAuthorizationCode,
    SukhiFedi.Schema.WebauthnCredential,
    SukhiFedi.Schema.EmailCode
  ]

  @kept_rows [
    SukhiFedi.Views.PushSubscription,
    SukhiFedi.Views.Pin,
    SukhiFedi.Views.Bookmark,
    SukhiFedi.Views.Mute,
    SukhiFedi.Views.Block,
    SukhiFedi.Views.UserDomainBlock,
    SukhiFedi.Views.Draft,
    SukhiFedi.Views.Scheduled,
    SukhiFedi.Views.Marker,
    SukhiFedi.Views.Notification
  ]

  defp clear_kept_rows(account_id), do: delete_rows(Repo, @kept_rows, account_id)

  defp delete_rows(repo, schemas, account_id) do
    for schema <- schemas do
      repo.delete_all(from(r in schema, where: r.account_id == ^account_id))
    end
  end

  defp blank(account_id, now) do
    delete_rows(AccountRepo, @sign_in_rows, account_id)

    AccountRepo.update_all(from(a in Account, where: a.id == ^account_id),
      set: [
        deleted_at: now,
        email: nil,
        email_verified_at: nil,
        password_hash: nil,
        totp_secret: nil,
        totp_enabled_at: nil,
        summary: nil,
        summary_source: nil,
        fields: [],
        avatar_url: nil,
        banner_url: nil,
        avatar_decorations: [],
        location: nil,
        birthday: nil,
        aliases: [],
        quiet_until: nil,
        locked: false,
        discoverable: false,
        indexable: false
      ]
    )
  end

  defp next_notes_or_finish(%AccountDeletion{} = d, now) do
    clear_kept_rows(d.account_id)

    ids =
      Repo.all(
        from(n in Note,
          where: n.account_id == ^d.account_id,
          order_by: n.id,
          limit: ^@batch,
          select: n.id
        )
      )

    case ids do
      [] ->
        finish(d, now)

      ids ->
        Enum.each(ids, fn id ->
          case Repo.get(Note, id) do
            %Note{} = note -> Create.delete_note_for_cleanup(note, now, "account_deleted")
            nil -> :ok
          end
        end)

        :more
    end
  end

  defp finish(%AccountDeletion{} = d, now) do
    account = Accounts.get!(d.account_id)

    Ecto.Multi.new()
    |> Ecto.Multi.update_all(
      :mark,
      from(x in AccountDeletion, where: x.id == ^d.id),
      set: [finished_at: now]
    )
    |> Outbox.enqueue_multi(
      :outbox_event,
      "sns.outbox.actor.deleted",
      "account",
      fn _ -> account.id end,
      fn _ -> %{account_id: account.id, username: account.username} end
    )
    |> AccountRepo.transaction()
    |> case do
      {:ok, _} -> :done
      {:error, _, reason, _} -> {:error, reason}
    end
  end

  # ── mail ─────────────────────────────────────────────────────────────────

  defp mail_requested(%Account{email: email, email_verified_at: %DateTime{}, username: u}, d)
       when is_binary(email) do
    Mailer.deliver(email, "アカウントを閉じる、受けつけました", """
    @#{u} さん

    アカウントを閉じる、お願いを受けつけました。
    #{Calendar.strftime(d.scheduled_for, "%Y-%m-%d %H:%M")} (UTC) ごろ、閉じます。
    それまでは、ログインして、設定の「アカウントを閉じる」から、取り消せます。

    心当たりがないときも、同じ場所から取り消せます。
    閉じたあとは、ハンドル @#{u} は、だれも使えなくなります。

    sukhi
    """)
  end

  defp mail_requested(_account, _d), do: :ok

  defp mail_done(email, username) do
    Mailer.deliver(email, "アカウントを閉じました", """
    @#{username} さん

    アカウントを閉じました。投稿は消え、連合先のサーバにも「忘れて」とお願いを送りました。
    ハンドル @#{username} は、ずっと空けておきます。

    いままで、ここにいてくれて、ありがとう。
    また会えたら、うれしいです。

    sukhi
    """)
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp live do
    from(d in AccountDeletion, where: is_nil(d.cancelled_at) and is_nil(d.finished_at))
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
