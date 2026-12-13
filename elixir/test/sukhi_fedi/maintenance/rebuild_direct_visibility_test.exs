# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Maintenance.RebuildDirectVisibilityTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.Maintenance.RebuildDirectVisibility

  @ap_id "https://remote.example/notes/1"
  @public "https://www.w3.org/ns/activitystreams#Public"

  describe "verdict/2" do
    test "widens only on the fetched document that names the stored note" do
      assert {:rewrite, "public"} =
               RebuildDirectVisibility.verdict(@ap_id, %{"id" => @ap_id, "to" => [@public]})

      assert {:rewrite, "public"} =
               RebuildDirectVisibility.verdict(@ap_id, %{
                 "id" => @ap_id,
                 "to" => [%{"id" => @public}]
               })
    end

    test "a document with another id (a redirect elsewhere) keeps the row direct" do
      other = %{"id" => "https://remote.example/notes/2", "to" => [@public]}
      assert :keep = RebuildDirectVisibility.verdict(@ap_id, other)
      assert :keep = RebuildDirectVisibility.verdict(@ap_id, Map.delete(other, "id"))
    end

    test "only a Public address widens: followers-only keeps the row direct" do
      assert {:rewrite, "unlisted"} =
               RebuildDirectVisibility.verdict(@ap_id, %{"id" => @ap_id, "cc" => [@public]})

      assert :keep =
               RebuildDirectVisibility.verdict(@ap_id, %{
                 "id" => @ap_id,
                 "to" => [%{"id" => "https://remote.example/users/a/followers"}]
               })
    end

    test "a document that is still direct keeps the row" do
      assert :keep =
               RebuildDirectVisibility.verdict(@ap_id, %{
                 "id" => @ap_id,
                 "to" => ["https://here.example/users/a"]
               })
    end
  end
end
