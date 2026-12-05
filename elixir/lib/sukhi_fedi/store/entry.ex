# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Store.Entry do
  @moduledoc """
  The store's one entry: `SukhiShared.Store`, answered over the views. The delivery node calls it
  in the same BEAM (`combined/config/config.exs`).
  """
  @behaviour SukhiShared.Store

  import Ecto.Query

  alias SukhiFedi.{AccountRepo, Relays, Repo}
  alias SukhiFedi.Addons.Media
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.{Emoji, Follow, PullEntry, PullHead, PushSubscription}

  # How often an append starts over when another wrote the same log in between.
  @append_tries 5

  ## Follows

  @impl true
  def followers([]), do: []

  def followers(account_ids) do
    Repo.all(
      from(f in Follow,
        where: f.followee_id in ^account_ids and f.state == "accepted",
        select: %{follow_id: f.id, account_id: f.followee_id, actor_uri: f.follower_uri}
      )
    )
  end

  @impl true
  def following(actor_uri) do
    Repo.all(
      from(f in Follow,
        where: f.follower_uri == ^actor_uri and f.state in ["accepted", "pending"],
        select: f.followee_id
      )
    )
  end

  @impl true
  def forget_follows([]), do: :ok

  def forget_follows(follow_ids) do
    Repo.delete_all(from(f in Follow, where: f.id in ^follow_ids))
    :ok
  end

  ## Closing an account

  # It cannot be undone, so the account's row is read first: only one its owner closed.
  @impl true
  def erase_account(account_id) do
    case AccountRepo.get(Account, account_id) do
      %Account{domain: nil, deleted_at: %DateTime{}} -> erase(account_id)
      _ -> {:error, :not_closed}
    end
  end

  defp erase(account_id) do
    case Repo.erase_account(account_id, delete_files: &Media.delete_files/1) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  ## Relays, emoji, push

  @impl true
  def relay_inboxes, do: Relays.get_active_inbox_urls()

  @impl true
  def local_emoji(shortcode) do
    Repo.one(
      from(e in Emoji,
        where: e.shortcode == ^shortcode and is_nil(e.domain),
        select: %{url: e.image_url, static_url: e.static_url}
      )
    )
  end

  @impl true
  def forget_push_subscription(id) do
    Repo.delete_all(from(p in PushSubscription, where: p.id == ^id))
    :ok
  end

  ## The pull log

  @impl true
  def pull_append(account_id, activity_id, body),
    do: append(account_id, activity_id, body, @append_tries)

  # The entry and the head are one write. Two appends at once take the same seq: the second
  # write is refused (the entry's unique seq, or the head it read), and starts over.
  defp append(account_id, activity_id, body, tries) do
    case Repo.get_by(PullEntry, activity_id: activity_id) do
      %PullEntry{} = entry ->
        {:existing, numbers(entry)}

      nil ->
        head = Repo.get_by(PullHead, account_id: account_id)
        seq = if head, do: head.seq + 1, else: 1

        entry =
          PullEntry.changeset(%PullEntry{}, %{
            account_id: account_id,
            seq: seq,
            activity_id: activity_id,
            body: body
          })

        head_step =
          if head do
            {:update, {:head, Ecto.Changeset.change(head, seq: seq)}}
          else
            {:insert, {:head, PullHead.changeset(%PullHead{}, %{account_id: account_id, seq: seq})}}
          end

        case Repo.write_batch([{:insert, {:entry, entry}}, head_step]) do
          {:ok, %{entry: written}} ->
            {:appended, numbers(written)}

          {:error, _step, _what} when tries > 1 ->
            append(account_id, activity_id, body, tries - 1)

          {:error, step, what} ->
            raise "pull log append of #{activity_id} failed at #{step}: #{inspect(what)}"
        end
    end
  end

  defp numbers(entry), do: %{id: entry.id, seq: entry.seq}

  @impl true
  def pull_retract(activity_id) do
    {n, _} = Repo.delete_all(from(e in PullEntry, where: e.activity_id == ^activity_id))
    n
  end

  # The log is capped per account, so it is counted here, without the bodies.
  @impl true
  def pull_prune(now, keep_days, keep_per_actor) do
    cutoff = DateTime.add(now, -keep_days * 86_400, :second)

    rows =
      Repo.all(
        from(e in PullEntry,
          select: %{id: e.id, account_id: e.account_id, seq: e.seq, at: e.registered_at}
        )
      )

    gone =
      rows
      |> Enum.group_by(& &1.account_id)
      |> Enum.flat_map(fn {_, entries} ->
        {newest, over_cap} = entries |> Enum.sort_by(& &1.seq, :desc) |> Enum.split(keep_per_actor)
        over_cap ++ Enum.filter(newest, &(DateTime.compare(&1.at, cutoff) == :lt))
      end)

    gone
    |> Enum.map(& &1.id)
    |> Enum.chunk_every(1_000)
    |> Enum.each(fn ids -> Repo.delete_all(from(e in PullEntry, where: e.id in ^ids)) end)

    gone
    |> Enum.group_by(& &1.account_id, & &1.seq)
    |> Enum.each(fn {account_id, seqs} ->
      through = Enum.max(seqs)

      Repo.update_all(
        from(h in PullHead, where: h.account_id == ^account_id and h.pruned_through < ^through),
        set: [pruned_through: through]
      )
    end)

    length(gone)
  end

  @impl true
  def pull_after(after_id) do
    PullEntry
    |> after_entry(after_id)
    |> order_by([e], asc: e.id)
    |> select([e], %{
      id: e.id,
      account_id: e.account_id,
      seq: e.seq,
      activity_id: e.activity_id,
      body: e.body
    })
    |> Repo.all()
  end

  @impl true
  def pull_heads_after(after_id) do
    PullEntry
    |> after_entry(after_id)
    |> select([e], %{id: e.id, account_id: e.account_id, seq: e.seq})
    |> Repo.all()
    |> Enum.group_by(& &1.account_id)
    |> Enum.map(fn {account_id, entries} ->
      %{
        account_id: account_id,
        seq: entries |> Enum.map(& &1.seq) |> Enum.max(),
        max_id: entries |> Enum.map(& &1.id) |> Enum.max()
      }
    end)
  end

  defp after_entry(query, nil), do: query
  defp after_entry(query, id), do: where(query, [e], e.id > ^id)
end
