# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.LegacyImportTest do
  @moduledoc """
  The old store's rows (as `sukhi-export` writes them) moved into this version: the store's
  records, PostgreSQL's account rows, and `legacy_ids`.
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration
  @moduletag :tmp_dir

  alias SukhiFedi.{AccountRepo, Legacy, Repo}
  alias SukhiFedi.Schema.{Account, OauthAccessToken, Session, WebauthnCredential}
  alias SukhiFedi.Views

  @t0 DateTime.to_unix(~U[2026-06-01 00:00:00Z], :microsecond)
  @s 1_000_000

  # One old row as a line of rows.edn.
  defp line(table, cols) do
    body =
      Enum.map_join(cols, " ", fn {col, v} ->
        value =
          case v do
            v when is_binary(v) -> inspect(v)
            v -> to_string(v)
          end

        ":#{table}/#{col} #{value}"
      end)

    "{" <> body <> "}"
  end

  defp rows(dir) do
    bob = "https://remote.example/users/bob"

    lines = [
      line("accounts",
        id: 1,
        username: "alice",
        created_at: @t0,
        is_admin: true,
        private_key_jwk: ~s({"kty":"RSA"}),
        emojis: ~s(["{\\"shortcode\\":\\"blob\\"}"]),
        fields: ~s(["{\\"name\\":\\"site\\",\\"value\\":\\"x\\"}"]),
        totp_secret: Base.encode64("s3cret"),
        birthday: Date.to_gregorian_days(~D[2000-02-03]),
        aliases: ~s(["https://old.example/users/alice"])
      ),
      line("accounts",
        id: 2,
        username: "bob",
        domain: "remote.example",
        actor_uri: bob,
        created_at: @t0
      ),
      line("accounts", id: 3, username: "carol", created_at: @t0, deleted_at: @t0 + 9 * @s),
      line("inbound_events", id: 99, body: "{}", created_at: @t0),
      line("custom_emojis",
        id: 1,
        shortcode: "blob",
        image_url: "https://e/b.png",
        aliases: ~s(["b"]),
        visible_in_picker: true,
        created_at: @t0
      ),
      line("media",
        id: 7,
        account_id: 1,
        url: "/m/7.png",
        type: "image",
        tags: "[]",
        created_at: @t0
      ),
      line("notes", id: 1000, account_id: 1, content: "hello <#tag>", visibility: "public",
        created_at: @t0 + @s),
      line("notes", id: 1001, account_id: 2, content: "<p>hi</p>", visibility: "public",
        ap_id: "https://remote.example/notes/1", created_at: @t0 + 2 * @s),
      line("notes", id: 1004, account_id: 1, content: "later id", created_at: @t0 + 3 * @s),
      line("notes", id: 1003, account_id: 1, content: "earlier id", created_at: @t0 + 3 * @s),
      line("notes", id: 1005, account_id: 3, content: "closed", created_at: @t0 + 4 * @s),
      line("note_media", id: 1, note_id: 1000, media_id: 7),
      line("tags", id: 9, name: "tag", created_at: @t0),
      line("note_tags", note_id: 1000, tag_id: 9),
      line("polls", id: 3, note_id: 1000, multiple: false, voters_count: 0, created_at: @t0 + @s),
      line("poll_options", id: 4, poll_id: 3, title: "x", position: 0, votes_count: 0),
      line("poll_options", id: 5, poll_id: 3, title: "y", position: 1, votes_count: 0),
      line("preview_cards", id: 2, note_id: 1001, url: "https://x", type: "website", created_at: @t0),
      line("boosts", id: 11, account_id: 1, note_id: 1001, created_at: @t0 + 5 * @s),
      line("reactions", id: 12, account_id: 2, note_id: 1000, emoji: "👍", created_at: @t0),
      line("follows", id: 13, follower_uri: bob, followee_id: 1, state: "accepted",
        created_at: @t0),
      line("follows", id: 14, follower_uri: "https://gone.example/u", followee_id: 1,
        state: "accepted", created_at: @t0),
      line("notifications", id: 15, account_id: 1, from_account_id: 2, note_id: 1000,
        type: "favourite", created_at: @t0),
      line("markers", id: 16, account_id: 1, timeline: "home", last_read_id: "1001", version: 1,
        inserted_at: @t0, updated_at: @t0),
      line("conversation_participants", id: 17, account_id: 1, conversation_ap_id: "tag:x",
        unread: true, created_at: @t0),
      line("push_subscriptions", id: 18, account_id: 1, endpoint: "https://push/1",
        p256dh_key: "p", auth_key: "a", alerts: ~s({"mention":true}), inserted_at: @t0),
      line("oauth_apps", id: 19, client_id: "c", client_secret_hash: "h", name: "app",
        redirect_uri: "urn:ietf:wg:oauth:2.0:oob", scopes: "read", owner_account_id: 1,
        created_at: @t0),
      line("oauth_access_tokens", id: 20, token_hash: "th", app_id: 19, account_id: 1,
        scopes: "read", created_at: @t0),
      line("sessions", id: 21, account_id: 1, token_hash: "sh", expires_at: @t0 + 99 * @s,
        created_at: @t0),
      line("webauthn_credentials", id: 22, account_id: 1, credential_id: "cid",
        cose_key: Base.encode64(<<1, 2, 3>>), sign_count: 0, created_at: @t0),
      line("invite_codes", id: 23, code: "inv", issued_by_id: 1, uses_count: 1, max_uses: 1,
        created_at: @t0),
      line("invite_code_uses", id: 24, invite_code_id: 23, account_id: 1, used_at: @t0),
      # The old store fetched bob and his note a second time, a minute later.
      line("accounts",
        id: 4,
        username: "bob",
        domain: "remote.example",
        actor_uri: bob,
        created_at: @t0 + 60 * @s
      ),
      line("notes", id: 1006, account_id: 4, content: "<p>hi</p>", visibility: "public",
        ap_id: "https://remote.example/notes/1", created_at: @t0 + 61 * @s),
      line("reactions", id: 25, account_id: 4, note_id: 1000, emoji: "👍", created_at: @t0),
      line("boosts", id: 26, account_id: 1, note_id: 1006, created_at: @t0 + 62 * @s),
      line("preview_cards", id: 27, note_id: 1006, url: "https://x", type: "link",
        created_at: @t0)
    ]

    path = Path.join(dir, "rows.edn")
    File.write!(path, Enum.join(lines, "\n") <> "\n")
    path
  end

  defp new_id(kind, old), do: SukhiFedi.Views.Ids.to_uuid(to_string(old), kind)

  test "a remote copy of a local account, at its own address, is merged into the local one",
       %{tmp_dir: dir} do
    uri = SukhiFedi.AP.ActorJson.actor_uri("alice")
    path = Path.join(dir, "rows.edn")

    lines = [
      # the copy is the older row: the local account still stays
      line("accounts",
        id: 9,
        username: "alice",
        domain: SukhiFedi.Config.domain!(),
        actor_uri: uri,
        created_at: @t0
      ),
      line("accounts", id: 1, username: "alice", created_at: @t0 + @s)
    ]

    File.write!(path, Enum.join(lines, "\n") <> "\n")

    report = Legacy.Import.run(path)

    assert report["accounts"] == %{{:left, :merged} => 1, read: 2, written: 1}
    assert [%{domain: nil, id: id}] = AccountRepo.all(Account)

    assert %{rows: [[2]]} =
             AccountRepo.query!(
               "SELECT count(*) FROM legacy_ids WHERE kind = 'accounts' AND id = $1",
               [Ecto.UUID.dump!(id)]
             )
  end

  test "the old rows land as records and rows with new ids, and old numbers still open them",
       %{tmp_dir: dir} do
    report = Legacy.Import.run(rows(dir))

    assert report["notes"] == %{{:left, :merged} => 1, read: 6, written: 5}
    assert report["follows"] == %{{:left, :follower_unknown} => 1, read: 2, written: 1}
    assert report["accounts"] == %{{:left, :merged} => 1, read: 4, written: 3, closed: 1}
    assert report["boosts"] == %{{:left, :merged} => 1, read: 2, written: 1}
    assert report["reactions"] == %{{:left, :merged} => 1, read: 2, written: 1}
    assert report["preview_cards"] == %{{:left, :merged} => 1, read: 2, written: 1}
    refute Map.has_key?(report, "inbound_events")

    alice = new_id(:account, 1)
    bob = new_id(:account, 2)
    note = new_id(:note, 1000)
    assert is_binary(alice) and is_binary(note)

    # The account row, its secrets as they were, and its name record under the same id.
    account = AccountRepo.get!(Account, alice)
    assert account.username == "alice" and account.is_admin
    assert account.totp_secret == "s3cret"
    assert account.private_key_jwk == %{"kty" => "RSA"}
    assert account.birthday == ~D[2000-02-03]
    assert account.aliases == ["https://old.example/users/alice"]
    # jsonb[] came as a JSON array of JSON texts.
    assert account.emojis == [%{"shortcode" => "blob"}]
    assert account.fields == [%{"name" => "site", "value" => "x"}]

    assert Repo.get!(Views.Actor, alice).ap_id == SukhiFedi.AP.ActorJson.actor_uri("alice")
    assert Repo.get!(Views.Actor, bob).ap_id == "https://remote.example/users/bob"

    # A local note: the old address, the words as they were stored, its media and tags. Its id
    # carries the time it was made.
    n = Repo.get!(Views.Note, note)
    assert n.ap_id == "https://localhost:4000/users/alice/notes/1000"
    assert n.content == "hello <#tag>"
    assert n.account_id == alice
    assert n.tags == ["tag"]
    media = Repo.one!(Views.Media)
    assert n.media_ids == [media.id]
    assert media.kind == "image" and media.account_id == alice
    assert SukhiFedi.Views.Ids.stored_at(note) == ~U[2026-06-01 00:00:01Z]
    assert n.published_at == ~U[2026-06-01 00:00:01Z]

    # Two notes made in the same instant keep the old order.
    assert new_id(:note, 1003) < new_id(:note, 1004)

    # The note's parts take its author as owner.
    poll = Repo.one!(Views.Poll)
    assert poll.note_id == note and poll.account_id == alice
    assert [_, _] = Repo.all(Views.PollOption)

    boost = Repo.one!(Views.Boost)
    assert boost.account_id == alice and boost.note_id == new_id(:note, 1001)
    assert boost.ap_id == "https://localhost:4000/announces/11"
    assert new_id(:status, 11) == boost.id

    assert Repo.one!(Views.Reaction).ap_id == nil

    follow = Repo.one!(Views.Follow)
    assert follow.follower_id == bob and follow.followee_id == alice

    assert Repo.one!(Views.Notification).from_account_id == bob
    assert Repo.one!(Views.Marker).last_read_id == new_id(:note, 1001)
    assert Repo.one!(Views.PushSubscription).alerts == %{"mention" => true}
    assert Repo.one!(Views.Emoji).aliases == ["b"]

    # What the old store kept twice is one record, the oldest, and both old ids open it.
    assert new_id(:account, 4) == bob
    assert new_id(:note, 1006) == new_id(:note, 1001)
    assert new_id(:status, 26) == boost.id
    assert Repo.one!(Views.PreviewCard).note_id == new_id(:note, 1001)
    # a kind the store does not know ("website" in the old rows) is a link
    assert Repo.one!(Views.PreviewCard).kind == "link"

    # Signing in carries over.
    assert AccountRepo.one!(Session).account_id == alice
    assert AccountRepo.one!(OauthAccessToken).account_id == alice
    assert AccountRepo.one!(WebauthnCredential).cose_key == <<1, 2, 3>>

    # A closed account: what it made is erased, its name stays taken.
    assert Repo.get(Views.Note, new_id(:note, 1005)) == nil
    stranger = %Account{id: Ecto.UUID.generate(version: 7), username: "carol"}
    assert {:error, _} = SukhiFedi.Names.ensure(stranger)

    # Only into an empty store.
    assert_raise RuntimeError, ~r/empty/, fn -> Legacy.Import.run(rows(dir)) end
  end

  test "a table the import does not know stops it before anything is written", %{tmp_dir: dir} do
    path = rows(dir)

    File.write!(
      path,
      File.read!(path) <> line("unicorns", id: 42, name: "x") <> "\n"
    )

    assert_raise RuntimeError, ~r/does not know: unicorns/, fn ->
      Legacy.Import.run(path)
    end

    refute Repo.exists?(Views.Actor)
    refute AccountRepo.exists?(Account)
  end

  # A small export for what merging and skipping leave behind.
  defp merged_rows(dir) do
    bob = "https://remote.example/users/bob"

    lines = [
      line("accounts", id: 1, username: "alice", created_at: @t0),
      line("accounts", id: 2, username: "bob", domain: "remote.example", actor_uri: bob,
        created_at: @t0),
      line("media", id: 7, account_id: 1, url: "/m/7.png", type: "image", tags: "[]",
        created_at: @t0),
      line("tags", id: 9, name: "tag", created_at: @t0),
      line("notes", id: 1000, account_id: 1, content: "mine", visibility: "public",
        created_at: @t0),
      line("notes", id: 1001, account_id: 2, content: "<p>hi</p>", visibility: "public",
        ap_id: "https://remote.example/notes/1", created_at: @t0 + @s),
      # fetched twice: 1006 is merged into 1001, and only 1006 has the parts
      line("notes", id: 1006, account_id: 2, content: "<p>hi</p>", visibility: "public",
        ap_id: "https://remote.example/notes/1", created_at: @t0 + 2 * @s),
      line("note_media", id: 2, note_id: 1006, media_id: 7),
      line("note_media", id: 3, note_id: 1006, media_id: 7),
      line("note_tags", note_id: 1006, tag_id: 9),
      # a poll whose note is not in the export
      line("polls", id: 30, note_id: 9999, multiple: false, voters_count: 0, created_at: @t0),
      line("poll_options", id: 31, poll_id: 30, title: "z", position: 0, votes_count: 0),
      line("boosts", id: 11, account_id: 1, note_id: 1001, created_at: @t0 + 3 * @s),
      line("boosts", id: 26, account_id: 1, note_id: 1006, created_at: @t0 + 4 * @s),
      line("follows", id: 13, follower_uri: bob, followee_id: 1, state: "accepted",
        created_at: @t0),
      line("follows", id: 14, follower_uri: "https://gone.example/u", followee_id: 1,
        state: "accepted", created_at: @t0),
      line("notifications", id: 15, account_id: 1, from_account_id: 2, note_id: 1000,
        type: "favourite", created_at: @t0),
      line("markers", id: 16, account_id: 1, timeline: "home", last_read_id: "26", version: 1,
        inserted_at: @t0, updated_at: @t0),
      line("markers", id: 17, account_id: 1, timeline: "notifications", last_read_id: "15",
        version: 1, inserted_at: @t0, updated_at: @t0),
      line("markers", id: 18, account_id: 2, timeline: "notifications", last_read_id: "0",
        version: 1, inserted_at: @t0, updated_at: @t0)
    ]

    path = Path.join(dir, "rows.edn")
    File.write!(path, Enum.join(lines, "\n") <> "\n")
    path
  end

  test "what merging and skipping leave behind is not carried over wrongly", %{tmp_dir: dir} do
    report = Legacy.Import.run(merged_rows(dir))

    # The merged note keeps the parts that only its twin had, once each.
    note = Repo.get!(Views.Note, new_id(:note, 1001))
    media = Repo.one!(Views.Media)
    assert note.media_ids == [media.id]
    assert note.tags == ["tag"]

    # A poll without its note is left out, and its options with it.
    assert Repo.all(Views.Poll) == []
    assert Repo.all(Views.PollOption) == []
    assert report["poll_options"] == %{{:left, :no_poll} => 1, read: 1, written: 0}

    # Markers: a merged boost is its survivor, a notification marker is a notification, "0" stays.
    boost = Repo.one!(Views.Boost)
    notification = Repo.one!(Views.Notification)
    alice = new_id(:account, 1)
    bob = new_id(:account, 2)
    markers = Map.new(Repo.all(Views.Marker), &{{&1.account_id, &1.timeline}, &1.last_read_id})
    assert markers[{alice, "home"}] == boost.id
    assert markers[{alice, "notifications"}] == notification.id
    assert markers[{bob, "notifications"}] == "0"

    # An alias for a follow that was never written is not kept; a merged note's old id is.
    counts = Legacy.Import.legacy_counts()
    assert counts["follows"] == 1
    assert counts["notes"] == 3
  end

  test "a PostgreSQL table with rows from an earlier try stops the import", %{tmp_dir: dir} do
    AccountRepo.insert_all("legacy_ids", [
      %{kind: "notes", old_id: 1, id: Ecto.UUID.dump!(Ecto.UUID.generate())}
    ])

    assert_raise RuntimeError, ~r/legacy_ids already holds rows/, fn ->
      Legacy.Import.run(merged_rows(dir))
    end

    refute Repo.exists?(Views.Actor)
    refute AccountRepo.exists?(Account)
  end
end
