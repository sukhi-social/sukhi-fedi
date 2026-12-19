# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.BlockImpact do
  @moduledoc """
  What blocking a server would cut, said before an admin decides
  (`docs/GOV_PLAN.ja.md` §3b, 2): how many people here follow someone
  there and how many are followed from there, how many reports there are
  about its accounts, and whether it is already blocked and why.

  Read only. The numbers are what this server knows: follows that involve
  one of our people, and reports made here.
  """

  import Ecto.Query

  alias SukhiFedi.{AccountRepo, Repo, Servers}
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.{Follow, Report}

  # `in` lists are sent in pieces this long, so a big server's thousands of
  # known accounts never make one huge query.
  @chunk 500

  @type t :: %{
          domain: String.t(),
          known_accounts: non_neg_integer(),
          we_follow: %{follows: non_neg_integer(), people: non_neg_integer()},
          they_follow: %{follows: non_neg_integer(), people: non_neg_integer()},
          reports: %{open: non_neg_integer(), total: non_neg_integer()},
          block: %{severity: String.t(), reason: String.t() | nil} | nil
        }

  @doc """
  The impact of blocking `domain`:

    * `known_accounts` — accounts from there this server has seen
    * `we_follow` — accepted follows from our people to theirs, and how
      many of our people that is
    * `they_follow` — accepted follows from their people to ours, and how
      many of our people are followed
    * `reports` — reports about their accounts, open and in all
    * `block` — the block already in place, or nil
  """
  @spec for_domain(String.t()) :: t()
  def for_domain(domain) when is_binary(domain) do
    d = domain |> String.trim() |> String.downcase()

    accounts =
      AccountRepo.all(
        from a in Account,
          where: fragment("lower(?)", a.domain) == ^d,
          select: {a.id, a.actor_uri}
      )

    ids = Enum.map(accounts, &elem(&1, 0))
    uris = accounts |> Enum.map(&elem(&1, 1)) |> Enum.reject(&is_nil/1)

    # We only keep follows that one of our people made or received, so a
    # follow of their account was made here, and a follow by one of theirs
    # was made to one of ours.
    we_follow =
      edges(ids, fn chunk ->
        from f in Follow, where: f.state == "accepted" and f.followee_id in ^chunk, select: f.follower_uri
      end)

    they_follow =
      edges(uris, fn chunk ->
        from f in Follow, where: f.state == "accepted" and f.follower_uri in ^chunk, select: f.followee_id
      end)

    %{
      domain: d,
      known_accounts: length(ids),
      we_follow: we_follow,
      they_follow: they_follow,
      reports: reports(ids),
      block: block(d)
    }
  end

  # Count the follows and the distinct people on our side of them (`query`
  # selects our side).
  defp edges(keys, query) do
    ours =
      keys
      |> Enum.chunk_every(@chunk)
      |> Enum.flat_map(&Repo.all(query.(&1)))

    %{follows: length(ours), people: ours |> Enum.uniq() |> length()}
  end

  defp reports(ids) do
    statuses =
      ids
      |> Enum.chunk_every(@chunk)
      |> Enum.flat_map(fn chunk ->
        Repo.all(from r in Report, where: r.target_id in ^chunk, select: r.status)
      end)

    %{open: Enum.count(statuses, &(&1 == "open")), total: length(statuses)}
  end

  defp block(domain) do
    case Servers.get(domain) do
      %{block_severity: s, block_reason: r} when is_binary(s) -> %{severity: s, reason: r}
      _ -> nil
    end
  end
end
