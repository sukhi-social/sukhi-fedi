# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiDelivery.Schema.PullPeer do
  @moduledoc """
  The same fields as `SukhiFedi.Schema.PullPeer`, which this app cannot see.
  """

  use Ecto.Schema

  schema "pull_peers" do
    field(:host, :string)
    field(:notified_through, :integer, default: 0)
    field(:notified_at, :naive_datetime_usec)
    field(:failures, :integer, default: 0)
    field(:last_error, :string)
  end
end
