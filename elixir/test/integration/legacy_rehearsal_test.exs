# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.LegacyRehearsalTest do
  @moduledoc """
  The whole move from a 0.4 server (a6253f7), on a real one: its PostgreSQL store, migrated by
  a6253f7 itself and filled by `scripts/migrate-0.4/rehearsal-seed.sql`, is exported by
  `Legacy.ExportPg` and taken in by `Legacy.Import`.

  Runs only when `LEGACY_PG_URL` names that database (`.github/workflows/migrate-0.4.yml`
  makes one). The export only reads it, so the test can run again on the same database.
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration
  @moduletag :tmp_dir

  @url System.get_env("LEGACY_PG_URL")
  if @url == nil, do: @moduletag(skip: "LEGACY_PG_URL is not set")

  alias SukhiFedi.{AccountRepo, Legacy, Repo}
  alias SukhiFedi.Schema.{Account, AccountDeletion, Announcement}
  alias SukhiFedi.Views

  @tricky "ね \"こ\"\\ \n\ttab 😺"

  defp new_id(kind, old), do: Views.Ids.to_uuid(to_string(old), kind)

  test "a dry run counts and writes nothing", %{tmp_dir: dir} do
    out = Path.join(dir, "rows.edn")
    manifest = Legacy.ExportPg.run(@url, out, dry_run: true)

    assert manifest["newest_migration"] == 20_261_029_000_001
    assert manifest["rows"]["accounts"] == 4
    assert manifest["pending"]["outbox"] == 0
    refute File.exists?(out)
    refute File.exists?(Legacy.ExportPg.manifest_path(out))
  end

  test "an outbox not yet sent stops the export", %{tmp_dir: dir} do
    {:ok, pid} = Postgrex.start_link(Ecto.Repo.Supervisor.parse_url(@url))

    insert = """
    INSERT INTO outbox (aggregate_type, aggregate_id, subject, payload, status, attempts,
                        inserted_at)
    VALUES ('note', 'rehearsal', 'ap.out', '{}', 'pending', 0, now())
    RETURNING id
    """

    %{rows: [[id]]} = Postgrex.query!(pid, insert, [])

    try do
      assert_raise RuntimeError, ~r/outbox/, fn ->
        Legacy.ExportPg.run(@url, Path.join(dir, "rows.edn"))
      end

      manifest = Legacy.ExportPg.run(@url, Path.join(dir, "rows.edn"), allow_pending: true)
      assert manifest["pending"]["outbox"] == 1
    after
      Postgrex.query!(pid, "DELETE FROM outbox WHERE id = $1", [id])
      GenServer.stop(pid)
    end
  end

  test "a scheduled job whose time has passed is unfinished work; one for later is booked",
       %{tmp_dir: dir} do
    {:ok, pid} = Postgrex.start_link(Ecto.Repo.Supervisor.parse_url(@url))

    insert = """
    INSERT INTO oban_jobs (state, queue, worker, args, scheduled_at, inserted_at)
    VALUES ('scheduled', 'default', $1, '{}', now() + ($2::text)::interval, now())
    RETURNING id
    """

    %{rows: [[late]]} = Postgrex.query!(pid, insert, ["Rehearsal.Late", "-1 hour"])
    %{rows: [[later]]} = Postgrex.query!(pid, insert, ["Rehearsal.Later", "1 day"])

    try do
      error =
        assert_raise RuntimeError, ~r/jobs due/, fn ->
          Legacy.ExportPg.run(@url, Path.join(dir, "rows.edn"))
        end

      assert error.message =~ "Rehearsal.Late (scheduled) 1"
      refute error.message =~ "Rehearsal.Later"

      manifest = Legacy.ExportPg.run(@url, Path.join(dir, "rows.edn"), dry_run: true, allow_pending: true)
      assert manifest["pending"]["jobs_due"] == 1
      assert manifest["pending"]["jobs_booked"] == %{"Rehearsal.Later" => 1}
    after
      Postgrex.query!(pid, "DELETE FROM oban_jobs WHERE id = ANY($1)", [[late, later]])
      GenServer.stop(pid)
    end
  end

  test "a 0.4 store moves over: every row read, the people and their things on new ids",
       %{tmp_dir: dir} do
    out = Path.join(dir, "rows.edn")
    manifest = Legacy.ExportPg.run(@url, out)

    # The manifest says what the file holds, and the file is what it says.
    assert manifest["sha256"] ==
             :crypto.hash(:sha256, File.read!(out)) |> Base.encode16(case: :lower)

    assert manifest["written"]["schema_migrations"] == nil
    assert manifest["skipped"]["oban_jobs"]

    report = Legacy.Import.run(out)

    # Every row the export wrote was read by the import: nothing fell between the two.
    for {table, n} <- manifest["written"], n > 0, Map.has_key?(report, table) do
      assert report[table][:read] == n, "#{table}: exported #{n}, read #{report[table][:read]}"
    end

    alice = new_id(:account, 1)
    bob = new_id(:account, 2)
    dave = new_id(:account, 3)
    mine = new_id(:note, 1000)

    # The values came through PostgreSQL's own types unchanged.
    account = AccountRepo.get!(Account, alice)
    assert account.display_name == @tricky
    assert account.birthday == ~D[1969-12-31]
    assert account.totp_secret == "s3cret"
    assert account.emojis == [%{"shortcode" => "blob"}]
    assert account.fields == [%{"name" => "site", "value" => "x"}]
    assert account.aliases == ["https://old.example/users/alice"]
    assert account.private_key_jwk == %{"kty" => "RSA", "d" => "a"}

    assert Repo.get!(Views.Actor, bob).ap_id == "https://remote.example/users/bob"
    assert Repo.get!(Views.Note, mine).content =~ "😺"

    # carol was closed on the old server, so stays closed.
    assert report["accounts"][:closed] == 1

    # A sample of the tables only 0.4 had.
    assert %{account_id: ^alice, target_id: ^bob} = Repo.one!(Views.Block)
    assert %{follower_id: ^bob, followee_id: ^alice} = Repo.one!(Views.FollowRequest)
    assert %{account_id: ^dave} = Repo.one!(Views.PollVote)
    assert Repo.aggregate(Views.Server, :count) == 2

    [cats] = Enum.filter(Repo.all(Views.Deco), &(&1.slug == "cats"))
    plate = AccountRepo.get!(Account, cats.actor_id)
    assert plate.username == "cats-deco" and plate.public_key_pem == "PEM-C"

    assert AccountRepo.one!(Announcement).content == "hello all"
    assert AccountRepo.one!(AccountDeletion).account_id == dave
  end
end
