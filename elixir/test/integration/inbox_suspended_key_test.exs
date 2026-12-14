# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.InboxSuspendedKeyTest do
  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import Plug.Test
  import Plug.Conn

  alias SukhiFedi.Addons.Moderation
  alias SukhiFedi.AP.Ingest
  alias SukhiFedi.FediGolden
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Web.SignedRequest
  alias SukhiShared.{HttpSignature, JWK}

  setup do
    admin =
      %Account{username: "sk_admin", display_name: "sk_admin", summary: ""}
      |> insert_account!()

    {:ok, _} = Moderation.block_instance("evil.example", "suspend", "abuse", admin.id)
    :ok
  end

  describe "a request signed with a suspended host's key" do
    test "is refused before the key is fetched" do
      # evil.example does not resolve; were its key fetched, the answer would
      # be :unverified or an error, not :refused.
      conn = signed_conn("https://evil.example/users/m#main-key")
      assert SignedRequest.verify(conn, "POST", nil) == :refused
    end

    test "a host that is not suspended goes on to verification" do
      conn = signed_conn("https://friendly.invalid/users/m#main-key")
      refute SignedRequest.verify(conn, "POST", nil) == :refused
    end
  end

  describe "Ingest's policy" do
    test "drops an activity signed by a suspended host for an actor elsewhere" do
      activity = %{
        "type" => "Like",
        "actor" => "https://friendly.example/users/m",
        "object" => "https://sukhi.test/notes/1"
      }

      assert Ingest.policy(activity) == :pass
      assert Ingest.run(activity, "evil.example") == :suppressed
    end
  end

  defp signed_conn(key_id) do
    {:ok, private_key} = JWK.private_key(FediGolden.private_key_jwk())
    body = ~s({"type":"Like"})
    url = "https://#{Application.get_env(:sukhi_fedi, :domain) || "www.example.com"}/inbox"
    headers = HttpSignature.sign_post(url, body, private_key, key_id)

    # Plug keeps the host on the conn, not in a header; `verify/3` sets it.
    headers
    |> Enum.reject(fn {k, _} -> String.downcase(k) == "host" end)
    |> Enum.reduce(conn(:post, "/inbox", body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> assign(:raw_body, body)
  end
end
