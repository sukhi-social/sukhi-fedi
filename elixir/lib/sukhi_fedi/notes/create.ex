# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Notes.Create do
  @moduledoc """
  The write path: creating notes (public/unlisted/followers statuses,
  DMs, polls, media attachment, reply/quote resolution) and deleting
  them. A write that federates enqueues its outbox event after the rows it
  is about (`SukhiFedi.Outbox` says what that holds).
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  import Ecto.Query

  alias SukhiFedi.Accounts
  alias Ecto.Multi
  alias SukhiFedi.Notes.{Ids, Parts, Read}
  alias SukhiFedi.{Notifications, Outbox, Repo}
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.{CleanupEntry, ConversationParticipant, Media, Note, Poll, PollOption}

  require Logger

  # 題の長さの上限(文字)。書く口でだけ見る。web-next の ARTICLE_TITLE_MAX と同じ数。
  @title_max 120

  @doc """
  Create a note and enqueue the `sns.outbox.note.created` event.

  One Ecto.Multi does the `notes` insert and then the `outbox` row: if the
  event cannot be written, the note is taken back. The two are not one
  atomic write (`SukhiFedi.Outbox`).
  """
  def create_note(attrs) do
    attrs = attrs |> maybe_extract_emojis() |> put_local_identity()

    Multi.new()
    |> Multi.insert(:note, Note.changeset(%Note{}, attrs))
    |> Outbox.enqueue_multi(
      :outbox_event,
      "sns.outbox.note.created",
      "note",
      & &1.note.id,
      fn %{note: note} ->
        %{
          note_id: note.id,
          account_id: note.account_id,
          visibility: SukhiFedi.Visibility.dump(note.visibility),
          content: Note.html(note),
          misskey_content: SukhiFedi.HTML.unescape(note.content),
          emojis: note.emojis || []
        }
      end
    )
    |> Repo.transaction()
    |> case do
      {:ok, %{note: note}} -> {:ok, Parts.load(note)}
      {:error, :note, %Ecto.Changeset{} = cs, _} -> {:error, {:validation, SukhiFedi.Changeset.errors(cs)}}
      {:error, _step, reason, _} -> {:error, reason}
    end
  end

  @doc """
  Create a status from Mastodon-shaped input.

  Translates:
    * `spoiler_text` → `cw`
    * `media_ids[]`  → checks the Media records are the same account's,
      puts them on the note (`media_ids`) and stamps `attached_at` in the
      same `Ecto.Multi`
    * `in_reply_to_id` → either a local Note id or an http(s) URI; in
      the URI case `Federation.NoteFetcher` mirrors the remote note
      first so we can store its `ap_id`
    * `quote_id` / `quoted_status_id` → `quote_of_ap_id` (same id/URI
      resolution as `in_reply_to_id`) — federates as a 引用ノート
    * `poll[options][]` (or JSON `poll: %{…}`) → inserts a Poll +
      PollOptions in the same transaction

  `visibility: "direct"` routes to a DM: `@user` / `@user@host`
  mentions are pulled from the text, resolved to recipient actors
  (WebFinger + shadow upsert on a remote miss), and the note federates
  via `sns.outbox.dm.created`. Returns `{:error, :dm_no_recipients}`
  when no mention resolves.

  `opts`:

    * `:note_id` — the id the new note takes, made beforehand by a caller that
      has to make the same note again after a crash (`ScheduledStatuses.PublishWorker`).
      Never from the client's params, which anyone can write.
  """
  @spec create_status(Account.t() | String.t(), map(), keyword()) ::
          {:ok, Note.t()} | {:error, atom() | {:validation, map()}}
  def create_status(account, params, opts \\ [])

  def create_status(%Account{id: aid}, params, opts), do: create_status(aid, params, opts)

  def create_status(account_id, params, opts) when is_uuid(account_id) do
    # 題の長さを見るのは、書く口のここ一か所。取り込む側(リモートの
    # Article)には掛けない ── よその題が長いからと、その投稿ごと
    # 落とすわけにはいかない。
    if title_too_long?(params[:title] || params["title"]) do
      {:error, {:validation, %{title: ["is too long (maximum is #{@title_max} characters)"]}}}
    else
      insert_status(account_id, params, opts[:note_id])
    end
  end

  # 題 ── 前後の空白を落とし、空なら「題なし」。
  defp normalize_title(t) when is_binary(t) do
    case String.trim(t) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_title(_), do: nil

  defp title_too_long?(t) do
    case normalize_title(t) do
      nil -> false
      title -> String.length(title) > @title_max
    end
  end

  defp truthy?(v), do: v not in [nil, false, "false", 0, "0", ""]

  # FEP-1b12: 投稿先のグループ(`audience`)を、書き込みの前に一度だけ決める。
  # 決まらなければ(入っていない・公開でない・モデレーターだけ…)ここで断る。
  defp insert_status(account_id, params, note_id) do
    visibility = normalize_visibility(params[:visibility] || params["visibility"] || "public")

    case resolve_post_audience(account_id, params, visibility) do
      {:ok, audience, audience_cc?} ->
        insert_status(account_id, params, visibility, audience, audience_cc?, note_id)

      {:error, _} = err ->
        err
    end
  end

  defp insert_status(account_id, params, visibility, audience, audience_cc?, note_id) do
    # deco 発の「連合に出さない」指定。notes.visibility は変えず
    # (公開のまま local API/timeline から普通に読める)、出前だけを
    # 止める。投稿にも保存する ── payload にだけ載せていたころは、
    # 作るときだけ止まって、編集・削除・backfill では外へ出ていた
    # (`Visibility.local_only?/1`)。フォームで来た `"false"` を真と読むと、
    # 公開の投稿が AP の URL から消えるので `truthy?/1` を通す。
    local_only? = truthy?(params[:local_only] || params["local_only"])

    # 長い文章として出すか(AP の `Article`)。notes には持たせない ──
    # `local_only` と同じで、連合の側にだけ効く上乗せ。
    # フォームで来た `"false"` / `"0"` を真と読まない(`!!` だとそう読む)。
    as_article? = truthy?(params[:as_article] || params["as_article"])

    if visibility == :direct do
      create_direct_status(account_id, params, note_id)
    else
      content = params[:status] || params["status"] || ""

      # 本文の @メンションは、これまで DM でしか実配達先に解決していな
      # かった(公開投稿は文字列のまま、フォロワー以外には届かない)。
      # ここで actor_uri のリストにして outbox へ渡す ── webfinger/actor
      # fetch はここ(書き込みの瞬間)で一度だけ。本人宛のセルフメンション
      # は除く。DM側と違い、公開投稿にとってメンションはあくまで添え物
      # ── 解決に失敗しても投稿そのものは通す(他の fetch 失敗時と同じ、
      # 「落ちたら諦める」の方針)。
      mention_actor_uris =
        try do
          content
          |> resolve_mention_recipients()
          |> Enum.reject(&(&1.account_id == account_id))
          |> Enum.map(& &1.actor_uri)
          |> Enum.uniq()
        rescue
          error ->
            Logger.warning("mention resolution failed, posting without it: #{Exception.message(error)}")
            []
        end

      attrs =
        %{
          account_id: account_id,
          content: content,
          # 題は掲示板（deco）から来る。Mastodon の status には無い欄で、
          # 取り込んだ Article と同じ `notes.title` に入る ── 題つきの
          # 投稿の置き場を二つ作らないため。
          title: normalize_title(params[:title] || params["title"]),
          cw: params[:spoiler_text] || params["spoiler_text"] || params[:cw] || params["cw"],
          sensitive: params[:sensitive] || params["sensitive"] || false,
          visibility: visibility,
          audience: audience,
          local_only: local_only?,
          # 連合にだけ要って、投稿の他の欄からは出せないもの。投稿と一緒に
          # 書いておけば、outbox の行が書けずに終わった投稿も、同じ event を
          # 後から作り直せる(`Outbox.CatchUp`)。
          federation: %{
            "mention_actor_uris" => mention_actor_uris,
            "as_article" => as_article?,
            "audience_cc" => audience_cc?
          }
        }
        |> resolve_in_reply_to(params)
        |> resolve_quote(params)
        |> maybe_extract_emojis()
        |> put_local_identity(note_id)

      media_ids = list_media_ids(params)
      media = attachment_descriptors(media_ids, account_id)
      # 親の書いた人は書く前に読む: payload は書き込みの途中で作られる。
      reply_author_id = reply_author_id(attrs[:in_reply_to_ap_id])

      # 添付の順番と親の書いた人も残す: store は添付の順番を持たず、
      # 親はあとで消えるかもしれない。
      attrs =
        Map.update!(attrs, :federation, fn f ->
          Map.merge(f, %{"media_ids" => media_ids, "in_reply_to_author_id" => reply_author_id})
        end)

      # 画像だけの投稿: 本文が空でも、添付があれば通す。添付が自分のもの
      # かは `attach_media` が同じ transaction の中で確かめる。
      Multi.new()
      |> attach_media(media_ids, account_id, attrs, allow_blank_content: media_ids != [])
      |> attach_poll(params)
      |> Outbox.enqueue_multi(
        :outbox_event,
        "sns.outbox.note.created",
        "note",
        & &1.note.id,
        fn %{note: n} ->
          created_payload(n, media: media, in_reply_to_author_id: reply_author_id)
        end
      )
      |> Repo.transaction()
      |> case do
        {:ok, %{note: note}} ->
          maybe_request_quote(note)
          maybe_enqueue_preview(note)
          notify_local_mentions(note)
          {:ok, note |> Parts.load() |> Read.with_refs()}

        {:error, :note, %Ecto.Changeset{} = cs, _} ->
          {:error, {:validation, SukhiFedi.Changeset.errors(cs)}}

        {:error, :media_check, :not_owned, _} ->
          {:error, :media_not_owned}

        {:error, _step, reason, _} ->
          {:error, reason}
      end
    end
  end

  @doc """
  The payload of a local post's `sns.outbox.note.created` event, from the note as written. What
  the note's other fields cannot say comes from `federation`, which `create_status/3` writes
  with the note. `known:` takes what the writer already has, so nothing is read in the middle of
  its write: `:media` (the attachment descriptors) and `:in_reply_to_author_id`; without them
  they come from what `federation` kept (the attachments in the author's order, the reply's
  author as it was), or else from the note's `media_ids` and `in_reply_to_ap_id`. The one place this payload
  is made, so a catch-up (`Outbox.CatchUp`) sends what the post would have sent.
  """
  @spec created_payload(Note.t(), keyword()) :: map()
  def created_payload(%Note{} = n, known \\ []) do
    extras = n.federation || %{}

    %{
      note_id: n.id,
      account_id: n.account_id,
      visibility: SukhiFedi.Visibility.dump(n.visibility),
      # AP `content` is HTML, so the rendered form is what federates.
      content: Note.html(n),
      # Misskey's private content field is MFM/plain source, not HTML.
      misskey_content: SukhiFedi.HTML.unescape(n.content),
      # The content warning and sensitive flag are set by the author but
      # were never federated — remotes showed our CW'd / NSFW posts
      # unwarned. Carry them through to the outbound builder.
      cw: n.cw,
      sensitive: n.sensitive,
      media:
        Keyword.get_lazy(known, :media, fn ->
          ids = saved(extras, "media_ids", fn -> n.media_ids end) || []
          attachment_descriptors(ids, n.account_id)
        end),
      quote_of_ap_id: n.quote_of_ap_id,
      in_reply_to_ap_id: n.in_reply_to_ap_id,
      # 返信なら、その配達先は親の書いた人。配達側が親の URL から推測
      # しなくて済むように、ここで名指す(Misskey の `/notes/<id>` や
      # Pleroma の `/objects/<uuid>` は、URL に書いた人が出てこない)。
      in_reply_to_author_id:
        Keyword.get_lazy(known, :in_reply_to_author_id, fn ->
          saved(extras, "in_reply_to_author_id", fn -> reply_author_id(n.in_reply_to_ap_id) end)
        end),
      emojis: n.emojis || [],
      local_only: n.local_only == true,
      mention_actor_uris: extra(extras, "mention_actor_uris") || [],
      # 題と書いた人は、線の上でだけ本文の頭に添える(`Fedi.Builders`)。
      # ここの画面は題も名前ももう出しているので、保存する本文には
      # 入れない ── 同じことを二度書かせない。
      title: n.title,
      as_article: extra(extras, "as_article") == true,
      audience: n.audience,
      audience_cc: extra(extras, "audience_cc") == true,
      author_handle: author_handle(n),
      author_uri: author_uri(n)
    }
  end

  # The store may hand the map back with string or atom keys.
  defp extra(extras, key), do: saved(extras, key, fn -> nil end)

  # What `federation` kept under `key`, a kept nil included; `fallback` when it has no such key
  # (a note written before the key was).
  defp saved(extras, key, fallback) do
    atom = String.to_existing_atom(key)

    cond do
      Map.has_key?(extras, key) -> Map.get(extras, key)
      Map.has_key?(extras, atom) -> Map.get(extras, atom)
      true -> fallback.()
    end
  end

  # FEP-1b12 group posting. `group_id` (the group's account id) is the client's
  # way in; a caller-supplied `audience` is checked the same way, so neither
  # path can skip the membership and visibility rules. A local `audience` is
  # a deco board, which its own write path (`Deco.Posts`) has authorized.
  @spec resolve_post_audience(integer(), map(), SukhiFedi.Visibility.t()) ::
          {:ok, String.t() | nil, boolean()} | {:error, atom()}
  defp resolve_post_audience(account_id, params, visibility) do
    explicit = params[:audience] || params["audience"]
    group_ref = params[:group_id] || params["group_id"]

    cond do
      visibility == :direct and (present?(explicit) or present?(group_ref)) ->
        {:error, :group_visibility_mismatch}

      present?(group_ref) ->
        case with({:ok, gid} <- SukhiShared.Uuid.cast(group_ref), do: Accounts.get(gid)) do
          %Account{} = group -> validate_group_post(account_id, group, visibility)
          _ -> {:error, :group_not_found}
        end

      is_binary(explicit) and explicit != "" and not local_actor_uri?(explicit) ->
        case Accounts.by_actor_uri(explicit) do
          %Account{} = group -> validate_group_post(account_id, group, visibility)
          _ -> {:error, :group_not_found}
        end

      true ->
        {:ok, if(present?(explicit), do: explicit, else: nil), false}
    end
  end

  defp validate_group_post(_account_id, %Account{domain: nil}, _visibility),
    do: {:error, :not_remote}

  defp validate_group_post(account_id, %Account{} = group, visibility) do
    cond do
      visibility != :public ->
        {:error, :group_visibility_mismatch}

      group.actor_type not in [nil, "Group"] ->
        {:error, :not_group}

      group.group_posting_restricted_to_mods == true ->
        {:error, :group_posting_restricted}

      not accepted_member?(account_id, group.id) ->
        {:error, :group_membership_required}

      true ->
        {:ok, group.actor_uri, group.actor_type == "Group"}
    end
  end

  defp accepted_member?(account_id, group_id) do
    match?(
      %SukhiFedi.Views.GroupMembership{state: "accepted"},
      Repo.get_by(SukhiFedi.Views.GroupMembership, member_id: account_id, group_id: group_id)
    )
  end

  defp local_actor_uri?(uri), do: SukhiFedi.AP.Instructions.Extract.own_host?(uri)
  defp present?(value), do: value not in [nil, ""]

  defp group_audience?(audience) when is_binary(audience) do
    match?(%Account{actor_type: "Group"}, Accounts.by_actor_uri(audience))
  end

  defp group_audience?(_), do: false

  @doc """
  Re-deliver a note to our followers as an `Update(Note)` (FEP-044f).

  Called when a quote authorization lands (`Accept`) or is withdrawn
  (`Reject`) so already-delivered copies refresh the inline quote.
  Best-effort: a missing note is a no-op.
  """
  def enqueue_update(note_id) do
    case Repo.get(Note, note_id) do
      %Note{} = note ->
        if SukhiFedi.Visibility.local_only?(note), do: :ok, else: do_enqueue_update(note)

      nil ->
        :ok
    end
  end

  defp do_enqueue_update(%Note{} = note) do
    note = Parts.load(note, [:media])

    Outbox.enqueue("sns.outbox.note.updated", "note", to_string(note.id), %{
      note_id: note.id,
      # a note imported from before UUIDv7 keeps its old address
      ap_id: note.ap_id,
      account_id: note.account_id,
      # Without this the Update went to relays and to Public even for a
      # followers-only note (`Fedi.Builders`, `Handlers.Notes.relays_for/1`).
      visibility: SukhiFedi.Visibility.dump(note.visibility),
      content: Note.html(note),
      misskey_content: SukhiFedi.HTML.unescape(note.content),
      cw: note.cw,
      sensitive: note.sensitive,
      published: DateTime.to_iso8601(note.published_at),
      media: SukhiFedi.AP.MediaSerialize.descriptors(note.media),
      quote_of_ap_id: note.quote_of_ap_id,
      quote_authorization_ap_id: note.quote_authorization_ap_id,
      in_reply_to_ap_id: note.in_reply_to_ap_id,
      audience: note.audience,
      audience_cc: group_audience?(note.audience),
      emojis: note.emojis || []
    })
  end

  # FEP-044f: when we quote a *remote* post, ask its author for approval
  # (a `QuoteRequest`) so the quote can render inline — not just as a
  # legacy link — on their server and their followers'. A local quote
  # needs no request. The quoted note was mirrored during `resolve_quote`,
  # so its author's inbox is already on hand.
  defp maybe_request_quote(%Note{quote_of_ap_id: q, id: note_id, account_id: account_id})
       when is_binary(q) do
    if Ids.local_note_id_from_uri(q) do
      :ok
    else
      case quoted_author_inbox(q) do
        nil ->
          :ok

        inbox ->
          Outbox.enqueue("sns.outbox.quote.requested", "note", to_string(note_id), %{
            note_id: note_id,
            account_id: account_id,
            quote_of_ap_id: q,
            target_inbox: inbox
          })
      end
    end
  end

  defp maybe_request_quote(_), do: :ok

  # FEP-8967: if the post carries an external link, fetch a preview card
  # for it in the background. Off in tests; a no-op when there's no link.
  defp maybe_enqueue_preview(%Note{id: id, content: content}) do
    with true <- SukhiFedi.PreviewCards.enabled?(),
         url when is_binary(url) <-
           SukhiFedi.PreviewCards.first_link(content, SukhiFedi.Config.domain!()) do
      %{note_id: id, url: url}
      |> SukhiFedi.PreviewCards.Worker.new()
      |> then(&Oban.insert(SukhiFedi.Oban, &1))
    end

    :ok
  end

  defp maybe_enqueue_preview(_), do: :ok

  defp quoted_author_inbox(quote_ap_id) do
    case Repo.get_by(Note, ap_id: quote_ap_id) do
      %Note{account_id: aid} ->
        case Accounts.get(aid) do
          %Account{inbox_url: inbox} when is_binary(inbox) and inbox != "" -> inbox
          %Account{actor_uri: uri} when is_binary(uri) and uri != "" -> uri <> "/inbox"
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # `visibility: "direct"` path of `create_status/2`. Mentions are
  # resolved to recipients, split into local vs remote: local recipients
  # are delivered in-process (a `conversation_participants` row — they
  # read the sender's single note through the conversation), remote ones
  # federate via `sns.outbox.dm.created`. The note carries a
  # `conversation_ap_id` (its own AP id for a new thread, the parent's
  # for a reply) so the federated `context` threads on the other side and
  # the DM shows up in everyone's `/api/v1/conversations`. Hashtags and
  # polls are skipped — a DM is private and point-to-point.
  defp create_direct_status(account_id, params, note_id) do
    content = params[:status] || params["status"] || ""

    with {:ok, _sender} <- SukhiFedi.Accounts.get_account(account_id),
         recipients when recipients != [] <- resolve_mention_recipients(content) do
      remote_uris = for r <- recipients, not r.local?, do: r.actor_uri

      base_attrs =
        %{
          account_id: account_id,
          content: content,
          cw: params[:spoiler_text] || params["spoiler_text"] || params[:cw] || params["cw"],
          sensitive: params[:sensitive] || params["sensitive"] || false,
          visibility: :direct
        }
        |> resolve_in_reply_to(params)
        |> maybe_extract_emojis()
        |> put_local_identity(note_id)

      # A new thread is named by its first note's own AP id; a reply keeps its parent's.
      cid = reply_parent_conversation(params) || base_attrs[:ap_id]
      base_attrs = Map.put(base_attrs, :conversation_ap_id, cid)
      media_ids = list_media_ids(params)

      Multi.new()
      |> attach_media(media_ids, account_id, base_attrs)
      |> Multi.run(:dm, fn _repo, %{note: note} ->
        # Record every participant so the conversation's `accounts` is
        # complete (remote recipients have shadow accounts too). The
        # sender's own row stays read; a local recipient is unread;
        # remote rows just exist for the `accounts` list (their unread
        # flag is never read here).
        #
        # A self-mention (Clips: you're both sender and sole recipient)
        # would otherwise upsert your own row twice in this same
        # transaction — read (as sender), then immediately unread (as a
        # "local recipient" who happens to be you) — since both target
        # the same (cid, account_id) row and the upsert keeps the
        # last write. Every message you post to yourself flipped the
        # conversation back to unread the instant you sent it.
        upsert_participant(cid, account_id, false)

        Enum.each(recipients, fn r ->
          unread = r.local? and r.account_id != account_id
          upsert_participant(cid, r.account_id, unread)
        end)

        {:ok, note}
      end)
      |> maybe_enqueue_dm(remote_uris, attachment_descriptors(media_ids, account_id))
      |> Repo.transaction()
      |> case do
        {:ok, %{dm: note}} ->
          notify_local_mentions(note)
          {:ok, note |> Parts.load() |> Read.with_refs()}

        {:error, :note, %Ecto.Changeset{} = cs, _} ->
          {:error, {:validation, SukhiFedi.Changeset.errors(cs)}}

        {:error, :media_check, :not_owned, _} ->
          {:error, :media_not_owned}

        {:error, _step, reason, _} ->
          {:error, reason}
      end
    else
      {:error, :not_found} -> {:error, :account_not_found}
      [] -> {:error, :dm_no_recipients}
    end
  end

  # Only federate when there's a remote recipient. A purely local DM has
  # no inbox to POST to — its delivery is the participant rows above.
  defp maybe_enqueue_dm(multi, [], _media), do: multi

  defp maybe_enqueue_dm(multi, remote_uris, media) do
    Outbox.enqueue_multi(
      multi,
      :outbox_event,
      "sns.outbox.dm.created",
      "note",
      & &1.dm.id,
      fn %{dm: n} ->
        %{
          note_id: n.id,
          account_id: n.account_id,
          content: Note.html(n),
          misskey_content: SukhiFedi.HTML.unescape(n.content),
          media: media,
          recipient_actor_uris: remote_uris,
          in_reply_to_ap_id: n.in_reply_to_ap_id,
          conversation_ap_id: n.conversation_ap_id
        }
      end
    )
  end

  defp upsert_participant(conversation_ap_id, account_id, unread) do
    %ConversationParticipant{}
    |> ConversationParticipant.changeset(%{
      conversation_ap_id: conversation_ap_id,
      account_id: account_id,
      unread: unread
    })
    |> SukhiFedi.Views.Upsert.put([:conversation_ap_id, :account_id], {:replace, [:unread]})
  end

  # 線の上の引用ヘッダに添える、書いた人。ローカルの人だけを相手に
  # するので domain は自分のもの ── 取り込んだ note がここを通ることは
  # ない(出前は自分の投稿だけ)。
  defp author_handle(%Note{} = n) do
    case Accounts.get(n.account_id) do
      %Account{username: u} -> "@#{u}@#{SukhiFedi.Config.domain!()}"
      nil -> nil
    end
  end

  defp author_uri(%Note{} = n) do
    case Accounts.get(n.account_id) do
      %Account{username: u} -> SukhiFedi.AP.ActorJson.actor_uri(u)
      nil -> nil
    end
  end

  # A DM reply inherits the parent's conversation so the whole thread
  # shares one `conversation_ap_id`. Resolved straight from the reply
  # target (a local note id or a remote note's AP URI). Falls back to a
  # new thread on a miss.
  defp reply_parent_conversation(params) do
    case params[:in_reply_to_id] || params["in_reply_to_id"] do
      nil -> nil
      id -> parent_note_conversation(id)
    end
  end

  defp parent_note_conversation(id) when is_binary(id) do
    query =
      if String.starts_with?(id, "http") do
        from(n in Note, where: n.ap_id == ^id, select: n.conversation_ap_id)
      else
        case Ids.parse_id(id) do
          nil -> nil
          nid -> from(n in Note, where: n.id == ^nid, select: n.conversation_ap_id)
        end
      end

    query && Repo.one(query)
  end

  defp parent_note_conversation(_), do: nil

  # Pull `@user` / `@user@host` handles from the note text and resolve
  # each to a recipient. The negative lookbehind keeps email addresses
  # from matching. Unresolvable handles are dropped. Each entry carries
  # whether the account is local, so the caller can split in-process
  # delivery from federation.
  @mention_re ~r/(?<![\w])@([\w]+)(?:@([\w.\-]+))?/
  @max_mentions 20

  @doc """
  Tell the local people this note named.

  This did not exist. `mention` notifications were created in exactly one
  place — `AP.Instructions.Mirror`, where a note arriving *from another
  server* is taken in — and its own comment notes that DMs never reach it.
  So nothing written here ever notified anybody: not a DM, not a public
  post naming a neighbour. A hundred messages in one conversation and not
  one `mention` row behind them.

  It went unnoticed because the thread shows its own messages regardless,
  and because the direct-tier count and Web Push both read the
  notification table — a pipe can be built end to end and stay silent
  when nothing upstream ever pours into it.

  Best-effort and after the commit: a notification that fails must never
  fail the post it was about.
  """
  def notify_local_mentions(%Note{} = note) do
    for account_id <- local_mentioned_ids(note.content),
        account_id != note.account_id do
      Notifications.create(%{
        account_id: account_id,
        from_account_id: note.account_id,
        note_id: note.id,
        kind: "mention"
      })
    end

    :ok
  rescue
    error ->
      Logger.warning("mention notify failed for note #{note.id}: #{Exception.message(error)}")
      :ok
  end

  # Local accounts named in the body. **No remote resolution here** —
  # `resolve_mention_recipients/1` WebFingers unknown handles so it can
  # address them, which is right for delivery and wrong for this: a
  # notification is only ever for someone who lives here, and a synchronous
  # fetch to an attacker-named host on every post is a door we don't need
  # to open twice.
  @doc false
  def local_mentioned_ids(content) when is_binary(content) do
    our = SukhiFedi.Config.domain!() |> String.split(":") |> hd()

    @mention_re
    |> Regex.scan(content)
    |> Enum.flat_map(fn
      # A bare `@name`, or `@name@our-own-domain` — both mean someone here.
      [_, user, host] when host == "" or host == our -> [user]
      [_, user] -> [user]
      _ -> []
    end)
    |> Enum.uniq()
    |> Enum.take(@max_mentions)
    |> Enum.flat_map(fn username ->
      case SukhiFedi.Accounts.by_local_username(username) do
        %Account{id: id} -> [id]
        _ -> []
      end
    end)
  end

  def local_mentioned_ids(_), do: []

  defp resolve_mention_recipients(content) when is_binary(content) do
    domain = SukhiFedi.Config.domain!()

    @mention_re
    |> Regex.scan(content)
    |> Enum.map(fn
      [_, user, host] when host != "" -> "#{user}@#{host}"
      [_, user | _] -> user
    end)
    |> Enum.uniq()
    # Cap the fan-out: each unknown remote handle triggers a synchronous
    # WebFinger + actor fetch to an attacker-chosen host, so an unbounded
    # mention list is an amplification/DoS vector.
    |> Enum.take(@max_mentions)
    |> Enum.flat_map(fn handle ->
      case SukhiFedi.Accounts.lookup_by_acct(handle, resolve: true) do
        {:ok, %Account{} = account} ->
          [
            %{
              actor_uri: recipient_actor_uri(account, domain),
              account_id: account.id,
              local?: is_nil(account.domain)
            }
          ]

        _ ->
          []
      end
    end)
    |> Enum.uniq_by(& &1.actor_uri)
  end

  defp resolve_mention_recipients(_), do: []

  defp recipient_actor_uri(%Account{actor_uri: uri}, _domain) when is_binary(uri), do: uri
  defp recipient_actor_uri(%Account{username: u}, domain), do: "https://#{domain}/users/#{u}"

  # Optional poll block. Mastodon shape:
  #   poll[options][]=A&poll[options][]=B&poll[expires_in]=3600&poll[multiple]=false
  # JSON clients send `"poll": {"options": [...], ...}`. We accept
  # both; missing means "no poll", invalid means a Multi error so
  # the whole transaction rolls back.
  defp attach_poll(multi, params) do
    case extract_poll(params) do
      nil ->
        multi

      %{options: [_, _ | _] = options, expires_in: ein, multiple: multiple} ->
        expires_at =
          if is_integer(ein) and ein > 0 do
            DateTime.utc_now()
            |> DateTime.add(ein, :second)
            |> DateTime.truncate(:second)
          end

        multi
        |> Multi.insert(:poll, fn %{note: note} ->
          Poll.for_note(note, %{multiple: !!multiple, expires_at: expires_at})
        end)
        |> Multi.run(:poll_options, fn repo, %{poll: poll} ->
          options
          |> Enum.with_index()
          |> Enum.map(fn {title, idx} ->
            {:insert, {{:option, idx}, PollOption.for_poll(poll, %{title: title, position: idx})}}
          end)
          |> repo.write_batch()
        end)

      _ ->
        Multi.error(multi, :poll_invalid, :poll_needs_two_options)
    end
  end

  defp extract_poll(params) do
    opts =
      params[:poll] || params["poll"] ||
        params["poll[options][]"] || params[:poll_options] ||
        nil

    case opts do
      nil ->
        nil

      list when is_list(list) ->
        %{
          options: clean_options(list),
          expires_in: Ids.parse_int(params["poll[expires_in]"]),
          multiple: parse_bool(params["poll[multiple]"])
        }

      %{} = map ->
        %{
          options: clean_options(map["options"] || map[:options] || []),
          expires_in: Ids.parse_int(map["expires_in"] || map[:expires_in]),
          multiple: parse_bool(map["multiple"] || map[:multiple])
        }

      _ ->
        nil
    end
  end

  defp clean_options(list) when is_list(list) do
    list
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp clean_options(_), do: []

  defp parse_bool(true), do: true
  defp parse_bool(false), do: false
  defp parse_bool("true"), do: true
  defp parse_bool("1"), do: true
  defp parse_bool(_), do: false

  defp resolve_in_reply_to(attrs, params) do
    case params[:in_reply_to_id] || params["in_reply_to_id"] do
      nil ->
        attrs

      id ->
        case resolve_in_reply_to_ap_id(id) do
          nil -> attrs
          ap_id -> Map.put(attrs, :in_reply_to_ap_id, ap_id)
        end
    end
  end

  # Three shapes accepted:
  #   1. A local Note id — its AP id (`Ids.note_ap_id/1`).
  #   2. An http(s) URI for a remote note already mirrored locally
  #      (`notes.ap_id` match) — return as-is.
  #   3. An http(s) URI we've never seen — fetch + mirror via
  #      `Federation.NoteFetcher`, then return the mirrored ap_id.
  #
  # On any fetch error we return nil rather than failing the whole
  # status-create so the user's reply still posts (just without the
  # threading link).
  defp resolve_in_reply_to_ap_id(id) when is_binary(id) do
    cond do
      String.starts_with?(id, "http://") or String.starts_with?(id, "https://") ->
        case SukhiFedi.Federation.NoteFetcher.fetch_and_mirror(id) do
          {:ok, %Note{ap_id: ap_id}} when is_binary(ap_id) -> ap_id
          _ -> nil
        end

      true ->
        case Ids.parse_id(id) do
          nil -> nil
          nid -> Ids.note_ap_id(nid)
        end
    end
  end

  defp resolve_in_reply_to_ap_id(_), do: nil

  # The account that wrote the note this one answers, or nil (no parent, or
  # one we hold no copy of).
  defp reply_author_id(ap_id) when is_binary(ap_id) do
    case Repo.get_by(Note, ap_id: ap_id) do
      %Note{account_id: id} -> id
      nil -> nil
    end
  end

  defp reply_author_id(_), do: nil

  # `quote_id` / `quoted_status_id` → `quote_of_ap_id`. A Mastodon
  # client quoting a note is the caller for the outbound 引用ノート
  # plumbing. On any resolution miss we drop the quote rather than
  # failing the post.
  defp resolve_quote(attrs, params) do
    case params[:quote_id] || params["quote_id"] ||
           params[:quoted_status_id] || params["quoted_status_id"] do
      nil ->
        attrs

      id ->
        case quote_ap_id(id) do
          nil -> attrs
          ap_id -> Map.put(attrs, :quote_of_ap_id, ap_id)
        end
    end
  end

  # A quote target is an http(s) URI (fetched + mirrored on a miss) or
  # a Note id here.
  defp quote_ap_id(id) when is_binary(id) do
    if String.starts_with?(id, "http://") or String.starts_with?(id, "https://") do
      case SukhiFedi.Federation.NoteFetcher.fetch_and_mirror(id) do
        {:ok, %Note{ap_id: ap_id}} when is_binary(ap_id) -> ap_id
        _ -> nil
      end
    else
      case Ids.parse_id(id) do
        nil -> nil
        nid -> Ids.note_ap_id(nid)
      end
    end
  end
  defp quote_ap_id(_), do: nil

  # AP `attachment` descriptors for the outbox event, kept in `media_ids`
  # order so the receiving server shows the gallery the way the author
  # laid it out. The rows already exist (uploaded earlier); ownership is
  # re-checked inside the transaction by `attach_media/3`.
  defp attachment_descriptors([], _account_id), do: []

  defp attachment_descriptors(media_ids, account_id) do
    by_id = Repo |> owned_media(media_ids, account_id) |> Map.new(&{&1.id, &1})

    media_ids
    |> Enum.map(&Map.get(by_id, &1))
    |> Enum.reject(&is_nil/1)
    |> SukhiFedi.AP.MediaSerialize.descriptors()
  end

  defp list_media_ids(params) do
    raw =
      params[:media_ids] || params["media_ids"] || params["media_ids[]"] || []

    raw
    |> List.wrap()
    |> Enum.map(&Ids.parse_id/1)
    |> Enum.reject(&is_nil/1)
  end

  # The author's media among `media_ids`. They come from the client: one no record ever had is left
  # out before the query (the store refuses it beside the owner condition), so it counts as not
  # owned.
  defp owned_media(repo, media_ids, account_id) do
    known = Enum.filter(media_ids, &SukhiFedi.Views.Ids.held?/1)
    repo.all(from(m in Media, where: m.id in ^known and m.account_id == ^account_id))
  end

  # Writes the note (`:note`) with the media it names. The media must be the author's: checked in
  # the same transaction, before the note is written; then each is stamped `attached_at`, so
  # later `update_media/3` calls are refused.
  defp attach_media(multi, media_ids, account_id, attrs, opts \\ [])

  defp attach_media(multi, [], _account_id, attrs, opts),
    do: Multi.insert(multi, :note, Note.changeset(%Note{}, attrs, opts))

  defp attach_media(multi, media_ids, account_id, attrs, opts) do
    multi
    |> Multi.run(:media_check, fn repo, _changes ->
      owned = repo |> owned_media(media_ids, account_id) |> Enum.map(& &1.id)

      if MapSet.equal?(MapSet.new(owned), MapSet.new(media_ids)) do
        {:ok, owned}
      else
        {:error, :not_owned}
      end
    end)
    |> Multi.insert(:note, Note.changeset(%Note{}, Map.put(attrs, :media_ids, media_ids), opts))
    |> Multi.run(:media_attached, fn repo, _changes ->
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      {n, _} =
        repo.update_all(
          from(m in Media, where: m.id in ^media_ids and is_nil(m.attached_at)),
          set: [attached_at: now]
        )

      {:ok, n}
    end)
  end

  # A note written here gets its id and AP id before it is written (`Ids.new_local/1`).
  defp put_local_identity(attrs, note_id \\ nil) do
    account_id = attrs[:account_id] || attrs["account_id"]

    case Ids.new_local(account_id, note_id) do
      nil -> attrs
      identity -> Map.merge(attrs, keyed_like(attrs, identity))
    end
  end

  # `attrs` of one kind of key only: a cast refuses a map with both.
  defp keyed_like(attrs, identity) do
    if is_map_key(attrs, "account_id"),
      do: Map.new(identity, fn {key, value} -> {Atom.to_string(key), value} end),
      else: identity
  end

  @doc """
  Delete a note. Owner-checked: returns `{:error, :forbidden}` if the
  caller doesn't own the note.

  Emits `sns.outbox.note.deleted` carrying the AP id so federated
  peers can scrub their cached copies.
  """
  @spec delete_note(Account.t() | String.t(), String.t()) ::
          {:ok, Note.t()} | {:error, :not_found | :forbidden}
  def delete_note(%Account{id: aid}, note_id), do: delete_note(aid, note_id)

  def delete_note(account_id, note_id) when is_uuid(account_id) do
    case Ids.parse_id(note_id) do
      nil ->
        {:error, :not_found}

      n ->
        case Repo.get(Note, n) do
          nil ->
            {:error, :not_found}

          %Note{account_id: ^account_id} = note ->
            do_delete(note)

          %Note{} ->
            {:error, :forbidden}
        end
    end
  end

  defp do_delete(%Note{} = note) do
    Multi.new()
    |> Multi.delete(:note, note)
    |> enqueue_note_delete(note)
    |> Repo.transaction()
    |> case do
      {:ok, %{note: deleted}} -> {:ok, deleted}
      {:error, _step, reason, _} -> {:error, reason}
    end
  end

  @doc """
  Hard-delete a local note for self-cleanup: remove the row (and its media
  via cascade), append the cleanup ledger row recording its birth + deletion,
  and enqueue the **same** federated `Delete(Note)` a manual delete sends, so
  remote peers forget it. All three ride one `Ecto.Multi` so the Delete is
  never lost (transactional outbox; the irreversible-loss discipline).

  `now`/`reason` are passed by the caller so a batch shares one timestamp.
  Idempotent: a note that is already gone returns `:noop` without hitting the
  DB, so a retried Oban batch converges safely.
  """
  @spec delete_note_for_cleanup(Note.t(), DateTime.t(), String.t() | nil) ::
          {:ok, Note.t()} | {:noop, nil} | {:error, term()}
  def delete_note_for_cleanup(%Note{} = note, %DateTime{} = now, reason) do
    Multi.new()
    |> Multi.delete(:note, note)
    |> Multi.insert(
      :ledger,
      CleanupEntry.changeset(%CleanupEntry{}, %{
        account_id: note.account_id,
        note_id: note.id,
        note_created_at: note.registered_at,
        deleted_at: now,
        reason: reason
      })
    )
    |> enqueue_note_delete(note)
    |> Repo.transaction()
    |> case do
      {:ok, %{note: deleted}} -> {:ok, deleted}
      {:error, _step, failed, _} -> {:error, failed}
    end
  end

  # The one federated-Delete enqueue, shared by hard delete and soft archive.
  # The delivery node's `handle_note_deleted` needs only account_id + ap_id;
  # it never re-reads the row, so a kept-but-archived row federates its
  # Delete identically.
  # A note kept on this server never went out, so there is nothing for a
  # peer to forget: no Delete is queued for it.
  defp enqueue_note_delete(multi, %Note{} = note) do
    if SukhiFedi.Visibility.local_only?(note),
      do: multi,
      else: do_enqueue_note_delete(multi, note)
  end

  defp do_enqueue_note_delete(multi, %Note{} = note) do
    ap_id = note.ap_id

    Outbox.enqueue_multi(
      multi,
      :outbox_event,
      "sns.outbox.note.deleted",
      "note",
      fn _ -> note.id end,
      fn _ ->
        # `visibility` says whether relays had the note (`Handlers.Notes.relays_for/1`)
        %{
          note_id: note.id,
          ap_id: ap_id,
          account_id: note.account_id,
          visibility: SukhiFedi.Visibility.dump(note.visibility)
        }
      end
    )
  end

  defp maybe_extract_emojis(attrs) do
    case attrs[:emojis] || attrs["emojis"] do
      list when is_list(list) and list != [] ->
        attrs

      _ ->
        content = attrs[:content] || attrs["content"] || ""
        cw = attrs[:cw] || attrs["cw"] || ""
        title = attrs[:title] || attrs["title"] || ""
        text = "#{title} #{cw} #{content}"

        case SukhiFedi.CustomEmojis.extract_from_text(text) do
          [] -> attrs
          emojis -> Map.put(attrs, :emojis, emojis)
        end
    end
  end

  # What the client sent (a string from the API, an atom from inside this app) as our atom.
  # Mastodon's "private" is our :followers; anything else unknown posts in public, as before.
  defp normalize_visibility("private"), do: :followers
  defp normalize_visibility(v), do: SukhiFedi.Visibility.cast(v) || :public
end
