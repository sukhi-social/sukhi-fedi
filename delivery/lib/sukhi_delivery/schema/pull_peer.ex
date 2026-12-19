# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiDelivery.Schema.PullPeer do
  @moduledoc """
  The same fields as `SukhiFedi.Schema.PullPeer`, which this app cannot see.
  """

  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "pull_peers" do
    field(:host, :string)
    field(:notified_through, Ecto.UUID)
    field(:notified_at, :naive_datetime_usec)
    field(:failures, :integer, default: 0)
    field(:last_error, :string)
  end
end
