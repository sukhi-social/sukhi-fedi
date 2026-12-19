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

  describe "reply_inbox_for/1 — the parent's author only when the reply is public" do
    @parent "https://mastodon.example/users/alice/statuses/110000000000000000"

    test "a followers-only reply does not reach an unaddressed parent author" do
      for v <- ["followers", "direct", "anything-else"] do
        assert Notes.reply_inbox_for(%{"visibility" => v, "in_reply_to_ap_id" => @parent}) == []
      end
    end

    test "a public or unlisted reply reaches the parent's author" do
      for v <- [nil, "public", "unlisted"] do
        assert Notes.reply_inbox_for(%{"visibility" => v, "in_reply_to_ap_id" => @parent}) ==
                 ["https://mastodon.example/users/alice/inbox"]
      end
    end
  end
end
