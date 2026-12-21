# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Federation.NoteFetcher do
  @moduledoc """
  Fetch a remote `Note` (or `Article` / `Question`) and mirror it into
  the local `notes` table so timelines, replies, and AP-id resolution
  can treat it like any other row.

  Idempotent: a row already keyed by the same `ap_id` is returned
  as-is. The actor is upserted via `Federation.ActorFetcher` +
  `Federation.RemoteAccounts.upsert_from_actor_json/1`.

  This deliberately mirrors only enough fields for our Mastodon view to
  render a sensible Status — content, visibility from the audience,
  in_reply_to_ap_id. Reactions and engagement counts stay on the
  origin server.
  """

  alias SukhiFedi.Accounts
  alias SukhiFedi.AP.{Emojis, MediaIngest, Published}
  alias SukhiFedi.AP.Instructions.Extract
  alias SukhiFedi.{Polls, Repo}
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.Note
  alias SukhiFedi.Federation.{ActorFetcher, FedifyClient, NoteRefill, RemoteAccounts}

  @doc """
  The note at `uri`, from the mirror or fetched from its origin.

  `visibility:` — a list of visibilities (`t:SukhiFedi.Visibility.t/0`) the caller will
  take (default: any). A note outside it is refused with `{:error, :not_visible}`, the
  one we already hold and the one the origin serves alike, and a refused
  fetch writes nothing. A relay uses it: the relay's word that a post is
  public is not the post's, so only what the origin itself serves as
  public may come in that way.
  """
  @spec fetch_and_mirror(String.t(), keyword()) :: {:ok, Note.t()} | {:error, term()}
  def fetch_and_mirror(uri, opts \\ []) when is_binary(uri) do
    allowed = Keyword.get(opts, :visibility)

    case Repo.get_by(Note, ap_id: uri) do
      %Note{} = n ->
        with {:ok, n} <- admit({:ok, n}, allowed) do
          # Someone points at a shell again (a boost, a reply, a quote): fill it for later. Only
          # a note this caller may take, and only for a caller that takes any visibility: a
          # refill writes what the origin serves now, which a restricted caller (a relay) did not
          # ask for. A refused one is left as it is.
          if allowed == nil, do: NoteRefill.refill_later([n])
          {:ok, n}
        end

      nil ->
        with {:ok, note_json} <- fetch_object(uri),
             :ok <- audience_gate(note_json, allowed),
             {:ok, %Account{id: account_id}} <- resolve_attributed_to(note_json) do
          note_json |> insert_note(account_id, uri) |> admit(allowed)
        end
    end
  end

  # Every note this hands back passes `allowed`: the one held, the one written, and the one
  # another writer stored first while this fetch was on its way.
  defp admit({:ok, %Note{} = n}, allowed),
    do: if(visible?(n.visibility, allowed), do: {:ok, n}, else: {:error, :not_visible})

  defp admit(other, _allowed), do: other

  defp visible?(_visibility, nil), do: true
  defp visible?(visibility, allowed), do: visibility in allowed

  # Read the audience before anything is written — the author's shadow
  # account included — so a refused note leaves no trace.
  defp audience_gate(_note_json, nil), do: :ok

  defp audience_gate(note_json, allowed) do
    if visible?(Extract.visibility_from(note_json), allowed), do: :ok, else: {:error, :not_visible}
  end

  # Fetch via the Bun `fedify.fetch.v1` endpoint so the GET is
  # HTTP-signed for Mastodon Secure Mode / Misskey auth-fetch-required
  # peers. The `notes` table is the cache — `fetch_and_mirror/2` checks
  # it first — so the Bun hop only happens on a genuine miss.
  #
  # An id can name an *activity*: a group's FEP-1b12 `Announce{Create}` points
  # at the Create, not the note. An activity is not a note, and mirroring it
  # would store an empty row under the activity's id — refuse it here, where
  # the document first arrives.
  @activity_types ~w(Create Update Delete Announce Like EmojiReact Undo Follow
                     Accept Reject Add Remove Move Block Flag Join Leave)

  defp fetch_object(uri) do
    case FedifyClient.fetch(uri, SukhiFedi.Accounts.signing_identity()) do
      {:ok, %{"document" => %{"type" => type}}} when type in @activity_types ->
        {:error, {:not_a_note, type}}

      {:ok, %{"document" => doc}} when is_map(doc) -> {:ok, doc}
      {:ok, other} -> {:error, {:unexpected_fetch_result, other}}
      {:error, _} = err -> err
    end
  end

  defp resolve_attributed_to(note_json) do
    case attributed_uri(note_json) do
      nil ->
        {:error, :no_actor}

      uri ->
        case Accounts.by_actor_uri(uri) do
          %Account{} = a ->
            # its name record may be missing (`Names.ensure/1` failed after the row was written)
            with {:ok, _} <- SukhiFedi.Names.ensure(a), do: {:ok, a}

          nil ->
            with {:ok, actor_json} <- ActorFetcher.fetch(uri),
                 {:ok, %Account{} = a} <- RemoteAccounts.upsert_from_actor_json(actor_json, uri) do
              {:ok, a}
            end
        end
    end
  end

  defp attributed_uri(%{"attributedTo" => v}), do: extract(v)
  defp attributed_uri(%{"actor" => v}), do: extract(v)
  defp attributed_uri(_), do: nil

  defp extract(v) when is_binary(v), do: v
  defp extract(%{"id" => id}) when is_binary(id), do: id
  defp extract(_), do: nil

  # Misskey/forks signal a quote-note with a top-level field; FEP-e232
  # servers use a `tag` Link. Mirror whichever is present so the link
  # survives the fetch.
  defp quote_uri(note) do
    extract(note["quoteUrl"]) || extract(note["quoteUri"]) ||
      extract(note["_misskey_quote"]) || quote_uri_from_tag(note["tag"])
  end

  defp quote_uri_from_tag(tags) when is_list(tags) do
    Enum.find_value(tags, fn
      %{"type" => "Link"} = link ->
        rel = link["rel"]

        cond do
          is_binary(rel) and
              (String.contains?(rel, "_misskey_quote") or String.contains?(rel, "e232")) ->
            extract(link["href"])

          is_list(rel) and
              Enum.any?(
                rel,
                &(is_binary(&1) and
                      (String.contains?(&1, "_misskey_quote") or String.contains?(&1, "e232")))
              ) ->
            extract(link["href"])

          true ->
            nil
        end

      _ ->
        nil
    end)
  end

  defp quote_uri_from_tag(_), do: nil

  # MFM source travels as `_misskey_content` or a `source` object;
  # mirror it so the Misskey markup survives the fetch.
  defp mfm_source(%{"_misskey_content" => s}) when is_binary(s) and s != "", do: s
  defp mfm_source(%{"source" => %{"content" => s}}) when is_binary(s) and s != "", do: s
  defp mfm_source(_), do: nil

  # The content warning rides the AP `summary`. Mirror it so the Mastodon
  # view can hide the body behind a spoiler (cw drives `spoiler_text` and
  # `sensitive`).
  defp content_warning(%{"summary" => s}) when is_binary(s) and s != "", do: s
  defp content_warning(_), do: nil

  defp insert_note(note_json, account_id, uri) do
    if same_host?(note_json["id"], uri) do
      do_insert_note(note_json, account_id, uri)
    else
      # The origin served a note whose `id` lives on a different host than
      # the URL we fetched — refuse to mirror it under a spoofed ap_id.
      {:error, :id_host_mismatch}
    end
  end

  defp do_insert_note(note_json, account_id, uri) do
    attrs = %{
      "account_id" => account_id,
      "content" => Extract.content_with_title(note_json),
      "title" => Extract.article_title(note_json),
      "ap_id" => uri,
      "visibility" => Extract.visibility_from(note_json),
      "cw" => content_warning(note_json),
      "sensitive" => note_json["sensitive"] == true,
      "emojis" => Emojis.from_tag(note_json["tag"]),
      "in_reply_to_ap_id" => extract(note_json["inReplyTo"]),
      "quote_of_ap_id" => quote_uri(note_json),
      "mfm" => mfm_source(note_json)
    }

    %Note{}
    |> Note.changeset(attrs)
    |> Published.stamp(note_json)
    |> Repo.insert()
    |> case do
      {:ok, %Note{} = n} ->
        MediaIngest.attach(n.id, account_id, note_json["attachment"])
        Polls.ingest_remote_poll(n.id, note_json)
        # The note as it is now: attaching media wrote its `media_ids` after this struct was made.
        {:ok, Repo.get(Note, n.id) || n}

      # Someone else mirrored it since we looked: the `ap_id` unique
      # constraint refused this one, so hand back the note we hold.
      {:error, _} = err ->
        case Repo.get_by(Note, ap_id: uri) do
          %Note{} = n -> {:ok, n}
          nil -> err
        end
    end
  end

  # True when two AP id/uri values (string or inlined `%{"id" => …}`) share
  # the same host. Case-insensitive; false if either host is missing.
  defp same_host?(a, b) do
    with ua when is_binary(ua) <- extract(a),
         ub when is_binary(ub) <- extract(b),
         %URI{host: ha} when is_binary(ha) and ha != "" <- URI.parse(ua),
         %URI{host: hb} when is_binary(hb) and hb != "" <- URI.parse(ub) do
      String.downcase(ha) == String.downcase(hb)
    else
      _ -> false
    end
  end
end
