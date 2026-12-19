# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiShared.Schema.PullPeerStat do
  @moduledoc """
  The same fields as `SukhiFedi.Schema.PullPeerStat`, which this app cannot see.
  """

  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "pull_peer_stats" do
    field(:host, :string)
    field(:kind, :string)
    field(:n, :integer, default: 0)
    field(:last_at, :naive_datetime_usec)
  end
end
