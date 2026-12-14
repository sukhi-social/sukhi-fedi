# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.NoteFetcherTest do
  @moduledoc """
  `NoteFetcher.fetch_and_mirror/1` when the id it is handed names an
  *activity*: a group's FEP-1b12 `Announce{Create}` points at the Create,
  and mirroring that as a note would store an empty row under the
  activity's id.
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import Plug.Conn

  alias SukhiFedi.Federation.NoteFetcher
  alias SukhiFedi.Repo
  alias SukhiFedi.Views.Note

  setup do
    Application.put_env(:sukhi_shared, :disable_url_guard, true)
    on_exit(fn -> Application.delete_env(:sukhi_shared, :disable_url_guard) end)
    :ok
  end

  for type <- ["Create", "Announce", "Update", "Join"] do
    test "an id naming a #{type} is refused, and nothing is mirrored",
         %{mock_remote: bypass, mock_remote_url: base} do
      uri = base <> "/activities/#{unquote(type)}"
      serve(bypass, "/activities/#{unquote(type)}", %{"id" => uri, "type" => unquote(type)})

      assert {:error, {:not_a_note, unquote(type)}} = NoteFetcher.fetch_and_mirror(uri)
      assert Repo.get_by(Note, ap_id: uri) == nil
    end
  end

  test "a Note is not caught by the guard — it goes on to look for its author",
       %{mock_remote: bypass, mock_remote_url: base} do
    uri = base <> "/notes/1"
    serve(bypass, "/notes/1", %{"id" => uri, "type" => "Note", "content" => "hi"})

    assert {:error, :no_actor} = NoteFetcher.fetch_and_mirror(uri)
  end

  test "a caller that takes only public notes gets nothing else, and nothing is written",
       %{mock_remote: bypass, mock_remote_url: base} do
    uri = base <> "/notes/private"

    serve(bypass, "/notes/private", %{
      "id" => uri,
      "type" => "Note",
      "content" => "<p>for followers</p>",
      "attributedTo" => "#{base}/users/nobody",
      "to" => ["#{base}/users/nobody/followers"]
    })

    assert {:error, :not_visible} = NoteFetcher.fetch_and_mirror(uri, visibility: ["public"])
    assert Repo.get_by(Note, ap_id: uri) == nil
    # Refused before the author was looked up: no shadow account either.
    assert SukhiFedi.Accounts.by_actor_uri("#{base}/users/nobody") == nil
  end

  test "a mirrored note comes back with the media it was given",
       %{mock_remote: bypass, mock_remote_url: base} do
    domain = URI.parse(base).host

    bob =
      insert_account!(%SukhiFedi.Schema.Account{
        id: Ecto.UUID.generate(version: 7),
        username: "bob",
        domain: domain
      })

    uri = base <> "/notes/2"

    serve(bypass, "/notes/2", %{
      "id" => uri,
      "type" => "Note",
      "content" => "<p>look</p>",
      "attributedTo" => bob.actor_uri,
      "attachment" => [
        %{"type" => "Document", "mediaType" => "image/png", "url" => base <> "/a.png"}
      ]
    })

    assert {:ok, %Note{media_ids: [_]} = note} = NoteFetcher.fetch_and_mirror(uri)
    assert Repo.get!(Note, note.id).media_ids == note.media_ids
  end

  describe "a name record another resolution made meanwhile" do
    test "writing it again hands back the one that is there", %{mock_remote_url: base} do
      domain = URI.parse(base).host

      erin =
        SukhiFedi.AccountRepo.insert!(%SukhiFedi.Schema.Account{
          id: Ecto.UUID.generate(version: 7),
          username: "erin",
          domain: domain,
          actor_uri: "https://#{domain}/users/erin"
        })

      {:ok, made} = SukhiFedi.Names.ensure(erin)

      # a resolution that looked before `made` was written: its insert meets the taken id
      assert {:ok, %{id: id}} = SukhiFedi.Names.insert(erin, made.kind)
      assert id == erin.id
    end
  end

  describe "an account whose name record is missing" do
    # the account row was written and the name record was not (`Names.ensure/1` failed after it)
    defp account_without_name!(domain, username) do
      SukhiFedi.AccountRepo.insert!(%SukhiFedi.Schema.Account{
        id: Ecto.UUID.generate(version: 7),
        username: username,
        domain: domain,
        actor_uri: "https://#{domain}/users/#{username}"
      })
    end

    test "resolving it gives it the name record", %{mock_remote_url: base} do
      domain = URI.parse(base).host
      carol = account_without_name!(domain, "carol")
      refute Repo.get(SukhiFedi.Views.Actor, carol.id)

      assert {:ok, %{id: id}} =
               SukhiFedi.AP.Instructions.Resolve.resolve_or_ingest_actor(carol.actor_uri)

      assert id == carol.id
      assert Repo.get(SukhiFedi.Views.Actor, carol.id)
    end

    test "a note of it is mirrored, and the account is repaired", %{
      mock_remote: bypass,
      mock_remote_url: base
    } do
      domain = URI.parse(base).host
      dave = account_without_name!(domain, "dave")
      uri = base <> "/notes/3"

      serve(bypass, "/notes/3", %{
        "id" => uri,
        "type" => "Note",
        "content" => "<p>hello</p>",
        "attributedTo" => dave.actor_uri
      })

      assert {:ok, %Note{}} = NoteFetcher.fetch_and_mirror(uri)
      assert Repo.get(SukhiFedi.Views.Actor, dave.id)
    end
  end

  defp serve(bypass, path, document) do
    Bypass.stub(bypass, "GET", path, fn conn ->
      conn
      |> put_resp_content_type("application/activity+json")
      |> resp(200, JSON.encode!(document))
    end)
  end
end
