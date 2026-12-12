# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.QuoteFederationTest do
  @moduledoc """
  FEP-044f inbound quote approval: a remote actor quoting one of our
  notes sends a `QuoteRequest`; we auto-approve public notes (mint +
  persist a `QuoteAuthorization`, reply `Accept`), `Reject` non-public
  ones, and ignore requests for notes that aren't ours. The granted
  stamp is then dereferenceable.

      mix test --only integration
  """

  use SukhiFedi.IntegrationCase, async: false

  import Plug.Conn
  import Plug.Test
  import Ecto.Query

  @moduletag :integration

  alias SukhiFedi.{Config, Notes, Repo}
  alias SukhiFedi.AP.Instructions
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.{Note, QuoteAuthorization}
  alias SukhiFedi.Web.Router

  @opts Router.init([])
  @requester "https://remote.test/users/bob"
  @quote_post "https://remote.test/users/bob/notes/9"

  # The requester is held as its record: it is here already, so nothing is fetched.
  setup do
    requester =
      insert_account!(%Account{
        username: "bob",
        display_name: "bob",
        summary: "",
        domain: "remote.test",
        actor_uri: @requester,
        inbox_url: "#{@requester}/inbox"
      })

    %{requester: requester}
  end

  describe "inbound QuoteRequest" do
    test "a public note is auto-approved: stamp persisted + Accept enqueued", %{requester: bob} do
      author = create_account!("alice_qok")
      {:ok, note} = Notes.create_status(author, %{"status" => "quote me", "visibility" => "public"})

      run_quote_request(quote_request(author, note))

      auth = Repo.one!(from(q in QuoteAuthorization, where: q.note_id == ^note.id))
      assert auth.requester_id == bob.id
      assert auth.interacting_object_uri == @quote_post
      assert auth.state == "approved"

      accept = delivered_activity()
      assert accept["type"] == "Accept"
      assert accept["actor"] == "https://#{Config.domain!()}/users/alice_qok"
      assert accept["result"] == "https://#{Config.domain!()}/users/alice_qok/quote-auth/#{auth.id}"
      assert accept["object"]["type"] == "QuoteRequest"
      assert accept["object"]["instrument"] == @quote_post
    end

    test "a re-sent request reuses the same stamp" do
      author = create_account!("alice_qdup")
      {:ok, note} = Notes.create_status(author, %{"status" => "again", "visibility" => "public"})

      run_quote_request(quote_request(author, note))
      run_quote_request(quote_request(author, note))

      assert [_one] = Repo.all(from(q in QuoteAuthorization, where: q.note_id == ^note.id))
    end

    test "a non-public note is rejected, no stamp" do
      author = create_account!("alice_qpriv")

      {:ok, note} =
        Notes.create_status(author, %{"status" => "followers only", "visibility" => "followers"})

      run_quote_request(quote_request(author, note))

      assert [] == Repo.all(from(q in QuoteAuthorization, where: q.note_id == ^note.id))
      assert delivered_activity()["type"] == "Reject"
    end

    test "a request for a note that isn't ours is ignored" do
      qr =
        quote_request_to("https://#{Config.domain!()}/users/ghost/notes/999999")

      run_quote_request(qr)

      assert [] == Repo.all(from(q in QuoteAuthorization))
      assert delivered_jobs() == []
    end
  end

  describe "inbound Accept / Reject of our QuoteRequest" do
    test "Accept stores the stamp and enqueues an Update re-delivery", %{requester: requester} do
      author = create_account!("alice_acc")
      bobs_post!(requester, "https://remote.test/users/bob/notes/5")
      note = insert_quote_note!(author, "https://remote.test/users/bob/notes/5")
      stamp = "https://remote.test/users/bob/quote-auth/1"

      :ok = Instructions.execute(%{"action" => "save", "object" => accept(author, note, stamp)})

      assert Repo.get(Note, note.id).quote_authorization_ap_id == stamp

      ev =
        SukhiFedi.AccountRepo.one!(
          from(e in SukhiFedi.Schema.OutboxEvent,
            where:
              e.subject == "sns.outbox.note.updated" and e.aggregate_id == ^to_string(note.id)
          )
        )

      assert ev.payload["quote_authorization_ap_id"] == stamp
    end

    test "Reject drops the quote and enqueues an Update", %{requester: requester} do
      author = create_account!("alice_rej")
      bobs_post!(requester, "https://remote.test/users/bob/notes/7")
      note = insert_quote_note!(author, "https://remote.test/users/bob/notes/7")

      :ok = Instructions.execute(%{"action" => "save", "object" => reject(author, note)})

      assert Repo.get(Note, note.id).quote_of_ap_id == nil

      assert SukhiFedi.AccountRepo.exists?(
               from(e in SukhiFedi.Schema.OutboxEvent,
                 where:
                   e.subject == "sns.outbox.note.updated" and
                     e.aggregate_id == ^to_string(note.id)
               )
             )
    end
    test "an Accept or a Reject from anyone but the quoted post's author changes nothing",
         %{requester: bob} do
      author = create_account!("alice_other")
      bobs_post!(bob, "https://remote.test/users/bob/notes/11")
      note = insert_quote_note!(author, "https://remote.test/users/bob/notes/11")
      carol = "https://carol.test/users/carol"
      stamp = "https://carol.test/users/carol/quote-auth/1"

      for reply <- [
            %{accept(author, note, stamp) | "actor" => carol},
            %{reject(author, note) | "actor" => carol}
          ] do
        :ok = Instructions.execute(%{"action" => "save", "object" => reply})
      end

      kept = Repo.get(Note, note.id)
      assert kept.quote_authorization_ap_id == nil
      assert kept.quote_of_ap_id == "https://remote.test/users/bob/notes/11"
      refute updated_event?(note)
    end

    test "a reply that names another post than the one we quoted changes nothing",
         %{requester: bob} do
      author = create_account!("alice_named")
      bobs_post!(bob, "https://remote.test/users/bob/notes/12")
      note = insert_quote_note!(author, "https://remote.test/users/bob/notes/12")
      elsewhere = put_in(accept(author, note, "https://remote.test/users/bob/quote-auth/2"), ["object", "object"], "https://remote.test/users/bob/notes/13")

      :ok = Instructions.execute(%{"action" => "save", "object" => elsewhere})
      :ok = Instructions.execute(%{"action" => "save", "object" => put_in(reject(author, note), ["object", "object"], "https://remote.test/users/bob/notes/13")})

      kept = Repo.get(Note, note.id)
      assert kept.quote_authorization_ap_id == nil
      assert kept.quote_of_ap_id == "https://remote.test/users/bob/notes/12"
      refute updated_event?(note)
    end

    test "a reply about a post we do not hold changes nothing" do
      author = create_account!("alice_unheld")
      note = insert_quote_note!(author, "https://remote.test/users/bob/notes/14")

      :ok =
        Instructions.execute(%{
          "action" => "save",
          "object" => accept(author, note, "https://remote.test/users/bob/quote-auth/3")
        })

      assert Repo.get(Note, note.id).quote_authorization_ap_id == nil
    end

    test "the Update carries the note's own address, which an imported note keeps from before",
         %{requester: bob} do
      author = create_account!("alice_addr")
      bobs_post!(bob, "https://remote.test/users/bob/notes/15")
      old = "https://#{Config.domain!()}/users/alice_addr/notes/123"

      note =
        insert_note!(%Note{
          account_id: author.id,
          content: "old",
          visibility: "public",
          ap_id: old,
          quote_of_ap_id: "https://remote.test/users/bob/notes/15",
          published_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      :ok = Instructions.execute(%{"action" => "save", "object" => accept(author, note, "https://remote.test/users/bob/quote-auth/4")})

      assert updated_event(note).payload["ap_id"] == old
    end

    test "a note that is not public keeps the stamp but is not sent out again",
         %{requester: bob} do
      author = create_account!("alice_private")
      bobs_post!(bob, "https://remote.test/users/bob/notes/16")

      for {visibility, n} <- [{"followers", 1}, {"direct", 2}] do
        note =
          insert_note!(%Note{
            account_id: author.id,
            content: "quiet #{n}",
            visibility: visibility,
            quote_of_ap_id: "https://remote.test/users/bob/notes/16",
            published_at: DateTime.utc_now() |> DateTime.truncate(:second)
          })

        stamp = "https://remote.test/users/bob/quote-auth/p#{n}"
        :ok = Instructions.execute(%{"action" => "save", "object" => accept(author, note, stamp)})

        assert Repo.get(Note, note.id).quote_authorization_ap_id == stamp
        refute updated_event?(note)
      end
    end
  end

  describe "serving the QuoteAuthorization" do
    test "GET /users/:name/quote-auth/:id returns the AP object", %{requester: bob} do
      author = create_account!("alice_serve")
      {:ok, note} = Notes.create_status(author, %{"status" => "served", "visibility" => "public"})

      auth =
        note
        |> QuoteAuthorization.for_note(%{
          requester_id: bob.id,
          interacting_object_uri: @quote_post,
          state: "approved"
        })
        |> Repo.insert!()

      conn =
        conn(:get, "/users/alice_serve/quote-auth/#{auth.id}")
        |> put_req_header("accept", "application/activity+json")
        |> Router.call(@opts)

      assert conn.status == 200
      body = JSON.decode!(conn.resp_body)
      assert body["type"] == "QuoteAuthorization"
      assert body["id"] == "https://#{Config.domain!()}/users/alice_serve/quote-auth/#{auth.id}"
      assert body["attributedTo"] == "https://#{Config.domain!()}/users/alice_serve"
      assert body["interactingObject"] == @quote_post
      assert body["interactionTarget"] == "https://#{Config.domain!()}/users/alice_serve/notes/#{note.id}"
    end

    test "an unknown id is 404" do
      conn =
        conn(:get, "/users/nobody/quote-auth/123456")
        |> Router.call(@opts)

      assert conn.status == 404
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp quote_request(%Account{} = author, note),
    do: quote_request_to(local_note_uri(author, note))

  defp quote_request_to(target_uri) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "https://remote.test/quotes/#{System.unique_integer([:positive])}",
      "type" => "QuoteRequest",
      "actor" => @requester,
      "object" => target_uri,
      "instrument" => @quote_post
    }
  end

  # Delivery runs on another BEAM node, so its Oban worker isn't loaded
  # here — drive the executor in :manual mode and inspect the enqueued job
  # instead of letting :inline run a missing worker.
  defp run_quote_request(qr) do
    Oban.Testing.with_testing_mode(:manual, fn ->
      assert :ok =
               Instructions.execute(
                 %{
                   "action" => "quote_request",
                   "quoteRequest" => qr,
                   "inbox" => "#{@requester}/inbox"
                 },
                 :internal
               )
    end)
  end

  defp delivered_jobs do
    SukhiFedi.Queue.repo().all(from(j in Oban.Job, where: j.worker == "SukhiDelivery.Delivery.Worker"))
  end

  defp delivered_activity do
    [job] = delivered_jobs()
    job.args["raw_json"]
  end

  # A local note that quotes a remote post (our outbound quote), awaiting
  # the author's Accept.
  defp insert_quote_note!(%Account{id: aid}, quoted_uri) do
    insert_note!(%Note{
      account_id: aid,
      content: "quoting remote",
      visibility: "public",
      quote_of_ap_id: quoted_uri,
      published_at: DateTime.utc_now() |> DateTime.truncate(:second)
    })
  end

  defp accept(author, note, stamp) do
    %{
      "type" => "Accept",
      "actor" => @requester,
      "object" => quote_request_echo(author, note),
      "result" => stamp
    }
  end

  defp reject(author, note) do
    %{"type" => "Reject", "actor" => @requester, "object" => quote_request_echo(author, note)}
  end

  defp quote_request_echo(author, note) do
    %{
      "type" => "QuoteRequest",
      "id" => "https://remote.test/quotes/echo",
      "actor" => @requester,
      "object" => note.quote_of_ap_id,
      "instrument" => local_note_uri(author, note)
    }
  end

  defp local_note_uri(%Account{username: u}, %{id: id}),
    do: "https://#{Config.domain!()}/users/#{u}/notes/#{id}"

  # the post we asked to quote: bob's, held here (our QuoteRequest is sent only for one we hold)
  defp bobs_post!(%Account{id: id}, uri) do
    insert_note!(%Note{
      account_id: id,
      content: "bob's post",
      visibility: "public",
      ap_id: uri,
      domain: "remote.test",
      published_at: DateTime.utc_now() |> DateTime.truncate(:second)
    })
  end

  defp updated_event(note) do
    SukhiFedi.AccountRepo.one(
      from(e in SukhiFedi.Schema.OutboxEvent,
        where: e.subject == "sns.outbox.note.updated" and e.aggregate_id == ^to_string(note.id)
      )
    )
  end

  defp updated_event?(note), do: updated_event(note) != nil

  defp create_account!(username) do
    %Account{username: username, display_name: username, summary: ""}
    |> insert_account!()
  end
end
