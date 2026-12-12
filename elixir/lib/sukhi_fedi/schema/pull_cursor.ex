# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Schema.PullCursor do
  @moduledoc """
  Where we are in a remote actor's log.
  """

  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "pull_cursors" do
    field(:actor_uri, :string)
    field(:host, :string)
    field(:seq, :integer)
    field(:updated_at, :naive_datetime_usec)
  end
end
