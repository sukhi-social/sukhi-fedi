# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.ActorDeleteTest do
  @moduledoc """
  An actor's own `Delete`: someone on another server closed their account. The account's copy
  here is closed and what it made is erased, but only after its server says it is gone.
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import Ecto.Query

  alias SukhiFedi.AccountRepo
  alias SukhiFedi.AP.Instructions
  alias SukhiFedi.AP.Instructions.ActorDelete
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.{Note, Reaction}

  @public "https://www.w3.org/ns/activitystreams#Public"

  defp remote!(name, host) do
    insert_account!(%Account{
      username: name,
      display_name: name,
      summary: "about #{name}",
      domain: host,
      actor_uri: "https://#{host}/users/#{name}",
      inbox_url: "https://#{host}/users/#{name}/inbox"
    })
  end

  defp local!(name),
    do: insert_account!(%Account{username: name, display_name: name, summary: ""})

  defp mirror_note!(%Account{actor_uri: actor, domain: host}, slug) do
    uri = "https://#{host}/notes/#{slug}"

    :ok =
      Instructions.execute(
        %{
          "action" => "save",
          "object" => %{
            "type" => "Create",
            "actor" => actor,
            "object" => %{
              "type" => "Note",
              "id" => uri,
              "attributedTo" => actor,
              "content" => slug,
              "to" => [@public]
            }
          }
        },
        host
      )

    Repo.get_by!(Note, ap_id: uri)
  end

  defp jobs do
    SukhiFedi.Queue.repo().all(
      from(j in Oban.Job,
        where: j.worker == "SukhiFedi.AP.Instructions.ActorDelete.Worker",
        select: j.args
      )
    )
  end

  # The job is kept, not run (tests run Oban inline): what it would do is `run/2`'s tests.
  defp self_delete(%Account{actor_uri: actor, domain: host}, object \\ nil) do
    delete = %{"type" => "Delete", "actor" => actor, "object" => object || actor}

    Oban.Testing.with_testing_mode(:manual, fn ->
      Instructions.execute(%{"action" => "save", "object" => delete}, host)
    end)
  end

  describe "the Delete" do
    test "of the actor itself queues the check, and changes nothing yet" do
      gone = remote!("leaver", "far.example")
      note = mirror_note!(gone, "n1")

      assert :ok = self_delete(gone)

      assert [%{"actor_uri" => uri}] = jobs()
      assert uri == gone.actor_uri
      assert Repo.get(Note, note.id)
      assert %Account{deleted_at: nil} = AccountRepo.get!(Account, gone.id)
    end

    test "of a note, or of someone else, queues nothing" do
      a = remote!("a", "far.example")
      b = remote!("b", "far.example")

      self_delete(a, "https://far.example/notes/x")
      self_delete(a, b.actor_uri)

      assert jobs() == []
    end
  end

  describe "run/2" do
    test "closes the account and erases its notes, and what others left on them, once its server says it is gone" do
      gone = remote!("leaver", "far.example")
      reader = local!("reader")
      note = mirror_note!(gone, "n1")
      Repo.insert!(Reaction.changeset(%Reaction{}, %{account_id: reader.id, note_id: note.id, emoji: "👍"}))

      assert ActorDelete.run(gone.actor_uri, fn _ -> true end) == :closed

      closed = AccountRepo.get!(Account, gone.id)
      assert closed.deleted_at
      assert closed.summary == nil
      refute Repo.get(Note, note.id)
      # By the reader, not by the note: an erased note's id is no longer one the store knows,
      # and a query that names it is refused.
      assert Repo.all(from(r in Reaction, where: r.account_id == ^reader.id)) == []
    end

    test "leaves an actor its server still serves as it is" do
      still = remote!("stayer", "far.example")
      note = mirror_note!(still, "n2")

      assert ActorDelete.run(still.actor_uri, fn _ -> false end) == :still_there

      assert %Account{deleted_at: nil} = AccountRepo.get!(Account, still.id)
      assert Repo.get(Note, note.id)
    end

    test "never touches a local account, nor one already closed" do
      me = local!("me")
      me_uri = "https://#{SukhiFedi.Config.domain!()}/users/me"

      assert ActorDelete.run(me_uri, fn _ -> true end) == :not_ours
      assert %Account{deleted_at: nil} = AccountRepo.get!(Account, me.id)

      gone = remote!("twice", "far.example")
      assert ActorDelete.run(gone.actor_uri, fn _ -> true end) == :closed
      assert ActorDelete.run(gone.actor_uri, fn _ -> true end) == :not_ours
    end
  end
end
