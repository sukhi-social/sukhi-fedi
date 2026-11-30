# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiDelivery.Outbox.PayloadTest do
  use ExUnit.Case, async: true

  alias SukhiDelivery.Outbox.Payload

  describe "maybe_put_audience_cc/2 (FEP-1b12: a remote group rides cc)" do
    test "only a literal true asks for it" do
      assert %{audienceCc: true} = Payload.maybe_put_audience_cc(%{}, true)
    end

    test "anything else leaves the payload as it was" do
      for v <- [false, nil, "true", 1] do
        assert Payload.maybe_put_audience_cc(%{a: 1}, v) == %{a: 1}
      end
    end
  end
end
