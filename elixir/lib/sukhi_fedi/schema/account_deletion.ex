# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Schema.AccountDeletion do
  @moduledoc """
  One request to close an account. Live while neither `cancelled_at` nor
  `finished_at` is set. See `SukhiFedi.AccountDeletion`.
  """
  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  @foreign_key_type Ecto.UUID

  schema "account_deletions" do
    field(:account_id, Ecto.UUID)
    field(:requested_at, :utc_datetime)
    field(:scheduled_for, :utc_datetime)
    field(:cancelled_at, :utc_datetime)
    field(:started_at, :utc_datetime)
    field(:finished_at, :utc_datetime)
  end
end
