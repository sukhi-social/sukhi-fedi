# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Schema.PullPending do
  @moduledoc """
  A notified head not yet pulled.
  """

  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "pull_pending" do
    field(:host, :string)
    field(:actor_uri, :string)
    field(:head, :integer)
    field(:received_at, :naive_datetime_usec)
  end
end
