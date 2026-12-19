# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.MediaTest do
  # The Matrix content repository, as far as it goes without the object
  # store: the names of files, and what is refused before the store is
  # asked. A round trip through the store is in
  # test/integration/matrix_media_test.exs.
  use ExUnit.Case, async: false

  import Plug.Test

  alias SukhiFedi.Matrix.Client.{Auth, Media, Profile}

  @alice %Auth{
    user_id: "@alice:sukhi.social",
    device_id: "ALICEPHONE",
    account: %{id: "0193b6a4-0000-7000-8000-000000000001", display_name: "Alice"}
  }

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

  defp media_id("mxc://sukhi.social/" <> id), do: id

  test "config says how large a file may be" do
    assert {200, %{"m.upload.size" => 8_388_608}} = Media.config(@alice)
  end

  test "a file uploaded here has an mxc URI naming its key, and only such a file" do
    mxc = Media.mxc_of_url("https://sukhi.social/uploads/acc/abc.png")
    assert "mxc://sukhi.social/" <> id = mxc
    assert id =~ ~r/\A[A-Za-z0-9_-]+\z/
    assert Base.url_decode64!(id, padding: false) == "acc/abc.png"

    assert Media.mxc_of_url("https://elsewhere.example/x.png") == nil
    assert Media.mxc_of_url(nil) == nil
  end

  test "a profile's picture is its avatar when it was uploaded here" do
    account = %{display_name: "Alice", avatar_url: "https://sukhi.social/uploads/acc/me.png"}
    assert %{"displayname" => "Alice", "avatar_url" => "mxc://sukhi.social/" <> _} = Profile.own(%Auth{@alice | account: account})

    elsewhere = %{display_name: "", avatar_url: "https://cdn.example/me.png"}
    assert Profile.own(%Auth{@alice | account: elsewhere}) == %{}
  end

  test "a file of another server, or a name that is no key, is not found" do
    id = media_id(Media.mxc_of_url("https://sukhi.social/uploads/acc/abc.png"))

    assert {404, %{"errcode" => "M_NOT_FOUND", "error" => "No such file"}} =
             Media.download(conn(:get, "/"), @alice, "matrix.org", id)

    assert {404, %{"error" => "No such file"}} = Media.download(conn(:get, "/"), @alice, "sukhi.social", "!!!")

    climbing = Base.url_encode64("acc/../../etc", padding: false)
    assert {404, %{"error" => "No such file"}} = Media.download(conn(:get, "/"), @alice, "sukhi.social", climbing)

    # a good name reaches the store, which this server does not have here
    assert {404, %{"error" => "This server has no place for files"}} =
             Media.download(conn(:get, "/"), @alice, "sukhi.social", id, "abc.png")
  end

  test "an upload: empty is refused, too large is refused before it is all read, and no store is said" do
    assert {_, {400, %{"errcode" => "M_BAD_JSON"}}} = Media.upload(conn(:post, "/", ""), @alice)

    huge = :binary.copy("a", 8 * 1024 * 1024 + 1)
    assert {_, {413, %{"errcode" => "M_TOO_LARGE"}}} = Media.upload(conn(:post, "/", huge), @alice)

    conn = conn(:post, "/?filename=note", "hello") |> Plug.Conn.put_req_header("content-type", "text/plain")
    assert {_, {503, %{"errcode" => "M_UNKNOWN"}}} = Media.upload(conn, @alice)
  end
end
