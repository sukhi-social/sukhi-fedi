# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.HollowRemoteTest do
  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import Ecto.Query

  alias SukhiFedi.Maintenance.HollowRemote
  alias SukhiFedi.RemoteRetention
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.{Bookmark, Ids, Media, Note, PreviewCard, Report}

  # 90 days, the default; a note made 120 days ago is old enough.
  @settings %{"after_days" => 90, "per_night" => 5000, "minutes" => 10}

  setup do
    remote = remote_account!("hollow_author", "remote.example")
    local = local_account!("hollow_local")
    %{remote: remote, local: local}
  end

  describe "run(:dry_run)" do
    test "counts what would be hollowed and changes nothing", %{remote: remote, local: local} do
      old = remote_note!(remote, "old-1", days_ago: 120)
      _recent = remote_note!(remote, "recent-1", days_ago: 10)
      _followers = remote_note!(remote, "followers-1", days_ago: 120, visibility: "followers")
      _direct = remote_note!(remote, "direct-1", days_ago: 120, visibility: "direct")
      _local = local_note!(local, days_ago: 120)

      assert %{mode: :dry_run, hollowable: 1} = HollowRemote.run(:dry_run, settings: @settings)
      assert %Note{content: "remote body #cats", hollowed_at: nil} = Repo.get(Note, old.id)
    end
  end

  describe "run/2 settings" do
    test "a hand run's settings follow the file's rules" do
      assert_raise ArgumentError, ~r/after_days/, fn ->
        HollowRemote.run(:execute, settings: %{"after_days" => 1})
      end
    end
  end

  describe "run(:execute)" do
    test "takes the body out and keeps the shell", %{remote: remote, local: local} do
      media =
        insert_view!(%Media{
          account_id: remote.id,
          url: "https://remote.example/m/1.png",
          remote_url: "https://remote.example/m/1.png",
          kind: "image"
        })

      old = remote_note!(remote, "old-2", days_ago: 120, media_ids: [media.id], cw: "spoiler")

      old
      |> PreviewCard.for_note(%{url: "https://example.com/p", title: "Example", kind: "link"})
      |> Repo.insert!()

      bookmark = insert_view!(%Bookmark{account_id: local.id, note_id: old.id})

      assert %{mode: :execute, hollowed: 1, left: 0} =
               HollowRemote.run(:execute, settings: @settings)

      shell = Repo.get(Note, old.id)
      assert RemoteRetention.hollow?(shell)
      assert shell.content in ["", nil]
      assert shell.cw == nil
      assert shell.tags == []
      assert shell.media_ids == []
      # what lets it be fetched again and keeps the links
      assert shell.ap_id == old.ap_id
      assert shell.account_id == remote.id
      assert shell.registered_at == old.registered_at
      assert shell.visibility == "public"

      # unlinked, not deleted: a record that names a file goes only through erase
      assert %Media{} = Repo.get(Media, media.id)
      assert Repo.all(from(c in PreviewCard, where: c.note_id == ^old.id)) == []
      assert %Bookmark{note_id: note_id} = Repo.get(Bookmark, bookmark.id)
      assert note_id == old.id
    end

    test "a second run finds nothing", %{remote: remote} do
      _old = remote_note!(remote, "old-3", days_ago: 120)

      assert %{hollowed: 1} = HollowRemote.run(:execute, settings: @settings)
      assert %{hollowed: 0, hollowable: 0} = HollowRemote.run(:execute, settings: @settings)
    end

    test "leaves local notes, recent notes and followers-only notes as they are",
         %{remote: remote, local: local} do
      recent = remote_note!(remote, "recent-4", days_ago: 10)
      followers = remote_note!(remote, "followers-4", days_ago: 120, visibility: "followers")
      own = local_note!(local, days_ago: 120)

      assert %{hollowed: 0} = HollowRemote.run(:execute, settings: @settings)

      for note <- [recent, followers, own] do
        refute RemoteRetention.hollow?(Repo.get(Note, note.id))
      end
    end

    test "stops at per_night and goes on the next run", %{remote: remote} do
      for n <- 1..3, do: remote_note!(remote, "many-#{n}", days_ago: 120)

      assert %{hollowed: 2, left: 1} =
               HollowRemote.run(:execute, settings: %{@settings | "per_night" => 2})

      assert %{hollowed: 1, left: 0} = HollowRemote.run(:execute, settings: @settings)
    end
  end

  describe "holds" do
    test "an open report keeps the note and its author's notes", %{remote: remote, local: local} do
      reported = remote_note!(remote, "reported", days_ago: 120)
      other = remote_note!(remote, "other", days_ago: 120)

      insert_view!(%Report{
        account_id: local.id,
        target_id: remote.id,
        note_id: reported.id,
        status: "open"
      })

      assert %{hollowable: 0, held: %{notes: 1, accounts: 1}} =
               HollowRemote.run(:dry_run, settings: @settings)

      assert %{hollowed: 0} = HollowRemote.run(:execute, settings: @settings)
      refute RemoteRetention.hollow?(Repo.get(Note, other.id))
    end

    test "a retention hold keeps a note until it expires or is released", %{remote: remote} do
      kept = remote_note!(remote, "kept", days_ago: 120)

      {:ok, hold} =
        RemoteRetention.hold(note_id: kept.id, reason: "preservation request", days: 30)

      assert %{hollowable: 0} = HollowRemote.run(:dry_run, settings: @settings)

      # 31 days on, the hold has run out
      later = DateTime.add(DateTime.utc_now(), 31 * 86_400, :second)
      assert %{hollowable: 1} = HollowRemote.run(:dry_run, settings: @settings, now: later)

      :ok = RemoteRetention.release(hold.id)
      assert %{hollowable: 1} = HollowRemote.run(:dry_run, settings: @settings)
    end

    test "a hold on an account keeps all its notes", %{remote: remote} do
      _note = remote_note!(remote, "account-held", days_ago: 120)
      {:ok, _} = RemoteRetention.hold(account_id: remote.id, reason: "dispute")

      assert %{hollowable: 0} = HollowRemote.run(:dry_run, settings: @settings)
    end

    test "a hold names a note or an account" do
      assert {:error, %Ecto.Changeset{}} = RemoteRetention.hold(reason: "nothing named")
    end
  end

  describe "the nightly job" do
    test "does nothing while the instance config leaves it off", %{remote: remote} do
      old = remote_note!(remote, "off", days_ago: 120)

      assert :ok = HollowRemote.Worker.perform(%Oban.Job{args: %{}})
      refute RemoteRetention.hollow?(Repo.get(Note, old.id))
    end
  end

  defp local_account!(username) do
    insert_account!(%Account{username: username, display_name: username, summary: ""})
  end

  defp remote_account!(username, domain) do
    insert_account!(%Account{
      username: username,
      display_name: username,
      summary: "",
      domain: domain,
      actor_uri: "https://#{domain}/users/#{username}",
      inbox_url: "https://#{domain}/users/#{username}/inbox"
    })
  end

  defp remote_note!(%Account{id: account_id}, slug, opts) do
    insert_note!(%Note{
      id: Ids.id_at(days_ago(opts[:days_ago])),
      account_id: account_id,
      content: "remote body #cats",
      cw: opts[:cw],
      visibility: opts[:visibility] || "public",
      media_ids: opts[:media_ids] || [],
      ap_id: "https://remote.example/notes/#{slug}"
    })
  end

  defp local_note!(%Account{id: account_id}, opts) do
    insert_note!(%Note{
      id: Ids.id_at(days_ago(opts[:days_ago])),
      account_id: account_id,
      content: "a local post",
      visibility: "public"
    })
  end

  defp days_ago(days), do: DateTime.add(DateTime.utc_now(), -days * 86_400, :second)
end
