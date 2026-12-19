# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Notes.Read do
  @moduledoc """
  Reading single notes: visibility rules, the viewer-gated single-note
  load, and the reply/quote/poll enrichment (`with_refs/2`) every
  Mastodon Status render goes through.
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  import Ecto.Query

  alias SukhiFedi.Accounts
  alias SukhiFedi.Federation.NoteRefill
  alias SukhiFedi.Notes.{Ids, Parts}
  alias SukhiFedi.Repo
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.{ConversationParticipant, Follow, Note, Poll}

  # How long opening a shell waits for its origin; the API's call to the gateway gives up at 5 s.
  @refill_wait_ms 2_500

  @doc """
  Load a single note by id with the assocs Mastodon Status JSON
  needs: account, media, poll, reactions.

  Viewer-aware: `viewer_id` (the requesting account, or `nil` when
  unauthenticated) must be allowed to see the note's visibility, else
  this returns `{:error, :not_found}` — matching Mastodon, which 404s a
  status the caller isn't authorised to see. Without this, any caller
  could read followers-only and direct (DM) notes by guessing the id.
  """
  @spec get_note(String.t(), String.t() | nil) ::
          {:ok, Note.t()} | {:error, :not_found}
  def get_note(id, viewer_id \\ nil) do
    case Ids.parse_id(id) do
      nil ->
        {:error, :not_found}

      n ->
        case Repo.get(Note, n) do
          nil ->
            {:error, :not_found}

          note ->
            if visible_to?(note, viewer_id) do
              {:ok,
               note
               |> NoteRefill.refill_within(@refill_wait_ms)
               |> Parts.load([:account, :media, :poll, :reactions])
               |> with_refs(viewer_id)}
            else
              {:error, :not_found}
            end
        end
    end
  end

  @doc """
  True when `viewer_id` (an account id, or `nil` for an unauthenticated
  request) is permitted to see `note`:

    * `public` / `unlisted` — everyone.
    * own note — the author always sees it.
    * `followers` — accepted local followers of the author.
    * `direct` — participants of the note's conversation.

  The single source of truth for per-note visibility, reused by the
  single-status read, thread context, poll reads/votes and the
  favourite/boost/bookmark interactions.

  The decision is the table in `SukhiFedi.Visibility.shown_to?/2`; this
  only finds the viewer's `relation/2` to the note.
  """
  @spec visible_to?(Note.t(), String.t() | nil) :: boolean()
  def visible_to?(%Note{visibility: v} = note, viewer_id),
    do: SukhiFedi.Visibility.shown_to?(v, relation(note, viewer_id))

  def visible_to?(_note, _viewer_id), do: false

  @doc """
  How `viewer_id` stands to `note` (`t:SukhiFedi.Visibility.relation/0`).

  It asks the DB only what the note's visibility needs: a public note never
  looks up a follow, a followers-only note never looks up a conversation.
  So `:other` means "none that this note's visibility cares about", not
  "follows nobody".
  """
  @spec relation(Note.t(), String.t() | nil) :: SukhiFedi.Visibility.relation()
  def relation(%Note{visibility: v} = note, viewer_id) do
    cond do
      not is_uuid(viewer_id) -> :anonymous
      note.account_id == viewer_id -> :author
      v == "followers" and local_follower?(viewer_id, note.account_id) -> :follower
      v == "direct" and dm_participant?(note, viewer_id) -> :recipient
      true -> :other
    end
  end

  @doc """
  Restrict a `Note` query to the statuses `viewer_id` may see on an
  account's *profile* timeline (`GET /accounts/:id/statuses`):

    * `public` / `unlisted` — always.
    * `followers` — only for the account owner or an accepted local follower.
    * `direct` — never; DMs live in conversations, not on the profile.

  The list-level companion to `visible_to?/2`, so the account-statuses
  endpoint can't enumerate someone's followers-only or direct posts. A
  `nil` viewer (unauthenticated) sees only public/unlisted.
  """
  @spec scope_profile_statuses(Ecto.Query.t(), String.t(), String.t() | nil) :: Ecto.Query.t()
  def scope_profile_statuses(query, account_id, viewer_id) do
    followers_visible? =
      viewer_id == account_id or
        (is_uuid(viewer_id) and local_follower?(viewer_id, account_id))

    allowed =
      if followers_visible?,
        do: SukhiFedi.Visibility.not_direct(),
        else: SukhiFedi.Visibility.public_only()

    query
    |> where([n], n.visibility in ^allowed)
  end

  # An accepted local follow edge from viewer → author. A local follower's
  # `follower_uri` is `https://<domain>/users/<viewer-username>` (same shape
  # the home timeline matches on).
  defp local_follower?(viewer_id, author_id) do
    case Accounts.get(viewer_id) do
      %Account{username: u, domain: nil} when is_binary(u) ->
        uri = "https://#{SukhiFedi.Config.domain!()}/users/#{u}"

        Repo.exists?(
          from(f in Follow,
            where:
              f.followee_id == ^author_id and f.follower_uri == ^uri and f.state == "accepted"
          )
        )

      _ ->
        false
    end
  end

  defp dm_participant?(%Note{conversation_ap_id: conv}, viewer_id) when is_binary(conv) do
    Repo.exists?(
      from(cp in ConversationParticipant,
        where: cp.conversation_ap_id == ^conv and cp.account_id == ^viewer_id
      )
    )
  end

  defp dm_participant?(_note, _viewer_id), do: false

  @doc """
  Enrich notes with the reply/quote reference fields the Mastodon view
  needs, resolving the stored AP ids to local rows in one batch query
  (no N+1):

    * `in_reply_to_id` / `in_reply_to_account_id` — the reply parent,
      when we hold it locally *and* `viewer_id` may see it (else left
      nil; the reply still renders). Without the visibility check, a
      reply to a followers-only or direct note exposed its parent's id
      to every viewer — a link that always 404s for anyone who isn't
      an accepted follower (or the DM's other participant), since
      `GET /statuses/:id` correctly gates on the same check this
      skipped.
    * `quoted_note` — the quoted note with its account preloaded, for a
      nested-Status `quote` render. Same visibility gate.

  Accepts a list or a single note; anything else passes through.
  """
  @spec with_refs([Note.t()] | Note.t() | any(), String.t() | nil) ::
          [Note.t()] | Note.t() | any()
  def with_refs(notes, viewer_id \\ nil)

  def with_refs(notes, viewer_id) when is_list(notes) do
    refs =
      notes
      |> Enum.flat_map(fn n -> [n.in_reply_to_ap_id, n.quote_of_ap_id] end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    by_ap = resolve_refs(refs)
    poll_views = poll_views_for(Enum.map(notes, & &1.id), viewer_id)

    Enum.map(notes, fn n ->
      parent = visible_ref(n.in_reply_to_ap_id, by_ap, viewer_id)
      quoted = visible_ref(n.quote_of_ap_id, by_ap, viewer_id)

      %{
        n
        | in_reply_to_id: parent && parent.id,
          in_reply_to_account_id: parent && parent.account_id,
          quoted_note: quoted,
          poll_view: Map.get(poll_views, n.id)
      }
    end)
  end

  def with_refs(%Note{} = note, viewer_id),
    do: note |> List.wrap() |> with_refs(viewer_id) |> hd()

  def with_refs(other, _viewer_id), do: other

  # For the notes that own a poll (usually none in a given page), build the
  # Mastodon-shaped poll view, keyed by note id. One query finds the polls;
  # the per-poll tally reuse keeps remote-poll handling identical to the
  # single-status path. `viewer_id` nil → no own-vote highlight (public TLs).
  defp poll_views_for([], _viewer_id), do: %{}

  defp poll_views_for(note_ids, viewer_id) do
    from(p in Poll, where: p.note_id in ^note_ids, select: {p.note_id, p.id})
    |> Repo.all()
    |> Map.new(fn {note_id, poll_id} ->
      case SukhiFedi.Polls.get_with_results(poll_id, viewer_id) do
        {:ok, view} -> {note_id, view}
        _ -> {note_id, nil}
      end
    end)
  end

  # Look up a resolved ref and gate it on the viewer's ability to see it.
  # `resolve_refs/1` only checks "do we hold this row locally" — it has
  # no idea who's asking, so a followers-only or DM parent came back
  # exposed to everyone. This is the one place that turns "exists" into
  # "exists, and you're allowed to know that."
  defp visible_ref(nil, _by_ap, _viewer_id), do: nil

  defp visible_ref(ap_id, by_ap, viewer_id) do
    case Map.get(by_ap, ap_id) do
      nil -> nil
      note -> if visible_to?(note, viewer_id), do: note, else: nil
    end
  end

  # Resolve each ref URI to the Note here that has it as its AP id (author put on), keyed by
  # that URI. Every note keeps its AP id, local or remote.
  defp resolve_refs([]), do: %{}

  defp resolve_refs(refs) do
    from(n in Note, where: n.ap_id in ^refs)
    |> Repo.all()
    |> Parts.load([:account])
    |> Map.new(fn n -> {n.ap_id, n} end)
  end
end
