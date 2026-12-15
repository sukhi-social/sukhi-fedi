# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.ActorUpdateTest do
  @moduledoc """
  Inbound `Update(Person)` re-fetches the actor's shadow account — and
  only for a remote actor we already know, updating only itself.
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  import Ecto.Query, only: [from: 2]

  alias SukhiFedi.AP.Instructions.ActorUpdate
  alias SukhiFedi.Federation.ActorRefreshWorker
  alias SukhiFedi.Schema.Account

  @uri "https://remote.example/users/nuno"

  # one host has one actor per name (the name record): the name is the URI's last part
  defp remote!(uri \\ @uri) do
    username = uri |> URI.parse() |> Map.get(:path) |> Path.basename()

    insert_account!(%Account{
      username: username,
      display_name: username,
      summary: "",
      domain: URI.parse(uri).host,
      actor_uri: uri,
      avatar_url: "https://remote.example/old.png"
    })
  end

  defp person(uri) do
    %{
      "id" => uri,
      "type" => "Person",
      "preferredUsername" => "nuno",
      "inbox" => uri <> "/inbox",
      "icon" => %{"type" => "Image", "url" => "https://remote.example/new.png"}
    }
  end

  defp update(actor, object_id) do
    %{
      "type" => "Update",
      "actor" => actor,
      "object" => %{"type" => "Person", "id" => object_id}
    }
  end

  defp fetch_ok(json), do: fn _uri -> {:ok, json} end
  defp fetch_down, do: fn _uri -> {:error, :timeout} end

  defp retry_to(pid), do: fn uri -> send(pid, {:retry, uri}) end

  defp manual(fun), do: Oban.Testing.with_testing_mode(:manual, fun)

  defp refresh_jobs do
    SukhiFedi.Queue.repo().all(
      from(j in Oban.Job, where: j.worker == "SukhiFedi.Federation.ActorRefreshWorker")
    )
  end

  test "Update(Person) re-fetches and refreshes the avatar" do
    acct = remote!()
    assert :ok = ActorUpdate.maybe_handle(update(@uri, @uri), fetch_ok(person(@uri)))
    assert %Account{avatar_url: "https://remote.example/new.png"} = SukhiFedi.AccountRepo.get(Account, acct.id)
  end

  test "an object id that is not the actor is ignored" do
    acct = remote!()
    other = "https://remote.example/users/other"
    _ = remote!(other)

    test_pid = self()

    fetch = fn uri ->
      send(test_pid, {:fetched, uri})
      {:ok, person(uri)}
    end

    assert :ok = ActorUpdate.maybe_handle(update(@uri, other), fetch)
    refute_received {:fetched, _}
    assert %Account{avatar_url: "https://remote.example/old.png"} = SukhiFedi.AccountRepo.get(Account, acct.id)
  end

  test "an actor we have no row for is not created" do
    assert :ok = ActorUpdate.maybe_handle(update(@uri, @uri), fetch_ok(person(@uri)))
    assert SukhiFedi.AccountRepo.get_by(Account, actor_uri: @uri) == nil
  end

  test "a local actor is never re-fetched" do
    domain = SukhiFedi.Config.domain!()
    local = "https://#{domain}/users/someone"
    acct = remote!(local)
    test_pid = self()

    fetch = fn uri ->
      send(test_pid, {:fetched, uri})
      {:ok, person(uri)}
    end

    assert :ok = ActorUpdate.maybe_handle(update(local, local), fetch)
    refute_received {:fetched, _}
    assert %Account{avatar_url: "https://remote.example/old.png"} = SukhiFedi.AccountRepo.get(Account, acct.id)
  end

  test "a document from another host does not overwrite the row" do
    acct = remote!()
    evil = person("https://evil.example/users/nuno")
    assert :ok = ActorUpdate.maybe_handle(update(@uri, @uri), fetch_ok(evil))
    assert %Account{avatar_url: "https://remote.example/old.png"} = SukhiFedi.AccountRepo.get(Account, acct.id)
  end

  describe "when the re-fetch fails" do
    test "the actor is handed to a later retry and the row is left as it was" do
      acct = remote!()
      assert :ok = ActorUpdate.maybe_handle(update(@uri, @uri), fetch_down(), retry_to(self()))
      assert_received {:retry, @uri}
      assert %Account{avatar_url: "https://remote.example/old.png"} = SukhiFedi.AccountRepo.get(Account, acct.id)
    end

    test "a re-fetch that worked asks for no retry" do
      _ = remote!()
      assert :ok = ActorUpdate.maybe_handle(update(@uri, @uri), fetch_ok(person(@uri)), retry_to(self()))
      refute_received {:retry, _}
    end

    test "a document RemoteAccounts refuses is not retried: a second read says the same" do
      _ = remote!()
      evil = person("https://evil.example/users/nuno")
      assert :ok = ActorUpdate.maybe_handle(update(@uri, @uri), fetch_ok(evil), retry_to(self()))
      refute_received {:retry, _}
    end

    test "an actor we have no row for is neither fetched nor retried" do
      assert :ok = ActorUpdate.maybe_handle(update(@uri, @uri), fetch_down(), retry_to(self()))
      refute_received {:retry, _}
    end

    test "one waiting retry per actor, starting a minute later" do
      _ = remote!()

      manual(fn ->
        assert :ok = ActorUpdate.maybe_handle(update(@uri, @uri), fetch_down())
        assert :ok = ActorUpdate.maybe_handle(update(@uri, @uri), fetch_down())
      end)

      assert [%Oban.Job{args: %{"actor_uri" => @uri}, queue: "preview", state: "scheduled"} = job] =
               refresh_jobs()

      wait = DateTime.diff(job.scheduled_at, job.inserted_at, :second)
      assert wait in 55..65
    end
  end

  describe "refresh_known/2, which every retry runs" do
    test "a fetch error is returned so the job tries again" do
      _ = remote!()
      assert {:error, :timeout} = ActorUpdate.refresh_known(@uri, fetch_down())
    end

    test "a row deleted while the retry waited is not brought back" do
      test_pid = self()

      fetch = fn uri ->
        send(test_pid, {:fetched, uri})
        {:ok, person(uri)}
      end

      assert :ok = ActorUpdate.refresh_known(@uri, fetch)
      refute_received {:fetched, _}
      assert SukhiFedi.AccountRepo.get_by(Account, actor_uri: @uri) == nil
    end

    test "a document that reads is stored" do
      acct = remote!()
      assert :ok = ActorUpdate.refresh_known(@uri, fetch_ok(person(@uri)))
      assert %Account{avatar_url: "https://remote.example/new.png"} = SukhiFedi.AccountRepo.get(Account, acct.id)
    end
  end

  test "the waits between retries grow and stop growing at three hours" do
    assert Enum.map(1..6, &ActorRefreshWorker.wait_after/1) ==
             [300, 900, 3600, 10_800, 10_800, 10_800]
  end
end
