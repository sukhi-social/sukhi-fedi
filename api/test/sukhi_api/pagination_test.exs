# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.PaginationTest do
  use ExUnit.Case, async: true

  alias SukhiApi.Pagination

  test "a cursor goes to the gateway as the client sent it (it reads the ID, once)" do
    id = "019a0000-0000-7000-8000-000000000001"

    assert %{max_id: ^id, since_id: nil, min_id: "s1kabc", limit: 5} =
             Pagination.parse_opts("max_id=#{id}&since_id=%20&min_id=s1kabc&limit=5")
  end
end
