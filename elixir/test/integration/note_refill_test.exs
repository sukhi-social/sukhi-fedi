# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.NoteRefillTest do
  @moduledoc """
  A shell (`SukhiFedi.RemoteRetention`) is filled again from its origin when someone opens it,
  into the same id, and only with what the origin serves as the same public note.
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import Ecto.Query
  import Plug.Conn

  alias SukhiFedi.Federation.NoteRefill
  alias SukhiFedi.Maintenance.HollowRemote
  alias SukhiFedi.Notes
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.{Ids, Media, Note}

  @settings %{"after_days" => 90, "per_night" => 5000, "minutes" => 10}

  setup %{mock_remote_url: base} do
    Application.put_env(:sukhi_shared, :disable_url_guard, true)
    on_exit(fn -> Application.delete_env(:sukhi_shared, :disable_url_guard) end)

    author =
      insert_account!(%Account{
        username: "refill_author",
        display_name: "refill_author",
        summary: "",
        domain: URI.parse(base).host,
        actor_uri: base <> "/users/refill_author",
        inbox_url: base <> "/users/refill_author/inbox"
      })

    %{author: author}
  end

  describe "refill/1" do
    test "the origin's public note comes back into the same id", %{
      mock_remote: bypass,
      mock_remote_url: base,
      author: author
    } do
      shell = shell!(author, base <> "/notes/1")
      document =
        base
        |> Kernel.<>("/notes/1")
        |> public_note(author.actor_uri, "<p>back again</p>")
        |> Map.put("attachment", [image(base <> "/media/1.png")])

      serve(bypass, "/notes/1", document)

      assert {:ok, %Note{} = filled} = NoteRefill.refill(shell)
      assert filled.id == shell.id
      assert filled.content =~ "back again"
      assert filled.hollowed_at == nil
      assert %DateTime{} = filled.refilled_at
      assert filled.registered_at == shell.registered_at

      # the media come back in the same write, named by the note and stamped attached
      assert [media_id] = filled.media_ids
      assert %Media{attached_at: %DateTime{}} = Repo.get(Media, media_id)
    end

    test "a note served under another author stays a shell", %{
      mock_remote: bypass,
      mock_remote_url: base,
      author: author
    } do
      shell = shell!(author, base <> "/notes/2")
      serve(bypass, "/notes/2", public_note(base <> "/notes/2", base <> "/users/someone_else", "<p>not theirs</p>"))

      assert {:error, :not_the_same_note} = NoteRefill.refill(shell)
      assert %Note{content: "", hollowed_at: %DateTime{}} = Repo.get(Note, shell.id)
    end

    test "a document with another id stays out", %{
      mock_remote: bypass,
      mock_remote_url: base,
      author: author
    } do
      shell = shell!(author, base <> "/notes/3")
      serve(bypass, "/notes/3", public_note(base <> "/notes/elsewhere", author.actor_uri, "<p>moved</p>"))

      assert {:error, :not_the_same_note} = NoteRefill.refill(shell)
      assert %Note{hollowed_at: %DateTime{}} = Repo.get(Note, shell.id)
    end

    test "a note now for followers only stays a shell", %{
      mock_remote: bypass,
      mock_remote_url: base,
      author: author
    } do
      shell = shell!(author, base <> "/notes/4")

      serve(bypass, "/notes/4", %{
        "id" => base <> "/notes/4",
        "type" => "Note",
        "content" => "<p>for followers</p>",
        "attributedTo" => author.actor_uri,
        "to" => [author.actor_uri <> "/followers"]
      })

      assert {:error, :not_visible} = NoteRefill.refill(shell)
      assert %Note{content: "", hollowed_at: %DateTime{}} = Repo.get(Note, shell.id)
    end

    test "a shell is asked for once in a while, however many read it", %{
      mock_remote: bypass,
      mock_remote_url: base,
      author: author
    } do
      shell = shell!(author, base <> "/notes/5")
      asked = :counters.new(1, [])

      Bypass.stub(bypass, "GET", "/notes/5", fn conn ->
        :counters.add(asked, 1, 1)
        resp(conn, 404, "")
      end)

      assert {:error, _} = NoteRefill.refill(shell)
      first = :counters.get(asked, 1)
      assert first >= 1

      assert {:error, :tried_recently} = NoteRefill.refill(shell)
      assert :counters.get(asked, 1) == first
    end

    test "a Tombstone stays out, and the shell stays a shell", %{
      mock_remote: bypass,
      mock_remote_url: base,
      author: author
    } do
      shell = shell!(author, base <> "/notes/7")

      serve(bypass, "/notes/7", %{
        "id" => base <> "/notes/7",
        "type" => "Tombstone",
        "attributedTo" => author.actor_uri,
        "to" => ["https://www.w3.org/ns/activitystreams#Public"]
      })

      assert {:error, {:not_a_note, "Tombstone"}} = NoteRefill.refill(shell)
      assert %Note{hollowed_at: %DateTime{}} = Repo.get(Note, shell.id)
    end

    test "a note now unlisted at its origin comes back unlisted", %{
      mock_remote: bypass,
      mock_remote_url: base,
      author: author
    } do
      shell = shell!(author, base <> "/notes/8")

      serve(bypass, "/notes/8", %{
        "id" => base <> "/notes/8",
        "type" => "Note",
        "content" => "<p>quieter now</p>",
        "attributedTo" => author.actor_uri,
        "to" => [author.actor_uri <> "/followers"],
        "cc" => ["https://www.w3.org/ns/activitystreams#Public"]
      })

      assert {:ok, %Note{visibility: "unlisted", hollowed_at: nil}} = NoteRefill.refill(shell)
    end

    test "an edit from the origin fills the shell, and a late refill leaves it alone", %{
      mock_remote: bypass,
      mock_remote_url: base,
      author: author
    } do
      shell = shell!(author, base <> "/notes/9")

      update = %{
        "type" => "Update",
        "actor" => author.actor_uri,
        "object" => public_note(base <> "/notes/9", author.actor_uri, "<p>the newer body</p>")
      }

      assert :ok = SukhiFedi.AP.Instructions.Mirror.maybe_handle_update(update)
      assert %Note{hollowed_at: nil, content: content} = Repo.get(Note, shell.id)
      assert content =~ "the newer body"

      # a refill whose fetch began before the edit (it still holds the shell) and whose answer
      # carries media the edit took away: neither the older body nor that media goes in
      older =
        base
        |> Kernel.<>("/notes/9")
        |> public_note(author.actor_uri, "<p>older</p>")
        |> Map.put("attachment", [image(base <> "/media/9.png")])

      serve(bypass, "/notes/9", older)
      assert {:ok, %Note{content: content, media_ids: []}} = NoteRefill.refill(shell)
      assert content =~ "the newer body"

      # the write itself, from the shell as it was read, is refused just the same
      assert {:ok, %Note{content: content, media_ids: []}} = NoteRefill.write(shell, older)
      assert content =~ "the newer body"
      assert %Note{content: content, media_ids: []} = Repo.get(Note, shell.id)
      assert content =~ "the newer body"
    end

    test "an edit read as a shell and written after a refill keeps only its own body and media",
         %{mock_remote_url: base, author: author} do
      shell = shell!(author, base <> "/notes/10")

      older =
        base
        |> Kernel.<>("/notes/10")
        |> public_note(author.actor_uri, "<p>older #oldtag</p>")
        |> Map.put("summary", "older warning")
        |> Map.put("attachment", [image(base <> "/media/10.png")])

      # the refill lands first, from the shell
      assert {:ok, %Note{media_ids: [_], tags: ["oldtag"]}} = NoteRefill.write(shell, older)

      # then the edit, which read the note while it was still a shell
      newer = public_note(base <> "/notes/10", author.actor_uri, "<p>the newer body</p>")
      assert {:ok, _} = SukhiFedi.AP.Instructions.Mirror.apply_update(shell, newer, author.actor_uri)

      assert %Note{content: content, media_ids: [], tags: [], cw: cw, hollowed_at: nil} =
               Repo.get(Note, shell.id)

      assert content =~ "the newer body"
      assert cw in [nil, ""]
    end

    test "an edit that no longer shows the post to everyone leaves the shell as it is",
         %{mock_remote_url: base, author: author} do
      shell = shell!(author, base <> "/notes/11")

      followers_only =
        base
        |> Kernel.<>("/notes/11")
        |> public_note(author.actor_uri, "<p>for followers now</p>")
        |> Map.put("to", [author.actor_uri <> "/followers"])
        |> Map.put("attachment", [image(base <> "/media/11.png")])

      update = %{"type" => "Update", "actor" => author.actor_uri, "object" => followers_only}
      assert :ok = SukhiFedi.AP.Instructions.Mirror.maybe_handle_update(update)

      assert %Note{content: "", media_ids: [], hollowed_at: %DateTime{}, visibility: "public"} =
               Repo.get(Note, shell.id)
    end

    test "an edit from another actor of the same server leaves the shell as it is",
         %{mock_remote_url: base, author: author} do
      shell = shell!(author, base <> "/notes/12")

      insert_account!(%Account{
        username: "refill_other",
        display_name: "refill_other",
        summary: "",
        domain: URI.parse(base).host,
        actor_uri: base <> "/users/refill_other",
        inbox_url: base <> "/users/refill_other/inbox"
      })

      object = public_note(base <> "/notes/12", base <> "/users/refill_other", "<p>not theirs</p>")

      assert {:ok, _} =
               SukhiFedi.AP.Instructions.Mirror.apply_update(shell, object, base <> "/users/refill_other")

      assert %Note{content: "", hollowed_at: %DateTime{}} = Repo.get(Note, shell.id)
    end

    test "a note that is not a shell is handed back as it is", %{author: author} do
      note = insert_note!(%Note{account_id: author.id, content: "whole", visibility: "public"})
      assert {:ok, ^note} = NoteRefill.refill(note)
    end
  end

  test "opening a shell shows the filled note", %{
    mock_remote: bypass,
    mock_remote_url: base,
    author: author
  } do
    shell = shell!(author, base <> "/notes/6")
    serve(bypass, "/notes/6", public_note(base <> "/notes/6", author.actor_uri, "<p>opened</p>"))

    assert {:ok, %Note{} = note} = Notes.get_note(shell.id, nil)
    assert note.content =~ "opened"
    assert note.hollowed_at == nil
  end

  describe "timelines" do
    test "skip a shell and show a filled note" do
      remote =
        insert_account!(%Account{
          username: "tl_shell_author",
          display_name: "tl_shell_author",
          summary: "",
          domain: "remote.example"
        })

      whole = remote_note!(remote, "tl-whole")
      shell = remote_note!(remote, "tl-shell")
      hollow!(shell.id)

      ids = [local: false, limit: 50] |> SukhiFedi.Views.Timelines.public() |> Enum.map(& &1.id)

      assert whole.id in ids
      refute shell.id in ids

      viewer =
        insert_account!(%Account{username: "tl_shell_viewer", display_name: "v", summary: ""})

      {:ok, list} = SukhiFedi.Lists.create(viewer.id, %{title: "shells"})
      :ok = SukhiFedi.Lists.add_accounts(viewer.id, list.id, [remote.id])
      {:ok, listed} = SukhiFedi.Lists.timeline(viewer.id, list.id)

      assert Enum.map(listed, & &1.id) == [whole.id]
    end
  end

  describe "the nightly care after a refill" do
    test "counts the note's age from the refill" do
      remote =
        insert_account!(%Account{
          username: "refilled_author",
          display_name: "refilled_author",
          summary: "",
          domain: "remote.example"
        })

      note =
        insert_note!(%Note{
          id: Ids.id_at(days_ago(120)),
          account_id: remote.id,
          content: "filled again",
          visibility: "public",
          ap_id: "https://remote.example/notes/refilled"
        })

      refilled_at = days_ago(10) |> DateTime.truncate(:second)

      Repo.update_all(from(n in Note, where: n.id == ^note.id), set: [refilled_at: refilled_at])

      assert %{hollowable: 0} = HollowRemote.run(:dry_run, settings: @settings)

      later = DateTime.add(DateTime.utc_now(), 100 * 86_400, :second)
      assert %{hollowable: 1} = HollowRemote.run(:dry_run, settings: @settings, now: later)
    end
  end

  # A shell as the nightly care leaves it: the body out, `hollowed_at` set.
  defp shell!(%Account{id: account_id}, ap_id) do
    note =
      insert_note!(%Note{
        id: Ids.id_at(days_ago(120)),
        account_id: account_id,
        content: "the old body",
        visibility: "public",
        ap_id: ap_id
      })

    hollow!(note.id)
    Repo.get!(Note, note.id)
  end

  defp hollow!(id) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Repo.update_all(from(n in Note, where: n.id == ^id),
      set: [content: "", emojis: [], tags: [], media_ids: [], hollowed_at: now]
    )
  end

  defp remote_note!(%Account{id: account_id}, slug) do
    insert_note!(%Note{
      account_id: account_id,
      content: "remote body",
      visibility: "public",
      ap_id: "https://remote.example/notes/#{slug}"
    })
  end

  defp public_note(id, author, content) do
    %{
      "id" => id,
      "type" => "Note",
      "content" => content,
      "attributedTo" => author,
      "to" => ["https://www.w3.org/ns/activitystreams#Public"]
    }
  end

  defp image(url), do: %{"type" => "Document", "mediaType" => "image/png", "url" => url}

  defp serve(bypass, path, document) do
    Bypass.stub(bypass, "GET", path, fn conn ->
      conn
      |> put_resp_content_type("application/activity+json")
      |> resp(200, JSON.encode!(document))
    end)
  end

  defp days_ago(days), do: DateTime.add(DateTime.utc_now(), -days * 86_400, :second)
end
