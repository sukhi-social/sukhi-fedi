# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.MatrixServerKeysTest do
  @moduledoc """
  `SukhiFedi.Matrix.ServerKeys` against the real table: the first use makes
  one current key, every later use (and every node) signs with that one, and
  a retired key stays listed.

      make test-pgrust ARGS="test/integration/matrix_server_keys_test.exs"
  """

  use SukhiFedi.IntegrationCase, async: false

  import Plug.Test

  @moduletag :integration

  alias Polyjuice.Util.Ed25519.VerifyKey
  alias SukhiFedi.AccountRepo
  alias SukhiFedi.Matrix.ServerKeys
  alias SukhiFedi.Schema.MatrixServerKey
  alias SukhiFedi.Web.Router

  setup do
    AccountRepo.delete_all(MatrixServerKey)
    ServerKeys.forget()

    prev =
      for k <- [:enabled_addons, :disabled_addons, :matrix_configured, :domain],
          do: {k, Application.get_env(:sukhi_fedi, k)}

    on_exit(fn ->
      ServerKeys.forget()

      for {k, v} <- prev do
        if v == nil,
          do: Application.delete_env(:sukhi_fedi, k),
          else: Application.put_env(:sukhi_fedi, k, v)
      end
    end)

    Application.put_env(:sukhi_fedi, :domain, "sukhi.social")
    :ok
  end

  defp current_rows, do: AccountRepo.all(MatrixServerKey)

  defp verify_key(%{"verify_keys" => keys}) do
    [{"ed25519:" <> version, %{"key" => key}}] = Map.to_list(keys)
    VerifyKey.from_base64(key, version)
  end

  test "the first use makes one key, and later uses sign with it" do
    doc = ServerKeys.document()

    assert [%MatrixServerKey{slot: "current", key_id: key_id}] = current_rows()
    assert Map.keys(doc["verify_keys"]) == [key_id]
    assert Polyjuice.Util.JSON.signed?(doc, "sukhi.social", verify_key(doc))

    # Read back from the table, not only from this node's cache.
    ServerKeys.forget()
    assert Map.keys(ServerKeys.document()["verify_keys"]) == [key_id]
    assert length(current_rows()) == 1
  end

  test "nodes racing to make the first key end with one" do
    ids =
      1..8
      |> Task.async_stream(
        fn _ ->
          ServerKeys.forget()
          ServerKeys.signing_key() |> Polyjuice.Util.SigningKey.id()
        end,
        max_concurrency: 8
      )
      |> Enum.map(fn {:ok, id} -> id end)
      |> Enum.uniq()

    assert [%MatrixServerKey{key_id: key_id}] = current_rows()
    assert ids == [key_id]
  end

  test "a retired key is listed as old, and the current one still signs" do
    retired = %{ServerKeys.new_key() | expired_at: ~U[2026-12-01 00:00:00.000000Z]}
    {:ok, retired} = AccountRepo.insert(retired)

    doc = ServerKeys.document()

    assert %{"key" => key, "expired_ts" => ts} = doc["old_verify_keys"][retired.key_id]
    assert key == retired.public_key
    assert ts == DateTime.to_unix(retired.expired_at, :millisecond)
    refute Map.has_key?(doc["verify_keys"], retired.key_id)
    assert Polyjuice.Util.JSON.signed?(doc, "sukhi.social", verify_key(doc))
  end

  test "the router serves the key document while the addon is on, the old path too" do
    Application.put_env(:sukhi_fedi, :enabled_addons, :all)
    Application.put_env(:sukhi_fedi, :disabled_addons, [])
    Application.put_env(:sukhi_fedi, :matrix_configured, true)

    for path <- ["/_matrix/key/v2/server", "/_matrix/key/v2/server/ed25519:whatever"] do
      conn = Router.call(conn(:get, path), Router.init([]))

      assert conn.status == 200, path
      doc = JSON.decode!(conn.resp_body)
      assert doc["server_name"] == "sukhi.social"
      assert Polyjuice.Util.JSON.signed?(doc, "sukhi.social", verify_key(doc))
    end
  end
end
