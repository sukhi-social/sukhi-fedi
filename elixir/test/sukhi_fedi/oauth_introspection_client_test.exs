# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.OAuthIntrospectionClientTest do
  # Who counts as the introspection client, and that it neither waits in the
  # admission queue nor counts against the rate limit. No DB.
  use ExUnit.Case, async: false

  import Plug.Test

  alias SukhiFedi.OAuth.{Introspection, Metadata}
  alias SukhiFedi.Web.{AdmissionQueue, Router}

  @secret String.duplicate("s", 32)
  @encoded Base.encode64("sukhi-matrix:" <> @secret)

  setup do
    previous =
      for key <- [:introspection_client, :domain, :disabled_addons],
          do: {key, Application.get_env(:sukhi_fedi, key)}

    Application.put_env(:sukhi_fedi, :introspection_client, {"sukhi-matrix", @secret})
    Application.put_env(:sukhi_fedi, :domain, "sukhi.social")

    on_exit(fn ->
      for {key, value} <- previous do
        if value == nil,
          do: Application.delete_env(:sukhi_fedi, key),
          else: Application.put_env(:sukhi_fedi, key, value)
      end
    end)
  end

  defp ask(authorization, path \\ "/oauth/introspect") do
    conn(:post, path) |> Plug.Conn.put_req_header("authorization", authorization)
  end

  test "the scheme's name in any case, the credentials exactly" do
    for scheme <- ["Basic ", "basic ", "BASIC "],
        do: assert(Introspection.client?(scheme <> @encoded))

    refute Introspection.client?("Bearer " <> @encoded)
    refute Introspection.client?("Basic " <> Base.encode64("sukhi-matrix:wrong"))
    refute Introspection.client?("Basic")
  end

  test "the client is neither queued nor counted; anyone else is both" do
    for path <- ["/oauth/introspect", "/oauth/resource/users/seen"] do
      client = ask("Basic " <> @encoded, path)
      refute AdmissionQueue.heavy?(client)
      assert Router.uncounted?(client)
    end

    for other <- [ask("Basic bm8="), ask("Basic " <> @encoded, "/oauth/token")] do
      assert AdmissionQueue.heavy?(other)
      refute Router.uncounted?(other)
    end
  end

  test "the endpoint is named only where it is served" do
    Application.put_env(:sukhi_fedi, :disabled_addons, [])
    assert Metadata.document(false)["introspection_endpoint"]

    Application.put_env(:sukhi_fedi, :disabled_addons, [:mastodon_api])
    refute Metadata.document(false)["introspection_endpoint"]
  end
end
