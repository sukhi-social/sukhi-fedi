# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AP.Instructions.DMs do
  @moduledoc """
  Inbound DMs: a `Create(Note)` addressed without AS#Public. Records
  conversation participants for inbox queries and mirrors the note,
  authored by the sender.
  """

  import Ecto.Query

  alias SukhiFedi.AP.Instructions.{Extract, Resolve}
  alias SukhiFedi.AP.{Emojis, MediaIngest, Published}
  alias SukhiFedi.Repo
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.Note
  alias SukhiFedi.Views.ConversationParticipant

  @doc """
  Detect incoming DMs: Create activity wrapping a Note whose `to` doesn't
  include the AS#Public URI. Record conversation participants for inbox queries.

  Nothing is written until the letter is believed: a local account is
  addressed, and the note's id and its author both live on the sending
  actor's server (the one the inbox authenticated). Only then do the
  sender and the recipients join the conversation and the note get
  stored, so a letter that is refused leaves no participant behind, and
  no server can file a DM under another server's author.
  """
  def maybe_handle_dm(%{"type" => "Create", "object" => object, "actor" => actor_uri})
      when is_map(object) and is_binary(actor_uri) do
    # A DM has no Public and no `/followers` audience. Followers-only is
    # NOT a DM — `Mirror` stores it with `visibility: "followers"` — so
    # gate on the same `direct` verdict instead of "non-public", which
    # also matched followers-only and sent it down this path for nothing.
    authors = Extract.authors(object) ++ [actor_uri]

    with "direct" <- Extract.visibility_from(object, authors),
         [_ | _] = local_recipients <- local_recipients(object),
         true <- Extract.same_host?(object["id"], actor_uri),
         author_uri = Extract.extract_uri(object["attributedTo"]) || actor_uri,
         true <- Extract.same_host?(author_uri, actor_uri),
         %Account{} = sender <- resolve_dm_sender(author_uri) do
      conversation_ap_id = conversation_of(object, sender)

      # The note belongs to the sender, not the recipient: the sender
      # authors the stored note and joins the conversation so the
      # recipient sees who the DM is from.
      record_sender_participant(conversation_ap_id, sender)
      Enum.each(local_recipients, &record_participant(conversation_ap_id, &1))

      # Idempotent on the note's AP id, so re-delivery doesn't duplicate.
      save_inbound_dm_note(object, sender, conversation_ap_id)
    end

    :ok
  end

  def maybe_handle_dm(_), do: :ok

  defp local_recipients(object) do
    (object["to"] || [])
    |> Extract.normalize_collection()
    |> Enum.filter(&Extract.own_host?/1)
  end

  # A reply joins its parent's conversation first, so a thread stays
  # one conversation even when the origin omits a stable `context`
  # (Misskey-family servers do). Fall back to the AP thread id, then to
  # this note's own id as a brand-new thread's root.
  #
  # A letter only names a conversation; the name is the sender's word.
  # So it joins one that already has people in it only when the sender
  # is one of them, or any server could name someone else's conversation
  # and put its addressee (and its own note) in there. A conversation is
  # not bound to the sender's host instead: Mastodon names it with a
  # host-less `tag:` URI. A refused name starts a thread of its own.
  defp conversation_of(object, %Account{id: sender_id}) do
    named =
      dm_parent_conversation(Extract.extract_uri(object["inReplyTo"])) ||
        object["context"] || object["conversation"]

    if is_binary(named) and open_to?(named, sender_id), do: named, else: object["id"]
  end

  # Nobody in it yet (this letter starts it), or the sender is already in it.
  defp open_to?(conversation_ap_id, sender_id) do
    members =
      Repo.all(
        from(cp in ConversationParticipant,
          where: cp.conversation_ap_id == ^conversation_ap_id,
          select: cp.account_id
        )
      )

    members == [] or sender_id in members
  end

  # Resolve the `conversation_ap_id` of the note an inbound DM replies to,
  # so the reply threads with it. Every note keeps its AP id, ours and
  # mirrored ones alike. nil when there's no parent or we don't hold it.
  defp dm_parent_conversation(uri) when is_binary(uri) do
    Repo.one(from(n in Note, where: n.ap_id == ^uri, select: n.conversation_ap_id))
  end

  defp dm_parent_conversation(_), do: nil

  defp record_participant(conversation_ap_id, actor_uri) when is_binary(conversation_ap_id) do
    username = Extract.actor_username(actor_uri)

    account =
      if Extract.own_host?(actor_uri),
        do: SukhiFedi.Accounts.by_local_username(username),
        else: nil

    if account do
      # A received DM marks the local participant unread. Only local
      # accounts get a row (a remote sender has none); this path is the
      # remote→local receive, so the row being written is the recipient's.
      %ConversationParticipant{}
      |> ConversationParticipant.changeset(%{
        conversation_ap_id: conversation_ap_id,
        account_id: account.id,
        unread: true
      })
      |> SukhiFedi.Views.Upsert.put([:conversation_ap_id, :account_id], {:replace, [:unread]})
    end
  end

  defp record_participant(_, _), do: :ok

  # The sender authors the DM: `attributedTo`, or the Create's actor. nil
  # when we can't resolve or ingest them — then nothing is recorded rather
  # than mis-attributed to the recipient.
  defp resolve_dm_sender(uri) do
    case Resolve.resolve_or_ingest_actor(uri) do
      {:ok, %Account{} = account} -> account
      _ -> nil
    end
  end

  # The sender joins the conversation so it shows in the recipient's
  # `accounts` ("who is this from"). Their unread flag is irrelevant —
  # they don't read here — so it stays false.
  defp record_sender_participant(conversation_ap_id, %Account{id: account_id})
       when is_binary(conversation_ap_id) do
    %ConversationParticipant{}
    |> ConversationParticipant.changeset(%{
      conversation_ap_id: conversation_ap_id,
      account_id: account_id,
      unread: false
    })
    |> SukhiFedi.Views.Upsert.put([:conversation_ap_id, :account_id], {:replace, [:unread]})
  end

  defp record_sender_participant(_, _), do: :ok

  # Mirror the inbound DM into `notes`, authored by the sender. Keyed on
  # the note's AP id so threading resolves and re-delivery is a no-op: a
  # note we already hold fails the `ap_id` unique constraint (not
  # `on_conflict: :nothing`, whose skipped insert would still carry the id
  # the changeset made).
  defp save_inbound_dm_note(object, %Account{id: account_id}, conversation_ap_id) do
    attrs = %{
      "account_id" => account_id,
      "content" => object["content"] || "",
      "ap_id" => object["id"],
      "visibility" => "direct",
      "cw" => Extract.content_warning(object),
      "sensitive" => object["sensitive"] == true,
      "emojis" => Emojis.from_tag(object["tag"]),
      "conversation_ap_id" => conversation_ap_id,
      "in_reply_to_ap_id" => Extract.extract_uri(object["inReplyTo"]),
      # A DM can carry Misskey MFM source and a quote target just like a public
      # note; the columns exist, so keep them rather than collapsing the DM to
      # rendered HTML only (mirror.ex does the same for public notes).
      "quote_of_ap_id" => Extract.extract_quote_uri(object),
      "mfm" => Extract.extract_mfm(object)
    }

    %Note{}
    |> Note.changeset(attrs)
    |> Published.stamp(object)
    |> Repo.insert()
    |> tap(fn
      {:ok, %Note{id: nid}} ->
        MediaIngest.attach(nid, account_id, object["attachment"])

      _ ->
        :ok
    end)
  end
end
