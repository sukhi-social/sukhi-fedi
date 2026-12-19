# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AP.ExtractVisibilityTest do
  use ExUnit.Case, async: true

  # Pure predicate, no DB — but the repo's local runner is
  # `make test-pgrust` (`--only integration`), so tag it to ride along.
  @moduletag :integration

  alias SukhiFedi.AP.Instructions.Extract

  @public_url "https://www.w3.org/ns/activitystreams#Public"

  describe "public?/1 spellings" do
    test "accepts the expanded URL, the compact as:Public, and the bare term" do
      assert Extract.public?(@public_url)
      assert Extract.public?("as:Public")
      assert Extract.public?("Public")
    end

    test "rejects anything else" do
      refute Extract.public?("https://example.com/users/bob")
      refute Extract.public?("as:public")
      refute Extract.public?(nil)
    end
  end

  describe "visibility_from/1 across spellings" do
    # The bug: a *fetched* object keeps the compact `as:Public`, which the
    # expanded-URL-only check missed, so public posts were stored direct.
    for spelling <- [@public_url, "as:Public", "Public"] do
      test "to: #{spelling} ⇒ public" do
        assert Extract.visibility_from(%{"to" => [unquote(spelling)]}) == "public"
      end

      test "cc: #{spelling} (to a person) ⇒ unlisted" do
        note = %{"to" => ["https://hollo.social/@x"], "cc" => [unquote(spelling)]}
        assert Extract.visibility_from(note) == "unlisted"
      end
    end

    test "followers addressing ⇒ followers" do
      note = %{
        "attributedTo" => "https://hollo.social/@x",
        "to" => ["https://hollo.social/@x/followers"]
      }

      assert Extract.visibility_from(note) == "followers"
    end

    test "no public marker anywhere ⇒ direct (a real DM)" do
      note = %{"to" => ["https://buttersc.one/users/afffx907uj"]}
      assert Extract.visibility_from(note) == "direct"
    end
  end

  describe "whose followers" do
    # `followers` means the author's own followers may see it. Another
    # server's followers address says nothing about who follows the
    # author, so it does not make a note followers-only.
    test "another server's followers address ⇒ direct" do
      note = %{
        "attributedTo" => "https://evil.test/users/mallory",
        "to" => ["https://remote.test/users/bob/followers"]
      }

      assert Extract.visibility_from(note) == "direct"
    end

    test "a followers address with no author to own it ⇒ direct" do
      assert Extract.visibility_from(%{"to" => ["https://remote.test/users/bob/followers"]}) ==
               "direct"
    end

    test "the author can come from the caller (an object read out of its Create)" do
      note = %{"to" => ["https://remote.test/users/bob/followers"]}

      assert Extract.visibility_from(note, ["https://remote.test/users/bob"]) == "followers"
      assert Extract.visibility_from(note, ["https://evil.test/users/mallory"]) == "direct"
    end

    test "the activity's actor counts as the author" do
      note = %{
        "actor" => "https://remote.test/users/bob",
        "cc" => ["https://remote.test/users/bob/followers"],
        "to" => ["https://remote.test/users/alice"]
      }

      assert Extract.visibility_from(note) == "followers"
    end
  end

  describe "dm_addressing?/1" do
    test "compact as:Public means not a DM" do
      refute Extract.dm_addressing?(%{"to" => ["as:Public"]})
    end

    test "only personal recipients means a DM" do
      assert Extract.dm_addressing?(%{"to" => ["https://buttersc.one/users/afffx907uj"]})
    end
  end

  describe "embedded objects in to/cc" do
    # Some servers write an audience entry as an object (`{"id": …}`)
    # instead of a bare id. The followers check used to call
    # `String.ends_with?` on the map and raise.
    test "an embedded followers collection ⇒ followers" do
      note = %{
        "attributedTo" => "https://remote.test/users/bob",
        "to" => [%{"id" => "https://remote.test/users/bob/followers", "type" => "Collection"}]
      }

      assert Extract.visibility_from(note) == "followers"
    end

    test "an embedded person in cc, Public in to ⇒ public" do
      note = %{"to" => [@public_url], "cc" => [%{"id" => "https://remote.test/users/bob"}]}
      assert Extract.visibility_from(note) == "public"
    end

    test "a single embedded object (not a list) is read as one entry" do
      assert Extract.normalize_collection(%{"id" => "https://remote.test/users/bob"}) ==
               ["https://remote.test/users/bob"]
    end

    test "entries with no id are dropped" do
      assert Extract.normalize_collection([nil, %{"type" => "Person"}, "https://remote.test/u"]) ==
               ["https://remote.test/u"]
    end
  end
end
