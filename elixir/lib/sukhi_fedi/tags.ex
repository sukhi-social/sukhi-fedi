# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Tags do
  @moduledoc """
  Hashtags. A note's tags are its own facts (`ap/tag`), put on by `Note.changeset/3` from the
  content each time the content is written: there is no table of tags.

  A "hashtag" is `#<word>` where `<word>` is one or more Unicode word
  characters. The leading `#` is stripped and the rest is lower-cased
  before storage — `#Elixir` and `#elixir` are the same tag.
  """

  import Ecto.Query

  alias SukhiFedi.Repo
  alias SukhiFedi.Views.Note

  # how many of the newest public notes a tag search looks through
  @search_window 2_000

  # Word boundary on the left, `#`, then a run of Unicode word chars.
  # We don't try to be smarter than Mastodon here: no Misskey-style
  # category tags, no length-1 single-digit tags.
  @hashtag_re ~r/(?<![\w&])#([\p{L}\p{N}_]{2,100})/u

  @doc "Extract a list of normalised tag names (no `#`, lower-case, unique)."
  @spec extract(String.t() | nil) :: [String.t()]
  def extract(nil), do: []

  def extract(content) when is_binary(content) do
    Regex.scan(@hashtag_re, content, capture: :all_but_first)
    |> Enum.map(fn [t] -> String.downcase(t) end)
    |> Enum.uniq()
  end

  @doc """
  Prefix search by tag name, for Mastodon's /api/v2/search. `q` の先頭 `#` は呼び出し側で
  落としてもらう前提。タグの表は無いので、新しい公開ノート(`@search_window` 件)の
  タグから探す: 長く使われていないタグは出てこない(タグの timeline では見つかる)。
  Returns `%{name: name}` maps, shortest first.
  """
  @spec search(String.t(), keyword()) :: [%{name: String.t()}]
  def search(q, opts \\ []) when is_binary(q) do
    limit = Keyword.get(opts, :limit, 10)
    norm = String.downcase(String.trim(q))

    if norm == "" do
      []
    else
      from(n in Note,
        where: n.visibility == "public",
        order_by: [desc: n.id],
        limit: @search_window,
        select: n.tags
      )
      |> Repo.all()
      |> Enum.flat_map(&(&1 || []))
      |> Enum.uniq()
      |> Enum.filter(&String.starts_with?(&1, norm))
      |> Enum.sort_by(&{String.length(&1), &1})
      |> Enum.take(limit)
      |> Enum.map(&%{name: &1})
    end
  end
end
