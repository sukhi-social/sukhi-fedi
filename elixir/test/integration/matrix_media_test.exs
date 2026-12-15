# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.MatrixMediaTest do
  @moduledoc """
  A file through the Matrix content repository and back, in the object
  store (`SukhiFedi.Matrix.Client.Media`).

      docker compose -f docker-compose.test.yml up -d
      mix test --only integration test/integration/matrix_media_test.exs
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import Plug.Test

  alias SukhiFedi.Matrix.Client.{Auth, Media}

  setup do
    _ = SukhiFedi.Addons.Media.Bootstrap.ensure_bucket()
    prev = Application.get_env(:sukhi_fedi, :domain)
    Application.put_env(:sukhi_fedi, :domain, "sukhi.social")

    on_exit(fn ->
      if prev, do: Application.put_env(:sukhi_fedi, :domain, prev), else: Application.delete_env(:sukhi_fedi, :domain)
    end)
  end

  @tag skip: s3_skip()
  test "a file uploaded is downloaded as it was, under its type" do
    account = insert_account!(%SukhiFedi.Schema.Account{username: "alice_matrix_media", display_name: "Alice", summary: "test"})
    who = %Auth{user_id: "@alice_matrix_media:sukhi.social", device_id: "ALICEPHONE", account: account}

    conn =
      conn(:post, "/_matrix/media/v3/upload?filename=memo", "こんにちは")
      |> Plug.Conn.put_req_header("content-type", "text/plain; charset=utf-8")

    assert {_conn, {200, %{"content_uri" => "mxc://sukhi.social/" <> id}}} = Media.upload(conn, who)

    sent = Media.download(conn(:get, "/"), who, "sukhi.social", id, "memo.txt")
    assert sent.status == 200
    assert sent.resp_body == "こんにちは"
    assert ["text/plain" <> _] = Plug.Conn.get_resp_header(sent, "content-type")
    assert Plug.Conn.get_resp_header(sent, "content-disposition") == ["attachment; filename*=UTF-8''memo.txt"]
  end
end
