# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiFedi.IntegrationCase do
  @moduledoc """
  Support for integration tests running against a live docker-compose.test.yml
  stack.

  The business data is Datalevin: it needs the `dtlv` binary and a directory
  to open (`DATALEVIN_DIR`). The job queue is PostgreSQL.

  Expected services (see docker-compose.test.yml):
    * Postgres on localhost:15432 (database: sukhi_fedi_test), for the queue
    * NATS on localhost:14222 (plain core — no streams to create)
    * Bun fedify NATS Micro service connected to the above NATS

  Bring up the stack:

      docker compose -f docker-compose.test.yml up -d

  Run integration tests (`make test-pgrust` does all of this without Docker):

      DATALEVIN_DIR=$(mktemp -d) DATALEVIN_DURABILITY=nosync mix test --only integration

  The default `mix test` excludes the `:integration` tag so unit tests stay
  hermetic.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      import SukhiFedi.IntegrationCase
      alias SukhiFedi.Repo
    end
  end

  setup do
    # The stores have no sandbox: every test starts from an empty database, an
    # empty job queue and empty account tables.
    if Process.whereis(SukhiFedi.Repo), do: wipe()

    # The store was just emptied; the emoji cache must not remember it.
    SukhiFedi.CustomEmojis.clear_cache()

    bypass = Bypass.open()

    {:ok,
     mock_remote: bypass,
     mock_remote_url: "http://localhost:#{bypass.port}"}
  end

  defp wipe do
    SukhiFedi.Store.Hosi.wipe!()
    SukhiFedi.QueueRepo.delete_all("oban_jobs")

    # The accounts' tables: CASCADE reaches every table that points at
    # `accounts`; the ones that point at nothing are named.
    # Ids go on from test to test: the rate limits remember accounts by id.
    SukhiFedi.AccountRepo.query!("""
    TRUNCATE accounts, join_applications, outbox, admin_audits,
             suspension_notices, suspension_pending, suspension_evidence, suspension_cutoffs,
             suspension_ignores,
             announcements, delivery_receipts, maintenance_runs, metric_samples,
             peer_capabilities, pull_cursors, pull_hosts, pull_peer_stats, pull_peers,
             pull_pending, pull_stats, legacy_ids, retention_holds
    CASCADE
    """)
  end

  @doc """
  Value for `@tag skip:` / `@moduletag skip:` on tests that write to S3.
  `scripts/test-pgrust.sh` sets SKIP_S3_TESTS=1 (pgrust alone has no S3);
  everywhere else this is `false` and the test runs.

  (A tag + `--exclude` can't do this: `--only integration` includes these
  tests, and in ExUnit an include beats an exclude.)
  """
  def s3_skip do
    if System.get_env("SKIP_S3_TESTS") == "1", do: "needs S3 (not on pgrust)", else: false
  end

  @doc """
  Writes an account row and its name record. The tests make their accounts here,
  so that where accounts are kept is said in one place.
  """
  def insert_account!(account) do
    account = SukhiFedi.AccountRepo.insert!(remote_uri(account))
    {:ok, _} = SukhiFedi.Names.ensure(account)
    account
  end

  # a remote row always has its actor URI (`Account.changeset_remote/2`)
  defp remote_uri(%{domain: domain, actor_uri: nil, username: username} = account)
       when is_binary(domain),
       do: %{account | actor_uri: "https://#{domain}/users/#{username}"}

  defp remote_uri(account), do: account

  @doc """
  Writes a note a test built as a struct, through `Note.changeset/3`: the note gets its id and
  `registered_at` there, and its content is escaped or sanitized as any note's is.
  """
  def insert_note!(%SukhiFedi.Views.Note{} = note) do
    %SukhiFedi.Views.Note{}
    |> SukhiFedi.Views.Note.changeset(set_fields(note), allow_blank_content: true)
    |> SukhiFedi.Repo.insert!()
  end

  @doc """
  Writes a record a test built as a struct (a boost, a reaction, a follow, a media...) through
  its view's `changeset/2`, where it gets its id and `registered_at`.
  """
  def insert_view!(%SukhiFedi.Views.Note{} = note), do: insert_note!(note)

  # A follow is owned by its follower's account (`follower_id`); a test that names the follower
  # by URI alone gets that account: the local one, a known remote one, or a new remote one.
  def insert_view!(%SukhiFedi.Views.Follow{follower_id: nil, follower_uri: uri} = follow)
      when is_binary(uri),
      do: insert_view!(%{follow | follower_id: account_id_for_uri!(uri)})

  def insert_view!(%mod{} = record),
    do: mod |> struct() |> mod.changeset(set_fields(record)) |> SukhiFedi.Repo.insert!()

  defp account_id_for_uri!(uri) do
    with nil <- SukhiFedi.AP.Instructions.Resolve.local_account_id_from_uri(uri),
         nil <- SukhiFedi.Accounts.by_actor_uri(uri) do
      %URI{host: host, path: path} = URI.parse(uri)
      username = path |> String.split("/", trim: true) |> List.last()

      insert_account!(%SukhiFedi.Schema.Account{
        username: username,
        display_name: username,
        summary: "",
        domain: host,
        actor_uri: uri,
        inbox_url: uri <> "/inbox"
      }).id
    else
      %{id: id} -> id
      id -> id
    end
  end

  defp set_fields(record) do
    record
    |> Map.from_struct()
    |> Map.drop([:__meta__])
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  @doc """
  Build the URL of a mock remote actor's inbox. Useful when writing
  delivery tests.
  """
  def mock_remote_inbox_url(bypass, actor \\ "mockuser") do
    "http://localhost:#{bypass.port}/users/#{actor}/inbox"
  end
end
