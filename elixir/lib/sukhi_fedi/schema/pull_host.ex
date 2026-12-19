# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Schema.PullHost do
  @moduledoc """
  When to pull from a host next.
  """

  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "pull_hosts" do
    field(:host, :string)
    field(:next_pull_at, :naive_datetime_usec)
    field(:failures, :integer, default: 0)
    field(:last_ok_at, :naive_datetime_usec)
    field(:last_error, :string)
  end
end
