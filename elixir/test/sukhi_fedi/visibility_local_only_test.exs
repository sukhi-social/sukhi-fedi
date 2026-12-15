# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.VisibilityLocalOnlyTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.Visibility

  test "local_only?/1 is true only for a note that says so" do
    assert Visibility.local_only?(%{local_only: true})
    refute Visibility.local_only?(%{local_only: false})
    # written before the flag was kept: read as going out
    refute Visibility.local_only?(%{visibility: "public"})
    refute Visibility.local_only?(nil)
  end

  test "shown_to_peers?/1 wants public and not kept on this server" do
    assert Visibility.shown_to_peers?(%{visibility: "public", local_only: false})
    refute Visibility.shown_to_peers?(%{visibility: "public", local_only: true})

    for v <- ["unlisted", "followers", "direct"] do
      refute Visibility.shown_to_peers?(%{visibility: v, local_only: false})
    end
  end
end
