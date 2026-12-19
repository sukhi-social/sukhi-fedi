# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Notes.Parts do
  @moduledoc """
  What a note is read with: its author (a PostgreSQL account), its media, its poll and its
  reactions (records in the store). A note holds only their ids; `load/2` puts the records on its
  virtual fields for a whole page at once, one read per kind of part however many notes there
  are. This is the one place that does it.
  """

  import Ecto.Query

  alias SukhiFedi.{Accounts, Repo}
  alias SukhiFedi.Views.{Media, Note, Poll, Reaction}

  @default [:account, :media]

  @doc "Put `parts` (`:account`, `:media`, `:poll`, `:reactions`) on a note or a list of notes."
  def load(notes, parts \\ @default)
  def load(nil, _parts), do: nil
  def load(%Note{} = note, parts), do: [note] |> load(parts) |> hd()
  def load([], _parts), do: []
  def load(notes, parts) when is_list(notes), do: Enum.reduce(parts, notes, &put/2)

  defp put(:account, notes) do
    accounts = notes |> Enum.map(& &1.account_id) |> Accounts.map_by_ids()
    Enum.map(notes, &%{&1 | account: accounts[&1.account_id]})
  end

  defp put(:media, notes) do
    media =
      # no media is no fact in the store: it reads back as nil
      case notes |> Enum.flat_map(&(&1.media_ids || [])) |> Enum.uniq() do
        [] -> %{}
        ids -> from(m in Media, where: m.id in ^ids) |> Repo.all() |> Map.new(&{&1.id, &1})
      end

    Enum.map(notes, fn n ->
      %{n | media: Enum.flat_map(n.media_ids || [], &List.wrap(media[&1]))}
    end)
  end

  defp put(:poll, notes) do
    ids = Enum.map(notes, & &1.id)
    polls = from(p in Poll, where: p.note_id in ^ids) |> Repo.all() |> Map.new(&{&1.note_id, &1})
    Enum.map(notes, &%{&1 | poll: polls[&1.id]})
  end

  defp put(:reactions, notes) do
    ids = Enum.map(notes, & &1.id)
    by_note = from(r in Reaction, where: r.note_id in ^ids) |> Repo.all() |> Enum.group_by(& &1.note_id)
    Enum.map(notes, &%{&1 | reactions: Map.get(by_note, &1.id, [])})
  end
end
