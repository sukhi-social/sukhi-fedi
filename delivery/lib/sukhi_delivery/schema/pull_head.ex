# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiDelivery.Schema.PullHead do
  @moduledoc """
  The same fields as `SukhiFedi.Schema.PullHead`, which this app cannot see.
  """

  use Ecto.Schema

  schema "pull_heads" do
    field(:account_id, :integer)
    field(:seq, :integer, default: 0)
    field(:pruned_through, :integer, default: 0)
  end
end
