# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.LegacyImport04Test do
  @moduledoc """
  The tables a 0.4 server (a6253f7) has beyond the Datalevin store's: blocks, mutes, lists,
  requests, votes, the other servers, relays, moderation, drafts, boards, announcements, the
  admins' log. Each becomes this version's record or row, pointing at the same accounts and notes.
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration
  @moduletag :tmp_dir

  alias SukhiFedi.{AccountRepo, Legacy, Repo}
  alias SukhiFedi.Schema.{Account, AccountDeletion, AdminAudit, Announcement}
  alias SukhiFedi.Views

  @t0 DateTime.to_unix(~U[2026-06-01 00:00:00Z], :microsecond)
  @s 1_000_000
  @bob "https://remote.example/users/bob"

  defp line(table, cols) do
    body =
      Enum.map_join(cols, " ", fn {col, v} ->
        value = if is_binary(v), do: inspect(v), else: to_string(v)
        ":#{table}/#{col} #{value}"
      end)

    "{" <> body <> "}"
  end

  defp rows(dir) do
    lines = [
      line("accounts", id: 1, username: "alice", created_at: @t0, is_admin: true),
      line("accounts", id: 2, username: "bob", domain: "remote.example", actor_uri: @bob,
        created_at: @t0),
      line("accounts", id: 3, username: "dave", created_at: @t0),
      line("notes", id: 1000, account_id: 1, content: "mine", visibility: "public",
        created_at: @t0 + @s),
      line("notes", id: 1001, account_id: 2, content: "<p>hi</p>", visibility: "public",
        ap_id: "https://remote.example/notes/1", created_at: @t0 + 2 * @s),
      line("polls", id: 3, note_id: 1000, multiple: false, voters_count: 1, created_at: @t0 + @s),
      line("poll_options", id: 4, poll_id: 3, title: "x", position: 0, votes_count: 1),
      line("poll_options", id: 5, poll_id: 3, title: "y", position: 1, votes_count: 0),
      # marks
      line("blocks", id: 40, account_id: 1, target_id: 2, inserted_at: @t0, updated_at: @t0),
      line("mutes", id: 41, account_id: 1, target_id: 3, expires_at: @t0 + 99 * @s,
        inserted_at: @t0, updated_at: @t0),
      line("bookmarks", id: 42, account_id: 1, note_id: 1001, inserted_at: @t0, updated_at: @t0),
      line("pinned_notes", id: 43, account_id: 1, note_id: 1000, position: 2, created_at: @t0),
      line("account_notes", id: 44, author_account_id: 1, target_account_id: 2,
        comment: "met at the market", inserted_at: @t0, updated_at: @t0),
      # lists: a member twice, and one of a list not in the export
      line("lists", id: 50, account_id: 1, title: "friends", replies_policy: "list",
        exclusive: true, created_at: @t0, updated_at: @t0),
      line("list_accounts", list_id: 50, account_id: 2),
      line("list_accounts", list_id: 50, account_id: 2),
      line("list_accounts", list_id: 99, account_id: 2),
      # asks
      line("follow_requests", id: 51, followee_id: 1, follower_uri: @bob,
        follow_activity: ~s({"id":"https://remote.example/follows/1","type":"Follow"}),
        follower_inbox: "https://remote.example/inbox", created_at: @t0),
      line("follow_requests", id: 52, followee_id: 1, follower_uri: "https://gone.example/u",
        follow_activity: "{}", follower_inbox: "https://gone.example/inbox", created_at: @t0),
      line("poll_votes", id: 53, account_id: 3, poll_id: 3, option_id: 4, created_at: @t0),
      line("follow_invites", id: 54, account_id: 1, code: "abc", created_at: @t0),
      # other servers: one blocked; one in the bubble, on the map, and watched
      line("instance_blocks", id: 60, domain: "bad.example", severity: "suspend",
        reason: "spam", created_by_id: 1, inserted_at: @t0, updated_at: @t0),
      line("bubble_instances", id: 61, domain: "friend.example", created_by_id: 1,
        inserted_at: @t0, updated_at: @t0),
      line("map_peers", id: 62, domain: "friend.example", created_by_id: 1,
        inserted_at: @t0 + @s, updated_at: @t0),
      line("monitored_instances", id: 63, domain: "friend.example", actor_id: 2,
        last_version: "4.3.0", software_name: "mastodon", consecutive_failures: 1,
        inactive: false, last_polled_at: @t0 + 5 * @s, inserted_at: @t0 + 2 * @s,
        updated_at: @t0),
      line("relays", id: 64, actor_uri: "https://relay.example/actor",
        inbox_uri: "https://relay.example/inbox", state: "accepted", created_by_id: 1,
        follow_actor_uri: "https://localhost:4000/actor",
        follow_activity_id: "https://localhost:4000/activities/follow/ab", inserted_at: @t0,
        updated_at: @t0),
      # moderation
      line("reports", id: 65, account_id: 1, target_id: 2, note_id: 1001, comment: "rude",
        status: "resolved", resolved_by_id: 1, resolved_at: @t0 + @s, inserted_at: @t0,
        updated_at: @t0),
      line("feedback_items", id: 66, body: "nice", account_id: 3, created_at: @t0),
      line("quote_authorizations", id: 67, note_id: 1000, requester_actor_uri: @bob,
        interacting_object_uri: "https://remote.example/notes/9", state: "approved",
        created_at: @t0),
      line("notes_drafts", id: 68, account_id: 1, text: "half", spoiler: "", sensitive: false,
        visibility: "unlisted", inserted_at: @t0, updated_at: @t0),
      # boards: one with a plate (its own actor and keys), one without
      line("decos", id: 70, slug: "cats", name: "Cats", description: "meow", created_by_id: 1,
        has_actor: true, public_key_pem: "PEM", public_key_jwk: ~s({"kty":"RSA","n":"p"}),
        private_key_jwk: ~s({"kty":"RSA","d":"s"}), kind: "thread", created_at: @t0),
      line("decos", id: 71, slug: "dogs", name: "Dogs", has_actor: false, created_at: @t0),
      # a slug that itself ends in "-deco": its address is `cats-deco-deco`, not `cats`'s
      line("decos", id: 75, slug: "cats-deco", name: "Cats again", has_actor: true,
        public_key_pem: "PEM2", public_key_jwk: ~s({"kty":"RSA","n":"q"}),
        private_key_jwk: ~s({"kty":"RSA","d":"t"}), kind: "thread", created_at: @t0),
      line("deco_notes", id: 72, deco_id: 70, note_id: 1000, local_only: false,
        created_at: @t0),
      line("deco_followers", id: 73, deco_id: 70, follower_uri: @bob,
        inbox_url: "https://remote.example/inbox", created_at: @t0),
      line("deco_prefs", id: 74, account_id: 1, deco_id: 70),
      # announcements, the admins' log, a closing booked
      line("announcements", id: 80, content: "hello all", published: true, all_day: false,
        published_at: @t0, created_at: @t0, updated_at: @t0),
      line("announcement_dismissals", id: 81, announcement_id: 80, account_id: 1,
        created_at: @t0),
      line("admin_audits", id: 82, action: "suspend", admin_account_id: 1,
        target_account_id: 2, reason: "spam", metadata: ~s({"k":"v"}), created_at: @t0),
      line("account_deletions", id: 83, account_id: 3, requested_at: @t0,
        scheduled_for: @t0 + 86_400 * @s),
      # left: lives minutes, or learnt again
      line("webauthn_challenges", id: 84, ref: "r", purpose: "login",
        challenge: Base.encode64("c"), expires_at: @t0, created_at: @t0),
      line("pull_peers", id: 85, domain: "x.example")
    ]

    path = Path.join(dir, "rows.edn")
    File.write!(path, Enum.join(lines, "\n") <> "\n")
    path
  end

  defp new_id(kind, old), do: Views.Ids.to_uuid(to_string(old), kind)

  test "a 0.4 server's other tables land as records and rows on the same people and notes",
       %{tmp_dir: dir} do
    report = Legacy.Import.run(rows(dir))

    alice = new_id(:account, 1)
    bob = new_id(:account, 2)
    dave = new_id(:account, 3)
    mine = new_id(:note, 1000)
    theirs = new_id(:note, 1001)

    # marks
    assert %{account_id: ^alice, target_id: ^bob} = Repo.one!(Views.Block)
    mute = Repo.one!(Views.Mute)
    assert mute.target_id == dave and mute.expires_at == ~U[2026-06-01 00:01:39Z]
    assert %{account_id: ^alice, note_id: ^theirs} = Repo.one!(Views.Bookmark)
    assert %{account_id: ^alice, note_id: ^mine, position: 2} = Repo.one!(Views.Pin)
    assert %{target_id: ^bob, comment: "met at the market"} = Repo.one!(Views.AccountNote)

    # lists: the member once, owned by the list's owner
    list = Repo.one!(Views.List)
    assert list.account_id == alice and list.title == "friends" and list.exclusive
    list_id = list.id
    assert %{owner_id: ^alice, list_id: ^list_id, account_id: ^bob} = Repo.one!(Views.ListMember)

    assert report["list_accounts"] ==
             %{{:left, :merged} => 1, {:left, :no_list} => 1, read: 3, written: 1}

    # asks
    request = Repo.one!(Views.FollowRequest)
    assert request.follower_id == bob and request.followee_id == alice
    assert request.follow_activity["type"] == "Follow"
    assert report["follow_requests"] == %{{:left, :actor_unknown} => 1, read: 2, written: 1}

    assert %{account_id: ^dave, poll_id: poll, option_id: option} = Repo.one!(Views.PollVote)
    assert Repo.get!(Views.Poll, poll).note_id == mine
    assert Repo.get!(Views.PollOption, option).title == "x"
    assert %{account_id: ^alice, code: "abc"} = Repo.one!(Views.FollowInvite)

    # other servers: one record per domain
    servers = Map.new(Repo.all(Views.Server), &{&1.domain, &1})
    assert map_size(servers) == 2
    bad = servers["bad.example"]
    assert bad.block_severity == "suspend" and bad.block_reason == "spam"
    assert bad.decided_by_id == alice
    friend = servers["friend.example"]
    assert friend.bubble and friend.on_map and not friend.inactive
    assert friend.watcher_id == bob and friend.software_name == "mastodon"
    assert friend.version == "4.3.0" and friend.consecutive_failures == 1
    # the domain's oldest row gives the id; the others' old ids name the same record
    assert report["servers"] == %{written: 2}
    assert Legacy.Import.legacy_counts()["map_peers"] == 1

    relay = Repo.one!(Views.Relay)
    assert relay.state == "accepted" and relay.decided_by_id == alice
    assert relay.follow_activity_id == "https://localhost:4000/activities/follow/ab"

    # moderation
    report_record = Repo.one!(Views.Report)
    assert report_record.target_id == bob and report_record.note_id == theirs
    assert report_record.status == "resolved" and report_record.resolved_by_id == alice
    assert %{account_id: ^dave, body: "nice"} = Repo.one!(Views.Feedback)

    qa = Repo.one!(Views.QuoteAuthorization)
    assert qa.account_id == alice and qa.note_id == mine and qa.requester_id == bob

    assert %{account_id: ^alice, text: "half", visibility: "unlisted"} = Repo.one!(Views.Draft)

    # boards: the plate keeps its address and keys, as an account (Group) and a name record
    decos = Map.new(Repo.all(Views.Deco), &{&1.slug, &1})
    cats = decos["cats"]
    assert decos["dogs"].actor_id == nil
    assert cats.created_by_id == alice and is_binary(cats.actor_id)
    plate = AccountRepo.get!(Account, cats.actor_id)
    assert plate.username == "cats-deco" and plate.actor_type == "Group"
    assert plate.public_key_pem == "PEM" and plate.private_key_jwk == %{"kty" => "RSA", "d" => "s"}
    name = Repo.get!(Views.Actor, cats.actor_id)
    assert name.ap_id == "https://localhost:4000/users/cats-deco" and name.kind == "Group"

    # a board whose slug ends in "-deco" keeps its own address, apart from the board `cats`
    again = decos["cats-deco"]
    assert Repo.get!(Views.Actor, again.actor_id).ap_id ==
             "https://localhost:4000/users/cats-deco-deco"

    cats_id = cats.id
    assert %{account_id: ^alice, deco_id: ^cats_id, note_id: ^mine} = Repo.one!(Views.DecoNote)
    assert %{follower_id: ^bob, deco_id: ^cats_id} = Repo.one!(Views.DecoFollower)
    assert %{account_id: ^alice, deco_id: ^cats_id} = Repo.one!(Views.DecoPref)

    # PostgreSQL rows
    announcement = AccountRepo.one!(Announcement)
    assert announcement.content == "hello all" and announcement.published
    announcement_id = announcement.id

    assert %{account_id: ^alice, announcement_id: ^announcement_id} =
             Repo.one!(Views.AnnouncementDismissal)

    audit = AccountRepo.one!(AdminAudit)
    assert audit.admin_account_id == alice and audit.target_account_id == bob
    assert audit.metadata == %{"k" => "v"}

    deletion = AccountRepo.one!(AccountDeletion)
    assert deletion.account_id == dave
    assert deletion.scheduled_for == ~U[2026-06-02 00:00:00Z]

    # what is left is not refused, and not written
    refute Map.has_key?(report, "webauthn_challenges")
    refute Map.has_key?(report, "pull_peers")
  end

  test "a 0.4 server's own database is refused before anything is written", %{tmp_dir: dir} do
    version = Legacy.ExportPg.version()
    path = Path.join(dir, "missing.edn")

    AccountRepo.query!("INSERT INTO schema_migrations (version, inserted_at) VALUES ($1, now())", [
      version
    ])

    try do
      assert_raise RuntimeError, ~r/0\.4 server's/, fn -> Legacy.Import.run(path) end
    after
      AccountRepo.query!("DELETE FROM schema_migrations WHERE version = $1", [version])
    end
  end
end
