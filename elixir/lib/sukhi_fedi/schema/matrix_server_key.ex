# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Schema.MatrixServerKey do
  @moduledoc """
  One ed25519 key this server signs Matrix with. Read and written only by
  `SukhiFedi.Matrix.ServerKeys`. `signing_seed` is the 32-byte private half:
  `redact: true`, and on `SukhiFedi.RpcGate`'s secret list.
  """
  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}

  @type t :: %__MODULE__{}

  schema "matrix_server_keys" do
    field(:key_id, :string)
    field(:signing_seed, :binary, redact: true)
    field(:public_key, :string)
    field(:slot, :string)
    field(:expired_at, :utc_datetime_usec)
    field(:created_at, :utc_datetime_usec, read_after_writes: true)
  end
end
