# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiShared.Schema.PullStat do
  @moduledoc """
  The same fields as `SukhiFedi.Schema.PullStat`, which this app cannot see.
  """

  use Ecto.Schema

  schema "pull_stats" do
    field(:bucket, :naive_datetime_usec)
    field(:kind, :string)
    field(:n, :integer, default: 0)
    field(:sum_ms, :integer, default: 0)
    field(:max_ms, :integer, default: 0)
  end
end
