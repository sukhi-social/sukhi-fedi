# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.ClientRegistrationTest do
  # What a Matrix client may register. Every case here is refused before
  # anything is stored; registering for real is in
  # test/integration/matrix_client_test.exs.
  use ExUnit.Case, async: false

  alias SukhiFedi.Matrix.ClientRegistration

  setup do
    prev = Application.get_env(:sukhi_fedi, :domain)
    Application.put_env(:sukhi_fedi, :domain, "sukhi.social")

    on_exit(fn ->
      if prev, do: Application.put_env(:sukhi_fedi, :domain, prev), else: Application.delete_env(:sukhi_fedi, :domain)
    end)
  end

  @element %{
    "client_name" => "Element",
    "client_uri" => "https://element.io",
    "application_type" => "native",
    "redirect_uris" => ["io.element.app:/callback"],
    "token_endpoint_auth_method" => "none",
    "grant_types" => ["authorization_code", "refresh_token"],
    "response_types" => ["code"]
  }

  defp refused(meta), do: ClientRegistration.register(meta)

  test "a body that is not an object is refused" do
    assert {:error, "invalid_client_metadata", _} = refused(["not", "an", "object"])
  end

  test "client_uri is required, https, without userinfo, and not this server" do
    assert {:error, "invalid_client_metadata", _} = refused(Map.delete(@element, "client_uri"))
    assert {:error, "invalid_client_metadata", _} = refused(%{@element | "client_uri" => "http://element.io"})
    assert {:error, "invalid_client_metadata", _} = refused(%{@element | "client_uri" => "https://me@element.io"})

    assert {:error, "invalid_client_metadata", "client_uri may not be on this server"} =
             refused(%{@element | "client_uri" => "https://SUKHI.social/app"})
  end

  test "application_type is web or native" do
    assert {:error, "invalid_client_metadata", _} = refused(%{@element | "application_type" => "desktop"})
  end

  test "a native client's private scheme must be its own host, backwards" do
    assert {:error, "invalid_redirect_uri", _} =
             refused(%{@element | "redirect_uris" => ["com.evil.app:/callback"]})

    # a scheme with no dot is anyone's
    assert {:error, "invalid_redirect_uri", _} = refused(%{@element | "redirect_uris" => ["element:/callback"]})
    # a private scheme with an authority is not one
    assert {:error, "invalid_redirect_uri", _} =
             refused(%{@element | "redirect_uris" => ["io.element.app://evil.example/cb"]})
  end

  test "a web client may only send codes to https on its own host" do
    web = %{@element | "application_type" => "web"}

    assert {:error, "invalid_redirect_uri", _} = refused(%{web | "redirect_uris" => ["io.element.app:/callback"]})
    assert {:error, "invalid_redirect_uri", _} = refused(%{web | "redirect_uris" => ["http://localhost:8080/cb"]})
    assert {:error, "invalid_redirect_uri", _} = refused(%{web | "redirect_uris" => ["https://element.io.evil.example/cb"]})
    assert {:error, "invalid_redirect_uri", _} = refused(%{web | "redirect_uris" => ["https://notelement.io/cb"]})
  end

  test "a web client above this server may not send codes to this server" do
    web = %{@element | "application_type" => "web"}
    Application.put_env(:sukhi_fedi, :domain, "fedi.example.org")

    for redirect <- ["https://fedi.example.org/x", "https://FEDI.example.org/x"] do
      assert {:error, "invalid_redirect_uri", _} =
               refused(%{web | "client_uri" => "https://example.org", "redirect_uris" => [redirect]})
    end
  end

  test "redirect URIs carry no fragment or space, and there are 1 to 10" do
    assert {:error, "invalid_redirect_uri", _} = refused(%{@element | "redirect_uris" => ["io.element.app:/cb#x"]})
    assert {:error, "invalid_redirect_uri", _} = refused(%{@element | "redirect_uris" => ["io.element.app:/a b"]})
    assert {:error, "invalid_redirect_uri", _} = refused(%{@element | "redirect_uris" => []})
    assert {:error, "invalid_redirect_uri", _} = refused(%{@element | "redirect_uris" => "io.element.app:/callback"})

    many = for n <- 1..11, do: "io.element.app:/cb#{n}"
    assert {:error, "invalid_redirect_uri", _} = refused(%{@element | "redirect_uris" => many})
  end

  test "only public clients that get codes are registered" do
    assert {:error, "invalid_client_metadata", _} =
             refused(%{@element | "token_endpoint_auth_method" => "client_secret_basic"})

    assert {:error, "invalid_client_metadata", _} = refused(Map.delete(@element, "token_endpoint_auth_method"))
    assert {:error, "invalid_client_metadata", _} = refused(%{@element | "grant_types" => ["implicit"]})
    assert {:error, "invalid_client_metadata", _} = refused(%{@element | "grant_types" => ["refresh_token"]})
    assert {:error, "invalid_client_metadata", _} = refused(%{@element | "response_types" => ["token"]})
  end
end
