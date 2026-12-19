# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.MastodonModerationReportTest do
  use ExUnit.Case, async: false

  alias SukhiApi.Capabilities.MastodonModeration

  @viewer "019a0000-0000-7000-8000-000000000001"
  @target "019a0000-0000-7000-8000-000000000002"
  @note "019a0000-0000-7000-8000-000000000003"

  # The gateway: `Views.Ids.to_uuids/1` for a table of old numbers, and the report it files. Each
  # call is noted in the test's own mailbox.
  defmodule FakeRpc do
    def call(mod, fun, args), do: call(mod, fun, args, 5_000)

    def call(SukhiFedi.Views.Ids, :to_uuids, [pairs], _t) do
      send(self(), {:asked, pairs})

      known = %{
        {"12", :account} => "019a0000-0000-7000-8000-000000000002",
        {"34", :note} => "019a0000-0000-7000-8000-000000000003"
      }

      {:ok, Enum.map(pairs, &Map.get(known, &1))}
    end

    def call(SukhiFedi.Addons.Moderation, :create_report, [attrs], _t) do
      send(self(), {:report, attrs})

      {:ok,
       %{
         id: "019a0000-0000-7000-8000-0000000000aa",
         comment: attrs.comment,
         registered_at: ~U[2026-12-12 00:00:00Z]
       }}
    end

    def call(_, _, _, _), do: {:error, :not_connected}
  end

  setup do
    prev = Application.get_env(:sukhi_api, :gateway_rpc_impl)
    Application.put_env(:sukhi_api, :gateway_rpc_impl, FakeRpc)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:sukhi_api, :gateway_rpc_impl, prev),
        else: Application.delete_env(:sukhi_api, :gateway_rpc_impl)
    end)
  end

  defp report(body),
    do:
      MastodonModeration.create_report(%{
        assigns: %{current_account: %{id: @viewer}},
        body: JSON.encode!(body)
      })

  test "an account and a status named by an old number are the ones the report is about" do
    assert {:ok, %{status: 200}} = report(%{account_id: "12", status_ids: ["34"], comment: "spam"})

    assert_received {:asked, [{"12", :account}, {"34", :note}]}
    assert_received {:report, %{target_id: @target, note_id: @note, comment: "spam"}}
  end

  test "UUIDs need no question to the gateway" do
    assert {:ok, %{status: 200}} = report(%{account_id: @target, status_ids: [@note]})

    refute_received {:asked, _}
    assert_received {:report, %{target_id: @target, note_id: @note}}
  end

  test "a report of an account alone stays valid" do
    assert {:ok, %{status: 200}} = report(%{account_id: @target})

    assert_received {:report, %{target_id: @target, note_id: nil}}
  end

  test "an account no one numbered is not filed" do
    assert {:ok, %{status: 422}} = report(%{account_id: "999", status_ids: ["34"]})

    refute_received {:report, _}
  end
end
