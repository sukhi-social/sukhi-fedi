# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiDelivery.Outbox.RelaysForTest do
  @moduledoc """
  A relay rebroadcasts to everyone. Notes used to go to relays whatever
  their visibility, so an unlisted or followers-only post was spread
  publicly. Only a public note (or an old payload with no visibility,
  which was always sent as public) may reach a relay.
  """
  use ExUnit.Case, async: true

  alias SukhiDelivery.Outbox.Handlers.Notes

  test "unlisted and followers-only notes never go to relays" do
    for v <- ["unlisted", "followers", "direct", "anything-else"] do
      assert Notes.relays_for(%{"visibility" => v}) == []
    end
  end
end
