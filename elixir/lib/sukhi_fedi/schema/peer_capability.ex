# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Schema.PeerCapability do
  @moduledoc """
  What a peer host offered (pull federation).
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
