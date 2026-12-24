# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Is the store whole, and what does it answer? For memory.sh switch. `verify`
# folds the log into a new khana and compares it with the live one. The
# digest is over answers, so two khanas on one log must print the same.
import Ecto.Query
alias SukhiFedi.Repo
alias SukhiFedi.Views.{Follow, Note}

dir = System.get_env("BENCH_DIR") || "/bench"
meta = Ecto.Hosi.RepoApi.meta(Repo)
{us, verify} = if System.get_env("NO_VERIFY"), do: {0, :skipped}, else: :timer.tc(fn -> Hosi.request(meta.conn, :verify, nil, 900_000) end)
sha = fn t -> :crypto.hash(:sha256, :erlang.term_to_binary(t)) |> Base.encode16(case: :lower) |> binary_part(0, 16) end

notes = Repo.aggregate(Note, :count)
newest = Repo.all(from n in Note, order_by: [desc: n.id], limit: 500, select: {n.id, n.ap_id, n.content, n.visibility, n.registered_at})
File.write!(Path.join(dir, "newest-#{System.get_env("CHECK_LABEL")}"), Enum.map_join(newest, "\n", &inspect/1) <> "\n")
again = Repo.all(from n in Note, order_by: [desc: n.id], limit: 500, select: {n.id, n.ap_id, n.content, n.visibility, n.registered_at})
authors = newest |> Enum.map(&elem(&1, 0)) |> Enum.take(20)
some = Repo.all(from n in Note, where: n.id in ^authors, order_by: n.id)
follows = Repo.all(from f in Follow, select: {f.follower_uri, f.followee_id, f.state}) |> Enum.sort()

posted =
  case File.read(Path.join(dir, "posted")) do
    {:ok, s} -> String.split(s, "\n", trim: true)
    _ -> []
  end

missing = Enum.reject(posted, &Repo.get(Note, &1))

IO.puts("CHECK " <> JSON.encode!(%{
  verify: inspect(verify), verify_s: Float.round(us / 1.0e6, 1), notes: notes, follows: length(follows),
  digest: [sha.(newest), sha.(Enum.map(some, &{&1.id, &1.content, &1.tags})), sha.(follows)],
  sorted: newest == Enum.sort_by(newest, &elem(&1, 0), :desc), twice: again == newest, posted: length(posted), missing: length(missing)
}))
