# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Schema.DeliveryReceipt do
  @moduledoc """
  A delivery attempt's outcome per activity and inbox.
  """

  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "delivery_receipts" do
    field(:activity_id, :string)
    field(:inbox_url, :string)
    field(:status, :string)
    field(:delivered_at, :naive_datetime_usec)
    field(:inserted_at, :naive_datetime_usec, autogenerate: {NaiveDateTime, :utc_now, []})
  end
end
