# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Servers do
  @moduledoc """
  Another server's record (`SukhiFedi.Views.Server`), one per domain. What used to be four tables
  are parts of it: a block (`block_severity`), the bubble (`bubble`), the map (`on_map`) and the
  watch (`watcher_id`). Setting a part puts it on the domain's record, making the record when
  there is none yet; taking a part away leaves the record.

  This module is the one place that finds a domain's record and writes a part of it; the
  modules that own a part (moderation, the map, the nodeinfo monitor) say which part and why.
  """

  alias SukhiFedi.Repo
  alias SukhiFedi.Views.Server

  @doc "The record of `domain`, or nil."
  @spec get(String.t()) :: %Server{} | nil
  def get(domain) when is_binary(domain), do: Repo.get_by(Server, domain: normalize(domain))

  @doc """
  A changeset that puts `changes` on the record of `domain`: an insert when there is no record
  yet, an update when there is (`Ecto.Multi.insert_or_update/3`, `Repo.insert_or_update/1`).
  """
  @spec put(String.t(), map()) :: Ecto.Changeset.t()
  def put(domain, changes) when is_binary(domain) and is_map(changes) do
    domain = normalize(domain)
    Server.changeset(get(domain) || %Server{}, Map.put(changes, :domain, domain))
  end

  defp normalize(domain), do: domain |> String.trim() |> String.downcase()
end
