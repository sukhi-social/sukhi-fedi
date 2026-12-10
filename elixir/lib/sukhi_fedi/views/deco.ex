# SPDX-License-Identifier: AGPL-3.0-or-later
# A board (natadeco's "deco"). A board that is found from outside is a Group actor of this server,
# held like a person (as Bonfire holds a group): a PostgreSQL `accounts` row for its keys, a name
# record (`kind: "Group"`, named `{slug}-deco`) and a profile. What only a board has is here.

defmodule SukhiFedi.Views.Deco do
  @moduledoc """
  A board: its slug, how it reads, its topic. Nobody's: it stays when whoever made it leaves.
  `actor_id` is its Group actor's name record, none when the board is not found from outside.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "deco")
  hosi_owner(:nobody)
  hosi_ref(:actor_id, on_delete: :keep)
  hosi_ref(:created_by_id, on_delete: :nilify)
  hosi_ref(:topic_by_id, on_delete: :nilify)
  hosi_final(:actor_id)
  hosi_unique(:slug, name: "decos_slug_index")
  hosi_unique(:actor_id, name: "decos_actor_index")
  hosi_keyword(:kind, ["thread", "talk"])

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "decos" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :actor_id, Ecto.Hosi.UUIDv7, source: :"deco/actor"
    field :slug, :string, source: :"deco/slug"
    field :name, :string, source: :"deco/name"
    field :description, :string, source: :"deco/description"
    field :name_i18n, :map, source: :"deco/name-i18n"
    field :description_i18n, :map, source: :"deco/description-i18n"
    field :created_by_id, Ecto.Hosi.UUIDv7, source: :"deco/created-by"
    field :local_only, :boolean, default: false, source: :"deco/local-only"
    field :kind, :string, default: "thread", source: :"deco/kind"
    field :topic, :string, source: :"deco/topic"
    field :topic_by_id, Ecto.Hosi.UUIDv7, source: :"deco/topic-by"
    field :topic_at, :utc_datetime, source: :"deco/topic-at"
  end

  @slug_format ~r/\A[a-z0-9][a-z0-9_-]{0,29}\z/

  def changeset(deco, attrs) do
    deco
    |> cast(attrs, [
      :actor_id,
      :slug,
      :name,
      :description,
      :name_i18n,
      :description_i18n,
      :created_by_id,
      :local_only,
      :kind,
      :topic,
      :topic_by_id,
      :topic_at
    ])
    |> validate_required([:slug, :name])
    |> validate_format(:slug, @slug_format)
    |> validate_exclusion(:slug, ~w(api admin))
    |> validate_inclusion(:kind, ["thread", "talk"])
    |> validate_length(:name, max: 60)
    |> validate_length(:topic, max: 120)
    |> validate_length(:description, max: 2_000)
    |> SukhiFedi.Views.Deco.Checks.i18n(:name_i18n, 60)
    |> SukhiFedi.Views.Deco.Checks.i18n(:description_i18n, 2_000)
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:slug, name: "decos_slug_index")
    |> unique_constraint(:actor_id, name: "decos_actor_index")
  end
end

defmodule SukhiFedi.Views.DecoNote do
  @moduledoc """
  A note posted on a board, and what only the board reads: the other language's title and text,
  whether it stays here, whether it goes out as an `Article`, a place. Made only through
  `for_note/3`, so it is the note's maker's. It goes when the note or the board goes.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "deco-note")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_ref(:deco_id, on_delete: :cascade)
  hosi_ref(:note_id, on_delete: :cascade)
  hosi_final([:account_id, :deco_id, :note_id])
  hosi_unique(:note_id, name: "deco_notes_note_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "deco_notes" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"deco-note/by"
    field :deco_id, Ecto.Hosi.UUIDv7, source: :"deco-note/deco"
    field :note_id, Ecto.Hosi.UUIDv7, source: :"deco-note/note"
    field :title_i18n, :map, source: :"deco-note/title-i18n"
    field :content_i18n, :map, source: :"deco-note/content-i18n"
    field :local_only, :boolean, default: false, source: :"deco-note/local-only"
    field :as_article, :boolean, default: false, source: :"deco-note/as-article"
    field :place, :map, source: :"deco-note/place"
  end

  @doc "`note` on `deco`."
  def for_note(deco, note, attrs) do
    %__MODULE__{account_id: note.account_id, deco_id: deco.id, note_id: note.id}
    |> cast(attrs, [:title_i18n, :content_i18n, :local_only, :as_article, :place])
    |> validate_required([:account_id, :deco_id, :note_id])
    |> checks()
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:note_id, name: "deco_notes_note_index")
  end

  @doc "What its writer may change later: the other language's title and text, the place."
  def edit(deco_note, attrs),
    do: deco_note |> cast(attrs, [:title_i18n, :content_i18n, :place]) |> checks()

  defp checks(changeset) do
    changeset
    |> SukhiFedi.Views.Deco.Checks.i18n(:title_i18n, 120)
    |> SukhiFedi.Views.Deco.Checks.i18n(:content_i18n, 10_000)
    |> SukhiFedi.Views.Deco.Checks.place()
  end
