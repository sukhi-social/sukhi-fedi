# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AP.Published do
  @moduledoc """
  Carry a mirrored remote object's *origin* publish time onto its
  `published_at` (`ap/published`).

  Every path that mirrors a remote object — the inbox `Create`, the
  thread/quote back-fill (`NoteFetcher`), inbound DMs and boosts — would
  otherwise take the time it was stored here. For a live post that's
  within seconds of the real `published`; but a back-filled thread
  fetches old posts *now*, so every ancestor would show today's date.

  When it was stored here stays in the record's id (`registered_at`).
  A missing or unparseable `published` leaves the changeset alone, and
  the view's changeset falls back to `registered_at`.
  """

  @doc "The object's `published` as a second-precision `DateTime`, or `nil`."
  @spec at(map()) :: DateTime.t() | nil
  def at(%{"published" => ts}) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _offset} -> DateTime.truncate(dt, :second)
      _ -> nil
    end
  end

  def at(_), do: nil

  @doc "Stamp `published_at` from the object's `published`, when present."
  @spec stamp(Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def stamp(changeset, object) do
    case at(object) do
      nil -> changeset
      dt -> Ecto.Changeset.put_change(changeset, :published_at, dt)
    end
  end
end
