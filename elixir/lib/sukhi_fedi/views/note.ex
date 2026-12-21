# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Note do
  @moduledoc """
  A note. Its ActivityStreams words are in `ap/` (`SukhiFedi.Views.ActivityPub`); what only this
  server keeps of it is in `note/`. The media it shows are `media_ids` (`ap/attachment`), its
  hashtags `tags` (`ap/tag`), both many-valued facts of the note.

  The fields at the end are virtual: a reader puts on what it read with the note (its author,
  media, poll, reactions, the note it answers or quotes). Nothing virtual is stored.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "note")
  hosi_owner(:account_id)
  # the newest notes of some authors: Repo.highest_in/5, for timelines
  hosi_tuple(:account_id, :registered_at)

  hosi_tombstone(
    keep: [:ap_id, :account_id, :registered_at],
    set: [type: "tombstone", former_type: "note"],
    mark: :deleted_at
  )

  # An atom here (`Ecto.Enum`), a keyword in the store. The list is `Visibility.all/0`, the one
  # place that says what this server accepts: a value outside it raises before anything is written.
  hosi_keyword(:visibility, SukhiFedi.Visibility.keywords())

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "notes" do
    hosi_attributes(SukhiFedi.Views.ActivityPub,
      type: :type,
      former_type: :former_type,
      ap_id: :uri,
      account_id: {:attributed_to, type: Ecto.Hosi.UUIDv7},
      content: :content,
      tags: :tag,
      media_ids: {:attachment, type: Ecto.Hosi.UUIDv7},
      registered_at: :registered_at,
      published_at: :published,
      deleted_at: :deleted,
      title: :name,
      cw: :summary,
      sensitive: :sensitive,
      in_reply_to_ap_id: :in_reply_to,
      conversation_ap_id: :context,
      audience: :audience,
      quote_of_ap_id: :quote,
      quote_authorization_ap_id: :quote_authorization
    )

    field :visibility, Ecto.Enum,
      values: SukhiFedi.Visibility.all(),
      default: :public,
      source: :"note/visibility"
    # Locality: nil = local (written here), a host = remote. Derived from `ap_id` when written.
    field :domain, :string, source: :"note/domain"
    # What the author typed, rendered, set once when a local note is written (Markdown → HTML).
    # Nil for a remote note, whose `content` is already its server's HTML. Read it through
    # `html/1`, never straight.
    field :content_html, :string, source: :"note/content-html"
    field :mfm, :string, source: :"note/mfm"
    field :emojis, {:array, :map}, default: [], source: :"note/emojis"

    # came in by backfill: fetched from the author's past, not delivered as it happened
    field :backfilled, :boolean, default: false, source: :"sukhi/backfilled"
    # Kept on this server: the note is shown here and never federated, not its Create, Update,
    # Delete nor a backfill to a new follower. Ask `Visibility.local_only?/1`, not this field.
    field :local_only, :boolean, default: false, source: :"note/local-only"
    # When the nightly care took a remote note's body out and kept its shell (the id, `ap_id`,
    # author, times and links). Ask `RemoteRetention.hollow?/1`, not this field.
    field :hollowed_at, :utc_datetime, source: :"note/hollowed-at"
    # When `Federation.NoteRefill` filled a shell from its origin again. The nightly care counts a
    # refilled note's age from here, not from `registered_at`.
    field :refilled_at, :utc_datetime, source: :"note/refilled-at"
    # What a local post's `note.created` event needs and the note does not say: the mentions
    # resolved when it was written, whether it goes out as an `Article`, whether its group is in
    # `cc`. Written with the note, so `Outbox.CatchUp` can queue the event again for a note left
    # without one. Nil on a remote note and on a note written before this field (an import),
    # which the catch-up never touches. Read it through `Notes.Create.created_payload/2`.
    field :federation, :map, source: :"note/federation"

    field :account, :any, virtual: true
    field :media, {:array, :any}, virtual: true, default: []
    field :poll, :any, virtual: true
    field :reactions, {:array, :any}, virtual: true, default: []
    # `Notes.with_refs/1`: the reply parent as a note here, and the quoted note
    field :in_reply_to_id, :string, virtual: true
    field :in_reply_to_account_id, :string, virtual: true
    field :quoted_note, :map, virtual: true
    # `Notes.with_refs/2`, when the note owns a poll: `Polls.get_with_results/2`'s map
    field :poll_view, :map, virtual: true
    # the API's hydration: the shadow account of `audience`, when that group is known here
    field :group_account, :map, virtual: true
  end

  @doc """
  `allow_blank_content: true` lets a note carry no text: a local post that is only media.
  `cast/3` reads `""` as nil, so the blank is put back as `""`. The caller owns the "has media"
  check.

  A local note is given its `id` and `ap_id` by the writer (`ap/uri` cannot change later, and a
  local note's URI names its id).
  """
  def changeset(note, attrs, opts \\ []) do
    allow_blank? = Keyword.get(opts, :allow_blank_content, false)

    note
    |> cast(attrs, [
      :id,
      :content,
      :title,
      :visibility,
      :account_id,
      :cw,
      :sensitive,
      :ap_id,
      :in_reply_to_ap_id,
      :conversation_ap_id,
      :audience,
      :quote_of_ap_id,
      :quote_authorization_ap_id,
      :mfm,
      :emojis,
      :media_ids,
      :published_at,
      :backfilled,
      :local_only,
      :federation
    ])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> put_published()
    |> put_not_sensitive()
    |> default_blank_content(allow_blank?)
    # Render before escaping: Markdown needs the source as typed, and `escape/1` would turn
    # every `<` into `&lt;` for Earmark to escape a second time.
    |> put_content_html()
    |> sanitize_or_escape_content()
    |> put_tags()
    |> put_domain()
    |> validate_required(if allow_blank?, do: [:account_id], else: [:content, :account_id])
    # Bounds storage from a multi-MB post. Generous enough for a hackers.pub `Article`.
    |> validate_length(:content, max: 100_000)
    |> validate_inclusion(:visibility, SukhiFedi.Visibility.all())
    |> unique_constraint(:ap_id, name: "notes_ap/uri_index")
  end

  @doc """
  The HTML to show a reader (or send to another server): `content_html`, or `content` when there
  is no rendered form (a remote note, already HTML). Takes a plain map too: notes cross the node
  boundary as maps.
  """
  @spec html(map()) :: String.t()
  def html(note) do
    case Map.get(note, :content_html) do
      html when is_binary(html) and html != "" -> html
      _ -> Map.get(note, :content) || ""
    end
  end

  # local: published when stored
  defp put_published(changeset) do
    case get_field(changeset, :published_at) do
      nil -> put_change(changeset, :published_at, get_field(changeset, :registered_at))
      _ -> changeset
    end
  end

  # A note that does not say it is sensitive is written as not sensitive: an absent fact matches
  # no `== false`, and the timelines' sensitive gates ask exactly that.
  defp put_not_sensitive(changeset) do
    if is_nil(get_field(changeset, :sensitive)),
      do: put_change(changeset, :sensitive, false),
      else: changeset
  end

  defp default_blank_content(changeset, true) do
    if is_nil(get_field(changeset, :content)),
      do: put_change(changeset, :content, ""),
      else: changeset
  end

  defp default_blank_content(changeset, false), do: changeset

  # Local notes arrive as plaintext (Mastodon's `status`), remote ones as HTML (AP `content`).
  # Escaping plaintext keeps `x<y` intact, which the tag-dropping sanitizer would delete; remote
  # HTML gets the allow-list sanitizer. Keyed off the effective `ap_id` host, so it is right on
  # an insert and on a remote Update alike.
  defp sanitize_or_escape_content(changeset) do
    transform =
      if local_ap_id?(changeset),
        do: &SukhiFedi.HTML.escape/1,
        else: &SukhiFedi.HTML.sanitize/1

    update_change(changeset, :content, transform)
  end

  # Render the local author's Markdown, once, when written. A remote note's `content` is its own
  # HTML, and Markdown over someone else's markup would change their words.
  defp put_content_html(changeset) do
    case get_change(changeset, :content) do
      content when is_binary(content) ->
        if local_ap_id?(changeset),
          do: put_change(changeset, :content_html, SukhiFedi.Markdown.to_html(content)),
          else: changeset

      _ ->
        changeset
    end
  end

  # The hashtags are the content's: read again whenever the content is written, so an edit that
  # drops a tag drops it here too.
  defp put_tags(changeset) do
    case get_change(changeset, :content) do
      content when is_binary(content) -> put_change(changeset, :tags, SukhiFedi.Tags.extract(content))
      _ -> changeset
    end
  end

  # Locality follows the `ap_id` host: our own domain is local (nil), another is its host.
  defp put_domain(changeset) do
    case get_change(changeset, :ap_id) do
      nil ->
        changeset

      ap_id ->
        host = ap_id |> URI.parse() |> Map.get(:host)
        put_change(changeset, :domain, if(our_host?(host), do: nil, else: host))
    end
  end

  defp local_ap_id?(changeset) do
    case get_field(changeset, :ap_id) do
      nil -> true
      ap_id -> ap_id |> URI.parse() |> Map.get(:host) |> our_host?()
    end
  end

  # The configured domain may carry a port (localhost:4000); a URI host never does. A nil host
  # (a relative or blank ap_id) counts as ours.
  defp our_host?(host) do
    our = SukhiFedi.Config.domain!() |> String.split(":") |> hd()
    is_nil(host) or host == our
  end
end

defmodule SukhiFedi.Views.Tombstone do
  @moduledoc "What is left of a deleted record."
  use Ecto.Schema
  use Ecto.Hosi.View

  hosi_where(type: "tombstone")
  hosi_owner(:nobody)

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "tombstones" do
    hosi_attributes(SukhiFedi.Views.ActivityPub,
      type: :type,
      former_type: :former_type,
      ap_id: :uri,
      account_id: {:attributed_to, type: Ecto.Hosi.UUIDv7},
      deleted_at: :deleted
    )
  end
end
