# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiDelivery.Schema.PushSubscription do
  @moduledoc """
  The same fields as `SukhiFedi.Schema.PushSubscription`, which this app cannot see.
  """

  use Ecto.Schema

  schema "push_subscriptions" do
    field(:account_id, :integer)
    field(:endpoint, :string)
    field(:p256dh_key, :string)
    field(:auth_key, :string)
    field(:alerts, :map)
    timestamps()
  end
end
