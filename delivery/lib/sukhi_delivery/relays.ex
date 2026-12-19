# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiDelivery.Relays do
  @moduledoc """
  The inbox URLs of accepted relays, from the store (`SukhiDelivery.Store`).
  The rest of relay CRUD lives on the gateway.
  """

  @doc "Return inbox URLs of all accepted relays."
  def get_active_inbox_urls, do: SukhiDelivery.Store.relay_inboxes()
end
