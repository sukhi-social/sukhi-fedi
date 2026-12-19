# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.PullTables do
  @moduledoc """
  Test helpers for the Pull Federation records: the log and its heads are views of the store, the
  rest are PostgreSQL tables. Plain Ecto (no raw SQL).
  """

  import Ecto.Query

  alias SukhiFedi.{AccountRepo, Repo}
  alias SukhiFedi.Views.{PullEntry, PullHead}

  @doc "Set an actor's head to at least `seq`."
  def put_head(account_id, seq) do
    case Repo.get_by(PullHead, account_id: account_id) do
      nil ->
        %PullHead{}
        |> PullHead.changeset(%{account_id: account_id, seq: seq})
        |> Repo.insert!()

      %{seq: at} = head when at < seq ->
        head |> Ecto.Changeset.change(seq: seq) |> Repo.update!()

      _ ->
        :ok
    end

    :ok
  end

  def prune_through(account_id, seq),
    do:
      from(h in PullHead, where: h.account_id == ^account_id)
      |> Repo.update_all(set: [pruned_through: seq])

  def put_log(account_id, seq, body \\ %{"type" => "Create"}) do
    %PullEntry{}
    |> PullEntry.changeset(%{
      account_id: account_id,
      seq: seq,
      activity_id: "act-#{account_id}-#{seq}",
      body: body
    })
    |> Repo.insert!()

    :ok
  end

  def delete_log_through(account_id, seq),
    do: Repo.delete_all(from(l in PullEntry, where: l.account_id == ^account_id and l.seq <= ^seq))

  def delete_log_at(account_id, seq),
    do: Repo.delete_all(from(l in PullEntry, where: l.account_id == ^account_id and l.seq == ^seq))

  def put_pending(host, actor_uri, head) do
    AccountRepo.insert_all("pull_pending", [
      %{
        id: id(),
        host: host,
        actor_uri: actor_uri,
        head: head,
        received_at: NaiveDateTime.utc_now()
      }
    ])

    :ok
  end

  def pending(host) do
    from(p in "pull_pending",
      where: p.host == ^host,
      order_by: p.actor_uri,
      select: [p.actor_uri, p.head]
    )
    |> AccountRepo.all()
  end

  def put_cursor(actor_uri, host, seq) do
    AccountRepo.insert_all("pull_cursors", [
      %{
        id: id(),
        actor_uri: actor_uri,
        host: host,
        seq: seq,
        updated_at: NaiveDateTime.utc_now()
      }
    ])

    :ok
  end

  def cursor(actor_uri),
    do: AccountRepo.all(from(c in "pull_cursors", where: c.actor_uri == ^actor_uri, select: [c.seq]))

  def put_host(host, failures),
    do:
      AccountRepo.insert_all("pull_hosts", [
        %{
          id: id(),
          host: host,
          next_pull_at: NaiveDateTime.utc_now(),
          failures: failures
        }
      ])

  def put_peer(host, failures, last_error) do
    AccountRepo.insert_all("pull_peers", [
      %{
        id: id(),
        host: host,
        failures: failures,
        last_error: last_error,
        notified_at: NaiveDateTime.utc_now()
      }
    ])
  end

  # By table name there is no schema to make the UUIDv7 key: the raw 16 bytes.
  defp id, do: Ecto.UUID.bingenerate(version: 7, precision: :monotonic)
end
