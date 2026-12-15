# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Web.UploadsTest do
  # How an upload leaves the store, whichever door it goes out of: what is
  # decided without the store itself.
  use ExUnit.Case, async: false

  import Plug.Test

  alias SukhiFedi.Web.Uploads

  setup do
    prev = for k <- [:domain, :s3], do: {k, Application.get_env(:sukhi_fedi, k)}

    on_exit(fn ->
      for {k, v} <- prev,
          do: if(v == nil, do: Application.delete_env(:sukhi_fedi, k), else: Application.put_env(:sukhi_fedi, k, v))
    end)

    Application.put_env(:sukhi_fedi, :domain, "sukhi.social")
    Application.put_env(:sukhi_fedi, :s3, enabled: false)
    :ok
  end

  test "a path that climbs is 400; with no store, 503" do
    assert Uploads.serve(conn(:get, "/uploads/../x"), ["..", "x"]).status == 400
    assert Uploads.serve(conn(:get, "/uploads/a/b.png"), ["a", "b.png"]).status == 503
    assert Uploads.fetch("a/b.png") == {:error, :not_configured}
  end

  test "a file goes out as data: sandboxed, not sniffed, a download unless it is media" do
    conn = Uploads.send_file_body(conn(:get, "/"), "PNG", "image/png")
    assert conn.status == 200
    assert Plug.Conn.get_resp_header(conn, "content-security-policy") == ["default-src 'none'; sandbox"]
    assert Plug.Conn.get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert Plug.Conn.get_resp_header(conn, "content-disposition") == ["inline"]

    conn = Uploads.send_file_body(conn(:get, "/"), "<svg/>", "image/svg+xml", "絵 1.svg")
    assert Plug.Conn.get_resp_header(conn, "content-disposition") == ["attachment; filename*=UTF-8''%E7%B5%B5%201.svg"]

    conn = Uploads.send_file_body(conn(:get, "/"), "<p>", "text/html; charset=utf-8")
    assert Plug.Conn.get_resp_header(conn, "content-disposition") == ["attachment"]
  end

  test "the key of a file uploaded here, and of nothing else" do
    assert Uploads.key_of_url("https://sukhi.social/uploads/acc/abc.png") == "acc/abc.png"
    assert Uploads.key_of_url("https://elsewhere.example/uploads/acc/abc.png") == nil
    assert Uploads.key_of_url("https://sukhi.social/proxy/avatar/1") == nil
    assert Uploads.key_of_url("https://sukhi.social/uploads/acc/../x") == nil
    assert Uploads.key_of_url("https://sukhi.social/uploads/") == nil
    assert Uploads.key_of_url(nil) == nil

    Application.put_env(:sukhi_fedi, :domain, "localhost:4000")
    assert Uploads.key_of_url("http://localhost:4000/uploads/a.png") == "a.png"
  end

  test "a type from the name" do
    assert Uploads.content_type("a/b.PNG") == "image/png"
    assert Uploads.content_type("a/b") == "application/octet-stream"
  end
end
