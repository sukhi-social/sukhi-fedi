# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiDelivery.Schema.PullLog do
  @moduledoc """
  The same fields as `SukhiFedi.Schema.PullLog`, which this app cannot see.
  """

  use Ecto.Schema

  schema "pull_log" do
    field(:account_id, :integer)
    field(:seq, :integer)
    field(:activity_id, :string)
    field(:body, :map)
    field(:inserted_at, :naive_datetime_usec, autogenerate: {NaiveDateTime, :utc_now, []})
  end
end
