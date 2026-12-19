# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiShared.UuidTest do
  use ExUnit.Case, async: true

  alias SukhiShared.Uuid

  @id "019a0000-0000-7000-8000-000000000001"

  test "text is read as the lower-case form" do
    assert Uuid.cast(@id) == {:ok, @id}
    assert Uuid.cast(String.upcase(@id)) == {:ok, @id}
  end

  test "the raw 16 bytes are not an id from outside" do
    {:ok, raw} = Ecto.UUID.dump(@id)
    assert Uuid.cast(raw) == :error
  end

  test "anything else is not one" do
    assert Uuid.cast("not-a-uuid") == :error
    assert Uuid.cast(1) == :error
    assert Uuid.cast(nil) == :error
  end
end
