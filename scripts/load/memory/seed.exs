# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Fills an empty store for memory.sh: local accounts, remote actors on many
# hosts, notes of theirs, follows both ways. Not for production. Run inside
# the node with `rpc`.
alias SukhiFedi.{LocalAccounts, Repo}
alias SukhiFedi.Federation.RemoteAccounts
alias SukhiFedi.Views.{Follow, Note}

n = fn k, d -> String.to_integer(System.get_env(k) || d) end
locals = n.("SEED_LOCALS", "60")
remotes = n.("SEED_REMOTES", "1000")
notes = n.("SEED_NOTES", "30000")
hosts = n.("SEED_HOSTS", "300")
port = System.get_env("STUB_PORT") || "8099"
dir = System.get_env("BENCH_DIR") || "/bench"
t0 = System.monotonic_time(:second)
say = fn s -> IO.puts("seed #{System.monotonic_time(:second) - t0}s: #{s}") end

local =
  for i <- 0..(locals - 1) do
    {:ok, a} = LocalAccounts.create_admin("load#{i}", "loadtest-password-#{i}")
    a
  end

say.("#{locals} local accounts")
pem = File.read!(Path.join(dir, "actor.pub.pem"))

remote =
  for i <- 0..(remotes - 1) do
    base = "http://r#{rem(i, hosts)}.test:#{port}"

    {:ok, a} =
      RemoteAccounts.upsert_from_actor_json(%{
        "id" => "#{base}/users/u#{i}",
        "type" => "Person",
        "preferredUsername" => "u#{i}",
        "name" => "User #{i}",
        "summary" => "<p>" <> String.duplicate("hello ", 20) <> "</p>",
        "inbox" => "#{base}/users/u#{i}/inbox",
        "endpoints" => %{"sharedInbox" => "#{base}/inbox"},
        "publicKey" => %{"id" => "#{base}/users/u#{i}#main-key", "owner" => "#{base}/users/u#{i}", "publicKeyPem" => pem}
      })

    {a, base, i}
  end

say.("#{remotes} remote actors")
domain = SukhiFedi.Config.domain!()

batch = fn steps ->
  steps
  |> Stream.with_index()
  |> Stream.map(fn {cs, i} -> {:insert, {{:s, i}, cs}} end)
  |> Stream.chunk_every(500)
  |> Enum.each(fn chunk -> {:ok, _} = Repo.write_batch(chunk) end)
end

# every local account follows a third of the remote ones; the first `hosts`
# remote actors follow load0, one on each host, so one post goes to that many inboxes
out =
  for {a, i} <- Enum.with_index(local), {r, _, j} <- remote, rem(i + j, 3) == 0 do
    Follow.changeset(%Follow{}, %{follower_uri: "https://#{domain}/users/#{a.username}", follower_id: a.id, followee_id: r.id, state: "accepted"})
  end

back =
  for {r, _, _} <- Enum.take(remote, hosts) do
    Follow.changeset(%Follow{}, %{follower_uri: r.actor_uri, follower_id: r.id, followee_id: hd(local).id, state: "accepted"})
  end

batch.(out ++ back)
say.("#{length(out)} + #{length(back)} follows")

remote_t = List.to_tuple(remote)
words = ~w(sky river lamp paper quiet morning train window coffee letter garden winter small bright)
text = fn -> Enum.map_join(1..Enum.random(8..60), " ", fn _ -> Enum.random(words) end) end

Stream.map(1..notes, fn k ->
  {r, base, i} = elem(remote_t, rem(k * 7919, remotes))
  Note.changeset(%Note{}, %{account_id: r.id, ap_id: "#{base}/users/u#{i}/notes/#{k}", content: "<p>#{text.()}</p>", visibility: :public})
end)
|> batch.()

say.("#{notes} notes")

tokens =
  for a <- local do
    {:ok, %{token: token}} = LocalAccounts.issue_personal_token(a.id, %{"name" => "load", "expires_in_days" => 1})
    token
  end

File.write!(Path.join(dir, "tokens"), Enum.join(tokens, "\n"))
say.("done")
