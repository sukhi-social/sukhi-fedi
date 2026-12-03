# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Schema.PushSubscription do
  use Ecto.Schema
  use Ecto.Hosi.Schema

  # the catalog's unique indexes, kept by the store
  hosi_unique(:endpoint)

  schema "push_subscriptions" do
    belongs_to(:account, SukhiFedi.Schema.Account, type: :string)
    field(:endpoint, :string)
    field(:p256dh_key, :string)
    field(:auth_key, :string)
    field(:alerts, :map)
    timestamps()
  end
end
