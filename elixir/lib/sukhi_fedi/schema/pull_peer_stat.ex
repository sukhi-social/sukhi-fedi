# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Schema.PullPeerStat do
  @moduledoc """
  Counters per peer host and kind.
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
