# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiShared.Schema.PeerCapability do
  @moduledoc """
  The same fields as `SukhiFedi.Schema.PeerCapability`, which this app cannot see.
  """

  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "peer_capabilities" do
    field(:host, :string)
    field(:hrefs, {:array, :string}, default: [])
    field(:seen_at, :naive_datetime_usec)
    field(:pull_notify, :string)
    field(:pull_stream, :string)
  end
end
