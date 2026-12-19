# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.PreviewCardsTest do
  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  alias SukhiFedi.PreviewCards
  alias SukhiFedi.Repo
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.{Note, PreviewCard}

  describe "for_notes/1" do
    test "returns stored cards keyed by note id" do
      alice = %Account{username: "alice_pc", display_name: "alice", summary: ""} |> insert_account!()
      note = %Note{account_id: alice.id, content: "see example.com", visibility: "public"} |> insert_note!()

      note
      |> PreviewCard.for_note(%{
        url: "https://example.com/p",
        title: "Example",
        description: "a page",
        image: "https://cdn.example/i.png",
        kind: "link",
        provider_name: "Example"
      })
      |> Repo.insert!()

      cards = PreviewCards.for_notes([note.id])

      assert %{title: "Example", url: "https://example.com/p", provider_name: "Example"} =
               cards[note.id]
    end

    test "is empty for a note with no card" do
      alice = %Account{username: "bob_pc", display_name: "bob", summary: ""} |> insert_account!()
      note = %Note{account_id: alice.id, content: "no links", visibility: "public"} |> insert_note!()

      assert PreviewCards.for_notes([note.id]) == %{}
    end
  end
end
