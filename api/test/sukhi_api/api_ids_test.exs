# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.ApiIdsTest do
  use ExUnit.Case, async: false

  alias SukhiApi.ApiIds

  @uuid "019a0000-0000-7000-8000-000000000001"
  @other "019a0000-0000-7000-8000-000000000002"

  # The gateway's `Views.Ids.to_uuids/1`, for a table of known IDs; it notes each call.
  defmodule FakeIds do
    def call(SukhiFedi.Views.Ids, :to_uuids, [pairs], _timeout) do
      send(self(), {:asked, pairs})

      known = %{
        {"12", :status} => "019a0000-0000-7000-8000-000000000001",
        {"12", :account} => "019a0000-0000-7000-8000-000000000002",
        {"12", :poll} => "019a0000-0000-7000-8000-000000000003",
        {"12", :media} => "019a0000-0000-7000-8000-000000000004",
        {"s1kon20261127t09z13b24vcf2tpy8vep2a", :status} => "019a0000-0000-7000-8000-000000000001"
      }

      {:ok, Enum.map(pairs, &Map.get(known, &1))}
    end
  end

  defmodule Down do
    def call(_, _, _, _), do: {:error, :not_connected}
  end

  setup do
    prev = Application.get_env(:sukhi_api, :gateway_rpc_impl)
    Application.put_env(:sukhi_api, :gateway_rpc_impl, FakeIds)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:sukhi_api, :gateway_rpc_impl, prev),
        else: Application.delete_env(:sukhi_api, :gateway_rpc_impl)
    end)
  end

  defp req(params, query \\ ""), do: %{path_params: params, query: query}

  test "a UUID passes without asking the gateway" do
    r = req(%{"id" => @uuid})
    assert ApiIds.to_uuids(r, "/api/v1/statuses/:id") == r
    refute_received {:asked, _}
  end

  test "the route says what an old number numbered" do
    assert %{path_params: %{"id" => @uuid}} =
             ApiIds.to_uuids(req(%{"id" => "12"}), "/api/v1/statuses/:id/favourite")

    assert %{path_params: %{"id" => @other}} =
             ApiIds.to_uuids(req(%{"id" => "12"}), "/api/v1/accounts/:id")
  end

  test "Bonfire's group routes name an account, as /api/v1/accounts/:id/follow does" do
    assert %{path_params: %{"id" => @other}} =
             ApiIds.to_uuids(req(%{"id" => "12"}), "/api/v1-bonfire/groups/:id/join")
  end

  test "an s1 ID becomes its UUID" do
    assert %{path_params: %{"id" => @uuid}} =
             ApiIds.to_uuids(
               req(%{"id" => "s1kon20261127t09z13b24vcf2tpy8vep2a"}),
               "/api/v1/statuses/:id"
             )
  end

  test "a timeline's cursors are statuses; other query keys stay as they were" do
    r =
      ApiIds.to_uuids(
        req(%{}, "max_id=12&types[]=a&types[]=b&limit=5"),
        "/api/v1/timelines/home"
      )

    assert URI.query_decoder(r.query) |> Enum.to_list() ==
             [{"max_id", @uuid}, {"types[]", "a"}, {"types[]", "b"}, {"limit", "5"}]
  end

  test "an ID the gateway cannot place, or another route's ID, stays as it came" do
    r = req(%{"id" => "99"})
    assert ApiIds.to_uuids(r, "/api/v1/statuses/:id") == r

    lists = req(%{"id" => "12"})
    assert ApiIds.to_uuids(lists, "/api/v1/timelines/list/:id") == lists
    refute_received {:asked, [{"12", _}]}
  end

  test "with the gateway down, the request stays as it came" do
    Application.put_env(:sukhi_api, :gateway_rpc_impl, Down)
    r = req(%{"id" => "12"})
    assert ApiIds.to_uuids(r, "/api/v1/statuses/:id") == r
  end

  test "a poll's and a media attachment's number are read as theirs" do
    assert %{path_params: %{"id" => "019a0000-0000-7000-8000-000000000003"}} =
             ApiIds.to_uuids(req(%{"id" => "12"}), "/api/v1/polls/:id/votes")

    assert %{path_params: %{"id" => "019a0000-0000-7000-8000-000000000004"}} =
             ApiIds.to_uuids(req(%{"id" => "12"}), "/api/v1/media/:id")
  end

  test "a conversation's statuses are paged by status IDs; the conversation's own ID passes" do
    r = ApiIds.to_uuids(req(%{"id" => "12"}, "max_id=12&limit=5"), "/api/v1/conversations/:id/statuses")

    assert r.path_params == %{"id" => "12"}
    assert URI.decode_query(r.query) == %{"max_id" => @uuid, "limit" => "5"}
  end
end
