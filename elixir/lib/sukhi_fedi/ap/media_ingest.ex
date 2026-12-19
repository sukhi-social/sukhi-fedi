# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AP.MediaIngest do
  @moduledoc """
  Turn an inbound AP object's `attachment` into local `Media` rows linked
  to a note, so remote posts render their images / video / audio.

  We point at the remote URL directly — same as avatars and custom emoji,
  no re-hosting. Shared by every remote-note ingest path (inbound
  `Create`, DMs, on-demand `NoteFetcher`) and by the archive backfill, so
  the parsing lives in one place.

  `attach/3` is idempotent: it does nothing when the note already has
  media, so re-delivery and a re-run of the backfill won't duplicate.
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  require Logger

  alias SukhiFedi.Addons.Media
  alias SukhiFedi.Repo
  alias SukhiFedi.Views.Note

  @max_attachments 20

  @doc """
  Attach the AP `attachment` of an object to `note_id`, authored by
  `account_id`. Accepts a list, a single object, or nil. No-op when the
  note already has media. Best-effort: a malformed item is skipped, not
  fatal. Returns `:ok`.
  """
  @spec attach(String.t(), String.t(), term()) :: :ok
  def attach(note_id, account_id, %{} = one), do: attach(note_id, account_id, [one])

  def attach(note_id, account_id, attachments)
      when is_list(attachments) and is_uuid(note_id) and is_uuid(account_id) do
    if attachments != [] and not has_media?(note_id) do
      media_ids = create(account_id, attachments)
      if media_ids != [], do: Media.attach_to_note(note_id, media_ids)
    end

    :ok
  end

  def attach(_note_id, _account_id, _), do: :ok

  @doc """
  The `Media` rows for an AP `attachment`, made but named by no note yet: the ids, for a caller
  that puts them on the note in its own write (`Media.mark_attached/1` after). Same parsing and
  cap as `attach/3`; a malformed item is skipped.
  """
  @spec create(String.t(), term()) :: [String.t()]
  def create(account_id, %{} = one), do: create(account_id, [one])

  def create(account_id, attachments) when is_list(attachments) and is_uuid(account_id) do
    attachments
    # Cap per-note attachments — a federated note could otherwise carry
    # a huge `attachment` array, one DB insert each.
    |> Enum.take(@max_attachments)
    |> Enum.flat_map(fn att ->
      with %{} = attrs <- attrs(att, account_id),
           {:ok, %{id: id}} <- Media.create_media(attrs) do
        [id]
      else
        _ -> []
      end
    end)
  end

  def create(_account_id, _), do: []

  @doc """
  `Media.mark_attached/1` for media a note already names, after the write that named them. The
  note is written by then, so a failure here is logged and not passed on: the media stay usable,
  only `update_media/3` is not refused for them yet.
  """
  @spec stamp_attached([String.t()]) :: :ok
  def stamp_attached([]), do: :ok

  def stamp_attached(media_ids) do
    Media.mark_attached(media_ids)
    :ok
  rescue
    e ->
      Logger.warning("stamping media attached: #{Exception.message(e)}")
      :ok
  end

  @doc "True when the note already names at least one media."
  @spec has_media?(String.t()) :: boolean()
  def has_media?(note_id) do
    match?(%Note{media_ids: [_ | _]}, Repo.get(Note, note_id))
  end

  defp attrs(%{} = att, account_id) do
    with url when is_binary(url) <- extract_url(att["url"]),
         type when is_binary(type) <- media_type(att["mediaType"]) do
      %{
        "account_id" => account_id,
        "url" => url,
        "remote_url" => url,
        "kind" => type,
        "description" => att["name"] || att["summary"],
        "blurhash" => att["blurhash"],
        "width" => att["width"],
        "height" => att["height"]
      }
    else
      _ -> nil
    end
  end

  defp attrs(_, _), do: nil

  # AP `url` may be a string, a Link object (`%{"href" => ...}`), or a
  # list of either (content negotiation). Take the first usable href.
  defp extract_url(url) when is_binary(url), do: url
  defp extract_url(%{"href" => href}) when is_binary(href), do: href
  defp extract_url([first | _]), do: extract_url(first)
  defp extract_url(_), do: nil

  defp media_type("image/" <> _), do: "image"
  defp media_type("video/" <> _), do: "video"
  defp media_type("audio/" <> _), do: "audio"
  # A missing or non-AV mediaType (PDF, application/*, a bare attachment) used to
  # return nil, which dropped the whole Media row (URL, alt text, dimensions) at
  # materialisation. The schema accepts "unknown", so keep the attachment with a
  # generic type rather than losing it.
  defp media_type(_), do: "unknown"
end