end

defmodule SukhiFedi.Views.Deco.Checks do
  @moduledoc """
  What a board and a board's post check of what a person typed: the other-language tabs and the
  place. The one place for both.
  """
  import Ecto.Changeset

  @i18n_overlay_langs ~w(ja ko)

  @doc "Only the overlay languages; a blank tab is not saved as that language; `max_len` each."
  def i18n(changeset, field, max_len) do
    case get_change(changeset, field) do
      map when is_map(map) ->
        cleaned =
          map
          |> Map.take(@i18n_overlay_langs)
          |> Enum.reject(fn {_k, v} -> is_nil(v) or String.trim(to_string(v)) == "" end)
          |> Map.new()

        if Enum.any?(cleaned, fn {_k, v} -> String.length(to_string(v)) > max_len end),
          do: add_error(changeset, field, "は#{max_len}文字までです"),
          else: put_change(changeset, field, cleaned)

      _ ->
        changeset
    end
  end

  @doc "A place on the map: its coordinates as numbers, a name and a link of bounded length."
  def place(changeset) do
    case get_change(changeset, :place) do
      nil ->
        changeset

      place when place == %{} ->
        put_change(changeset, :place, nil)

      %{} = place ->
        lat = number(place["lat"] || place[:lat])
        lng = number(place["lng"] || place[:lng])
        name = to_string(place["name"] || place[:name] || "")
        url = to_string(place["url"] || place[:url] || "")

        cond do
          is_nil(lat) or is_nil(lng) or lat < -90 or lat > 90 or lng < -180 or lng > 180 ->
            add_error(changeset, :place, "の座標が地図の上にありません")

          String.length(name) > 120 ->
            add_error(changeset, :place, "の名前は120文字までです")

          String.length(url) > 500 ->
            add_error(changeset, :place, "のリンクが長すぎます")

          true ->
            place = %{"name" => name, "url" => url, "lat" => lat, "lng" => lng}
            put_change(changeset, :place, place)
        end

      _ ->
        add_error(changeset, :place, "の形が読めません")
    end
  end

  defp number(n) when is_number(n), do: n / 1

  defp number(s) when is_binary(s) do
    case Float.parse(s) do
      {f, ""} -> f
      _ -> nil
    end
  end

  defp number(_), do: nil
end

defmodule SukhiFedi.Views.DecoFollower do
  @moduledoc """
  An actor following a board. The follower is a name record (it was a URI); its inbox is on its
  profile. The follower's; it goes when the board goes.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "deco-follower")
  hosi_owner(:follower_id)
  hosi_ref(:follower_id, on_delete: :keep)
  hosi_ref(:deco_id, on_delete: :cascade)
  hosi_final([:follower_id, :deco_id])
  hosi_unique([:deco_id, :follower_id], name: "deco_followers_deco_follower_index")

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "deco_followers" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :follower_id, Ecto.Hosi.UUIDv7, source: :"deco-follower/follower"
    field :deco_id, Ecto.Hosi.UUIDv7, source: :"deco-follower/deco"
  end

  def changeset(follower, attrs) do
    follower
    |> cast(attrs, [:follower_id, :deco_id])
    |> validate_required([:follower_id, :deco_id])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:deco_id, :follower_id], name: "deco_followers_deco_follower_index")
  end
end

defmodule SukhiFedi.Views.DecoPref do
  @moduledoc "A person's reading of a board: when they last looked, and what they want to hear."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "deco-pref")
  hosi_owner(:account_id)
  hosi_ref(:account_id, on_delete: :keep)
  hosi_ref(:deco_id, on_delete: :cascade)
  hosi_final([:account_id, :deco_id])
  hosi_unique([:account_id, :deco_id], name: "deco_prefs_account_deco_index")
  hosi_keyword(:notify, ["participating", "all", "quiet"])

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "deco_prefs" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"deco-pref/by"
    field :deco_id, Ecto.Hosi.UUIDv7, source: :"deco-pref/deco"
    field :seen_at, :utc_datetime, source: :"deco-pref/seen-at"
    field :notify, :string, default: "participating", source: :"deco-pref/notify"
  end

  def changeset(pref, attrs) do
    pref
    |> cast(attrs, [:account_id, :deco_id, :seen_at, :notify])
    |> validate_required([:account_id, :deco_id])
    |> validate_inclusion(:notify, ["participating", "all", "quiet"])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint([:account_id, :deco_id], name: "deco_prefs_account_deco_index")
  end
end
