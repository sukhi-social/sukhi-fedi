# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Maintenance.RebuildDirectVisibilityTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.Maintenance.RebuildDirectVisibility

  @ap_id "https://remote.example/notes/1"
  @public "https://www.w3.org/ns/activitystreams#Public"
  @body "<p>hello</p>"

  # The fetched document as its origin serves it, with the body we hold.
  defp doc(fields), do: Map.merge(%{"id" => @ap_id, "content" => @body}, Map.new(fields))

  defp verdict(json), do: RebuildDirectVisibility.verdict(@ap_id, SukhiFedi.HTML.sanitize(@body), json)

  describe "verdict/3" do
    test "widens only on the fetched document that names the stored note" do
      assert {:rewrite, "public"} = verdict(doc(%{"to" => [@public]}))
      assert {:rewrite, "public"} = verdict(doc(%{"to" => [%{"id" => @public}]}))
    end

    test "a document with another id (a redirect elsewhere) keeps the row direct" do
      other = doc(%{"id" => "https://remote.example/notes/2", "to" => [@public]})
      assert :keep = verdict(other)
      assert :keep = verdict(Map.delete(other, "id"))
    end

    test "only a Public address widens: followers-only keeps the row direct" do
      assert {:rewrite, "unlisted"} = verdict(doc(%{"cc" => [@public]}))

      assert :keep =
               verdict(
                 doc(%{
                   "attributedTo" => "https://remote.example/users/a",
                   "to" => [%{"id" => "https://remote.example/users/a/followers"}]
                 })
               )
    end

    test "a document that is still direct keeps the row" do
      assert :keep = verdict(doc(%{"to" => ["https://here.example/users/a"]}))
    end

    test "a public document with another text says nothing about the text we hold" do
      # The origin now serves a different revision under the same id. Its
      # audience is not proof about the letter we stored, so the row stays.
      assert :keep = verdict(doc(%{"content" => "<p>edited, now public</p>", "to" => [@public]}))
      assert :keep = verdict(Map.delete(doc(%{"to" => [@public]}), "content"))

      assert :keep =
               RebuildDirectVisibility.verdict(@ap_id, nil, doc(%{"to" => [@public]}))
    end

    test "an Article's title in front of the stored body still counts as the same text" do
      article = doc(%{"type" => "Article", "name" => "Title", "to" => [@public]})
      stored = SukhiFedi.HTML.sanitize(SukhiFedi.AP.Instructions.Extract.content_with_title(article))

      assert {:rewrite, "public"} = RebuildDirectVisibility.verdict(@ap_id, stored, article)
    end

    test "a content that is not text keeps the row instead of failing the run" do
      for content <- [%{"en" => @body}, 42, [@body]] do
        article =
          doc(%{"type" => "Article", "name" => "Title", "content" => content, "to" => [@public]})

        assert :keep = RebuildDirectVisibility.verdict(@ap_id, @body, article)
      end
    end
  end
end
