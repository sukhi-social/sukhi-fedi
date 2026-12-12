# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Fedi.BuildersTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.Fedi.{Builders, LdSignature, Oip}
  alias SukhiFedi.FediGolden

  @as_public "https://www.w3.org/ns/activitystreams#Public"

  defp creds do
    %{"privateKeyJwk" => FediGolden.private_key_jwk(), "keyId" => FediGolden.key_id()}
  end

  defp ed25519_creds do
    %{
      "ed25519PrivateKeyJwk" => FediGolden.oip()["privateKeyJwk"],
      "ed25519KeyId" => FediGolden.oip()["keyId"]
    }
  end

  defp build!(type, payload) do
    {:ok, result} = Builders.build(type, Map.merge(creds(), payload))
    result
  end

  describe "本文のカスタム絵文字" do
    defp with_emojis!(emojis, type \\ "note") do
      build!(
        type,
        %{
          "actor" => FediGolden.actor(),
          "content" => "<p>:neocat:</p>",
          "recipientInboxes" => ["https://remote.test/inbox"],
          "noteId" => "https://sukhi.test/notes/2",
          "activityId" => "https://sukhi.test/notes/2/activity",
          "emojis" => emojis
        }
      )
      |> then(&(&1["note"] || &1["update"]))
      |> Map.fetch!("object")
    end

    @neocat %{
      "shortcode" => "neocat",
      "url" => "https://sukhi.test/static/emojis/neocat/neocat.png",
      "static_url" => "https://sukhi.test/static/emojis/neocat/neocat.png"
    }

    test "`:shortcode:` は Emoji の tag として載る ── 無いと向こうでは文字のまま" do
      assert [tag] = with_emojis!([@neocat])["tag"]
      assert tag["type"] == "Emoji"
      assert tag["name"] == ":neocat:"
      assert tag["icon"] == %{"type" => "Image", "url" => @neocat["url"]}
    end

    test "Update(引用の承認などの再配達)にも、同じ tag が載る" do
      assert [%{"name" => ":neocat:"}] = with_emojis!([@neocat], "update")["tag"]
    end

    test "絵文字が無い / url が無いなら tag を出さない" do
      refute Map.has_key?(with_emojis!([]), "tag")
      refute Map.has_key?(with_emojis!(nil), "tag")
      refute Map.has_key?(with_emojis!([%{"shortcode" => "x", "url" => nil}]), "tag")
    end
  end

  describe "題つきの投稿" do
    defp titled!(extra \\ %{}) do
      build!(
        "note",
        Map.merge(
          %{
            "actor" => FediGolden.actor(),
            "content" => "<p>本文</p>",
            "misskeyContent" => "本文",
            "recipientInboxes" => ["https://remote.test/inbox"],
            "noteId" => "https://sukhi.test/notes/1",
            "activityId" => "https://sukhi.test/notes/1/activity",
            "title" => "寝過ぎた",
            "authorHandle" => "@hinata@sukhi.test",
            "authorUri" => "https://sukhi.test/users/hinata"
          },
          extra
        )
      )["note"]["object"]
    end

    test "題は `name` に載る ── 掲示板を持つ実装はここを読む" do
      assert titled!()["name"] == "寝過ぎた"
    end

    test "本文の頭に「題 — @書いた人」を引用で置く" do
      content = titled!()["content"]

      assert content =~ "<blockquote>"
      assert content =~ "寝過ぎた"
      assert content =~ "@hinata@sukhi.test"
      assert content =~ "https://sukhi.test/users/hinata"
      # 本文そのものは、そのあとに続く。
      assert content =~ "<p>本文</p>"
      assert String.starts_with?(content, "<blockquote>")
    end

    test "書いた人は本物の Mention ── ただの文字だと、押しても誰にも行き着かない" do
      tags = titled!()["tag"] || []

      assert Enum.any?(tags, fn t ->
               t["type"] == "Mention" and t["href"] == "https://sukhi.test/users/hinata" and
                 t["name"] == "@hinata@sukhi.test"
             end)
    end

    test "題の中の記号は escape される" do
      content = titled!(%{"title" => ~s(<script>"x"&y)})["content"]

      refute content =~ "<script>"
      assert content =~ "&lt;script&gt;"
      assert content =~ "&amp;y"
    end

    test "audience はどの板かを名乗る ── `to` には入れない" do
      object = titled!(%{"audience" => "https://sukhi.test/users/hinata-deco"})

      assert object["audience"] == "https://sukhi.test/users/hinata-deco"
      # `to` に入れると Mastodon が板を silent mention として解決する。
      refute "https://sukhi.test/users/hinata-deco" in List.wrap(object["to"])
      refute "https://sukhi.test/users/hinata-deco" in List.wrap(object["cc"])
    end

    test "remote FEP-1b12 groups ride cc, on object and activity" do
      group = "https://bonfire.example/groups/cats"

      activity =
        build!("note", %{
          "actor" => FediGolden.actor(),
          "content" => "<p>hello</p>",
          "recipientInboxes" => [],
          "noteId" => "https://sukhi.test/notes/grouped",
          "activityId" => "https://sukhi.test/notes/grouped/activity",
          "audience" => group,
          "audienceCc" => true
        })["note"]

      assert activity["audience"] == group
      assert group in List.wrap(activity["cc"])
      refute group in List.wrap(activity["to"])
      assert activity["object"]["audience"] == group
      assert group in List.wrap(activity["object"]["cc"])
      refute group in List.wrap(activity["object"]["to"])
    end

    test "an Update of a group post addresses the group the same way" do
      group = "https://bonfire.example/groups/cats"

      update =
        build!("update", %{
          "actor" => FediGolden.actor(),
          "content" => "<p>edited</p>",
          "recipientInboxes" => [],
          "noteId" => "https://sukhi.test/notes/grouped",
          "activityId" => "https://sukhi.test/notes/grouped#update-1",
          "audience" => group,
          "audienceCc" => true
        })["update"]

      assert update["audience"] == group
      assert group in List.wrap(update["cc"])
      refute group in List.wrap(update["to"])
      assert update["object"]["audience"] == group
      assert group in List.wrap(update["object"]["cc"])
    end

    test "a group that is not asked for in cc (a local board) stays out of cc" do
      group = "https://sukhi.test/groups/board"

      activity =
        build!("note", %{
          "actor" => FediGolden.actor(),
          "content" => "<p>hello</p>",
          "recipientInboxes" => [],
          "noteId" => "https://sukhi.test/notes/boarded",
          "activityId" => "https://sukhi.test/notes/boarded/activity",
          "audience" => group
        })["note"]

      assert activity["audience"] == group
      refute group in List.wrap(activity["cc"])
    end

    test "表札の無い板は audience を持たない" do
      refute Map.has_key?(titled!(), "audience")
    end

    test "既定は Note ── 選ばなければ本文が外でも読める" do
      assert titled!()["type"] == "Note"
      refute Map.has_key?(titled!(), "summary")
    end

    test "選べば Article ── 意味の上では題を持つものの型" do
      object = titled!(%{"asArticle" => true})

      assert object["type"] == "Article"
      assert object["name"] == "寝過ぎた"
    end

    test "Article には書き出しを添える ── 無いと題とリンクだけになる" do
      object = titled!(%{"asArticle" => true, "content" => "<p>ながい はなし</p>"})

      # Mastodon は Article の content を出さず、題・summary・リンクを
      # 並べる。summary が空だと、外の人には何も届かない。
      assert object["summary"] =~ "ながい はなし"
      refute object["summary"] =~ "<p>"
    end

    test "自分で書いた CW は、抜粋で上書きしない" do
      object = titled!(%{"asArticle" => true, "summary" => "しんどい話です"})
      assert object["summary"] == "しんどい話です"
    end

    test "題が無ければ Article にはならない ── 話す板は素の Note" do
      assert titled!(%{"asArticle" => true, "title" => nil})["type"] == "Note"
    end

    test "題が無ければ、何も足さない ── 話す板の投稿は素のまま" do
      object = titled!(%{"title" => nil})

      refute Map.has_key?(object, "name")
      assert object["content"] == "<p>本文</p>"
      refute Enum.any?(object["tag"] || [], &(&1["type"] == "Mention"))
    end
  end

  describe "公開範囲が連合の宛先になる" do
    @followers FediGolden.actor() <> "/followers"

    defp addressed!(type, visibility) do
      payload =
        %{
          "actor" => FediGolden.actor(),
          "content" => "<p>hi</p>",
          "recipientInboxes" => ["https://remote.test/inbox"],
          "noteId" => "https://sukhi.test/notes/3",
          "activityId" => "https://sukhi.test/notes/3/activity"
        }
        |> then(fn p -> if visibility, do: Map.put(p, "visibility", visibility), else: p end)

      result = build!(type, payload)
      activity = result["note"] || result["update"]
      {activity, activity["object"]}
    end

    for type <- ["note", "update"] do
      test "#{type}: フォロワー限定は Public を入れない ── 外の鯖で誰にでも見えていた" do
        {activity, object} = addressed!(unquote(type), "followers")

        for a <- [activity, object] do
          assert a["to"] == [@followers]
          assert a["cc"] == []
        end
      end

      test "#{type}: 未収載は Public を cc に置く ── 見せるが一覧には載せない" do
        {activity, object} = addressed!(unquote(type), "unlisted")

        for a <- [activity, object] do
          assert a["to"] == [@followers]
          assert a["cc"] == [@as_public]
        end
      end

      test "#{type}: 公開は今までどおり" do
        {activity, _} = addressed!(unquote(type), "public")
        assert activity["to"] == [@as_public]
        assert activity["cc"] == [@followers]
      end

      test "#{type}: visibility の無い古い行は、送ったときと同じ Public のまま" do
        {activity, _} = addressed!(unquote(type), nil)
        assert activity["to"] == [@as_public]
      end
    end

    test "知らない値は、いちばん狭いフォロワー限定に倒す" do
      {activity, _} = addressed!("note", "something-new")
      assert activity["to"] == [@followers]
      assert activity["cc"] == []
    end
  end

  test "note: audience, injections, signature, envelope" do
    result =
      build!("note", %{
        "actor" => FediGolden.actor(),
        "content" => "<p>hello</p>",
        "misskeyContent" => "hello",
        "recipientInboxes" => ["https://remote.test/inbox"],
        "noteId" => "https://sukhi.test/notes/1",
        "activityId" => "https://sukhi.test/notes/1/activity",
        "quoteUrl" => "https://remote.test/notes/9",
        "inReplyToId" => "https://remote.test/notes/8",
        "attachments" => [
          %{"url" => "https://media.sukhi.test/1.webp", "mediaType" => "image/webp", "width" => 800}
        ]
      })

    assert result["recipientInboxes"] == ["https://remote.test/inbox"]
    activity = result["note"]

    assert activity["type"] == "Create"
    assert activity["to"] == [@as_public]
    assert activity["cc"] == [FediGolden.actor() <> "/followers"]
    assert activity["signature"]["type"] == "RsaSignature2017"

    object = activity["object"]
    assert object["type"] == "Note"
    assert object["inReplyTo"] == "https://remote.test/notes/8"
    assert object["content"] == "<p>hello</p>"
    assert object["_misskey_content"] == "hello"
    assert object["quoteUrl"] == "https://remote.test/notes/9"
    assert object["_misskey_quote"] == "https://remote.test/notes/9"
    # FEP-044f canonical quote (signed) rides alongside the aliases, and
    # the note advertises that anyone may quote it with auto-approval.
    assert object["quote"] == "https://remote.test/notes/9"
    assert object["interactionPolicy"] == %{"canQuote" => %{"automaticApproval" => [@as_public]}}

    assert [%{"type" => "Link", "rel" => "https://misskey-hub.net/ns#_misskey_quote"}] =
             object["tag"]

    assert [%{"type" => "Document", "url" => "https://media.sukhi.test/1.webp", "width" => 800} = doc] =
             object["attachment"]

    refute Map.has_key?(doc, "name")
  end

  test "note: carries the author's content warning and sensitive flag" do
    object =
      build!("note", %{
        "actor" => FediGolden.actor(),
        "content" => "<p>spoiler body</p>",
        "summary" => "cw: spoilers",
        "sensitive" => true,
        "recipientInboxes" => [],
        "noteId" => "https://sukhi.test/notes/2",
        "activityId" => "https://sukhi.test/notes/2/activity"
      })["note"]["object"]

    assert object["summary"] == "cw: spoilers"
    assert object["sensitive"] == true
  end

  test "note: omits summary/sensitive when the author set neither" do
    object =
      build!("note", %{
        "actor" => FediGolden.actor(),
        "content" => "<p>plain</p>",
        "recipientInboxes" => [],
        "noteId" => "https://sukhi.test/notes/3",
        "activityId" => "https://sukhi.test/notes/3/activity"
      })["note"]["object"]

    refute Map.has_key?(object, "summary")
    refute Map.has_key?(object, "sensitive")
  end

  test "vote: a Create(Note) ballot — name = option, inReplyTo = Question, to = author" do
    result =
      build!("vote", %{
        "actor" => FediGolden.actor(),
        "name" => "Option A",
        "inReplyTo" => "https://remote.test/notes/poll1",
        "to" => ["https://remote.test/users/pollster"],
        "noteId" => "#{FediGolden.actor()}/poll-votes/5-7",
        "activityId" => "#{FediGolden.actor()}/poll-votes/5-7/activity",
        "recipientInboxes" => ["https://remote.test/users/pollster/inbox"]
      })

    assert result["recipientInboxes"] == ["https://remote.test/users/pollster/inbox"]
    activity = result["note"]
    assert activity["type"] == "Create"
    assert activity["to"] == ["https://remote.test/users/pollster"]

    object = activity["object"]
    assert object["type"] == "Note"
    assert object["name"] == "Option A"
    assert object["inReplyTo"] == "https://remote.test/notes/poll1"
    # A ballot carries no body.
    refute Map.has_key?(object, "content")
  end

  test "follow: LD signature round-trips through our verifier" do
    result =
      build!("follow", %{
        "actor" => FediGolden.actor(),
        "object" => "https://remote.test/users/friend",
        "activityId" => "https://sukhi.test/follows/1"
      })

    follow = result["follow"]
    assert follow["type"] == "Follow"
    # No post-sign injections on Follow, so the signature must hold.
    assert :ok = LdSignature.verify(follow, FediGolden.public_key())
  end

  test "join / leave: addressed to the group, object is the group's bare id, signature holds" do
    group = "https://bonfire.test/pub/group/libs"

    for {type, key, ap_type, id} <- [
          {"join", "join", "Join", "https://sukhi.test/joins/1"},
          {"leave", "leave", "Leave", "https://sukhi.test/joins/1/leave"}
        ] do
      activity =
        build!(type, %{"actor" => FediGolden.actor(), "object" => group, "activityId" => id})[key]

      assert activity["type"] == ap_type
      assert activity["id"] == id
      assert activity["actor"] == FediGolden.actor()
      # Bonfire's activity_pub library reads the group off `object` and
      # delivers by `to`; it wants the bare id, not an embedded actor.
      assert activity["object"] == group
      assert activity["to"] == [group]
      assert :ok = LdSignature.verify(activity, FediGolden.public_key())
    end
  end

  test "quote_request: FEP-044f shape, LD signature round-trips" do
    result =
      build!("quote_request", %{
        "actor" => FediGolden.actor(),
        "object" => "https://remote.test/users/alice/notes/1",
        "instrument" => "https://sukhi.test/users/shiro/notes/7",
        "activityId" => "https://sukhi.test/users/shiro/notes/7/quote-request"
      })

    qr = result["quoteRequest"]
    assert qr["type"] == "QuoteRequest"
    # object = the post we quote; instrument = our quote post (by URI).
    assert qr["object"] == "https://remote.test/users/alice/notes/1"
    assert qr["instrument"] == "https://sukhi.test/users/shiro/notes/7"
    # No post-sign injections on a QuoteRequest, so the signature holds.
    assert :ok = LdSignature.verify(qr, FediGolden.public_key())
  end

  test "update: Update(Note) re-delivers the quote + authorization; proof covers them" do
    result =
      build!(
        "update",
        Map.merge(ed25519_creds(), %{
          "actor" => FediGolden.actor(),
          "content" => "<p>quoting</p>",
          "recipientInboxes" => [],
          "noteId" => "https://sukhi.test/notes/5",
          "activityId" => "https://sukhi.test/notes/5#update-quote-auth",
          "quoteUrl" => "https://remote.test/notes/1",
          "quoteAuthorization" => "https://remote.test/users/a/quote-auth/3"
        })
      )

    update = result["update"]
    assert update["type"] == "Update"

    object = update["object"]
    assert object["type"] == "Note"
    assert Map.has_key?(object, "updated")
    assert object["quote"] == "https://remote.test/notes/1"
    assert object["quoteUrl"] == "https://remote.test/notes/1"
    assert object["quoteAuthorization"] == "https://remote.test/users/a/quote-auth/3"
    # The proof attaches after the injections, so it covers the delivered doc.
    assert :ok = Oip.verify(update, FediGolden.oip_public_key())
  end

  test "emoji_react: Like with content and Emoji tag" do
    result =
      build!("emoji_react", %{
        "actor" => FediGolden.actor(),
        "object" => "https://remote.test/notes/9",
        "content" => ":blobcat:",
        "tag" => %{"name" => ":blobcat:", "url" => "https://sukhi.test/emoji/blobcat.png"},
        "activityId" => "https://sukhi.test/likes/2",
        "recipientInboxes" => []
      })

    like = result["emojiReact"]
    assert like["type"] == "Like"
    assert like["content"] == ":blobcat:"

    assert [%{"type" => "Emoji", "name" => ":blobcat:", "icon" => %{"type" => "Image", "url" => url}}] =
             like["tag"]

    assert url == "https://sukhi.test/emoji/blobcat.png"
  end

  test "emoji_react without tag: plain unicode reaction" do
    result =
      build!("emoji_react", %{
        "actor" => FediGolden.actor(),
        "object" => "https://remote.test/notes/9",
        "content" => "⭐",
        "activityId" => "https://sukhi.test/likes/3",
        "recipientInboxes" => []
      })

    refute Map.has_key?(result["emojiReact"], "tag")
  end

  test "undo: audience mirrors the inner object" do
    result =
      build!("undo", %{
        "actor" => FediGolden.actor(),
        "activityId" => "https://sukhi.test/undos/1",
        "recipientInboxes" => [],
        "inner" => %{
          "type" => "Like",
          "id" => "https://sukhi.test/likes/1",
          "object" => "https://remote.test/notes/9"
        }
      })

    undo = result["undo"]
    assert undo["to"] == ["https://remote.test/notes/9"]
    assert undo["object"]["type"] == "Like"
    assert undo["object"]["id"] == "https://sukhi.test/likes/1"
  end

  test "delete: Tombstone object, public audience" do
    result =
      build!("delete", %{
        "actor" => FediGolden.actor(),
        "activityId" => "https://sukhi.test/deletes/1",
        "objectId" => "https://sukhi.test/notes/1",
        "recipientInboxes" => []
      })

    del = result["delete"]
    assert del["object"] == %{"id" => "https://sukhi.test/notes/1", "type" => "Tombstone"}
    assert del["to"] == [@as_public]
  end

  test "add/remove: collection ops carry object and target" do
    for {type, ap_type} <- [{"add", "Add"}, {"remove", "Remove"}] do
      result =
        build!(type, %{
          "actor" => FediGolden.actor(),
          "objectUri" => "https://sukhi.test/notes/1",
          "targetUri" => FediGolden.actor() <> "/collections/featured",
          "activityId" => "https://sukhi.test/#{type}s/1",
          "recipientInboxes" => []
        })

      assert result["activity"]["type"] == ap_type
      assert result["activity"]["target"] == FediGolden.actor() <> "/collections/featured"
    end
  end

  test "dm: direct audience, conversation context, no quote injection" do
    result =
      build!("dm", %{
        "actor" => FediGolden.actor(),
        "content" => "<p>psst</p>",
        "misskeyContent" => "psst",
        "recipientActors" => ["https://remote.test/users/friend"],
        "noteId" => "https://sukhi.test/notes/2",
        "activityId" => "https://sukhi.test/notes/2/activity",
        "recipientInboxes" => ["https://remote.test/users/friend/inbox"],
        "conversationId" => "https://sukhi.test/contexts/1"
      })

    activity = result["note"]
    assert activity["to"] == ["https://remote.test/users/friend"]
    assert activity["cc"] == []
    assert activity["object"]["context"] == "https://sukhi.test/contexts/1"
    refute Map.has_key?(activity["object"], "quoteUrl")
  end

  test "unknown object_type is an error, same wording as the Bun dispatcher" do
    assert {:error, "unknown object_type: nope"} = Builders.build("nope", %{})
  end

  describe "FEP-8b32 proof on outbound activities" do
    test "note: proof lands after the injections and covers them" do
      result =
        build!(
          "note",
          Map.merge(ed25519_creds(), %{
            "actor" => FediGolden.actor(),
            "content" => "<p>hello</p>",
            "misskeyContent" => "hello",
            "recipientInboxes" => [],
            "noteId" => "https://sukhi.test/notes/1",
            "activityId" => "https://sukhi.test/notes/1/activity",
            "quoteUrl" => "https://remote.test/notes/9",
            "attachments" => [%{"url" => "https://media.sukhi.test/1.webp"}]
          })
        )

      note = result["note"]
      assert note["signature"]["type"] == "RsaSignature2017"
      assert note["proof"]["cryptosuite"] == "eddsa-jcs-2022"
      assert note["proof"]["verificationMethod"] == FediGolden.oip()["keyId"]
      # The proof must verify over the document as delivered — extras
      # included; a receiver strips only `proof` and `signature`.
      assert :ok = Oip.verify(note, FediGolden.oip_public_key())
      assert note["object"]["_misskey_content"] == "hello"
    end

    test "follow: proof rides alongside the LD signature" do
      result =
        build!(
          "follow",
          Map.merge(ed25519_creds(), %{
            "actor" => FediGolden.actor(),
            "object" => "https://remote.test/users/friend",
            "activityId" => "https://sukhi.test/follows/1"
          })
        )

      follow = result["follow"]
      assert :ok = LdSignature.verify(follow, FediGolden.public_key())
      assert :ok = Oip.verify(follow, FediGolden.oip_public_key())
    end

    test "no Ed25519 key in the payload → no proof, RSA only (pre-backfill rows)" do
      result =
        build!("follow", %{
          "actor" => FediGolden.actor(),
          "object" => "https://remote.test/users/friend",
          "activityId" => "https://sukhi.test/follows/1"
        })

      refute Map.has_key?(result["follow"], "proof")
      assert result["follow"]["signature"]["type"] == "RsaSignature2017"
    end

    test "an unreadable Ed25519 key is an error, not a silent downgrade" do
      payload = %{
        "actor" => FediGolden.actor(),
        "object" => "https://remote.test/users/friend",
        "activityId" => "https://sukhi.test/follows/1",
        "ed25519PrivateKeyJwk" => %{"kty" => "OKP", "crv" => "Ed25519", "d" => "broken"},
        "ed25519KeyId" => FediGolden.oip()["keyId"]
      }

      assert {:error, :invalid_jwk} = Builders.build("follow", Map.merge(creds(), payload))
    end
  end
end
