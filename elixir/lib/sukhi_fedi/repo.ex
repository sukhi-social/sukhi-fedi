# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Repo do
  @moduledoc """
  The business data in hosigraph, through `ecto_hosi` (docs/STORE.md). Accounts,
  the audit trail and the outbox are not here (`SukhiFedi.AccountRepo`), nor are
  the job queues (`SukhiFedi.QueueRepo`): all of those are in PostgreSQL.
  """

  use Ecto.Repo,
    otp_app: :sukhi_fedi,
    adapter: Ecto.Adapters.Hosi

  # A Multi of known changesets is one atomic write; anything else is run step
  # by step and undone on rollback (Ecto.Hosi.StaticMulti, Ecto.Hosi.Tx).
  use Ecto.Hosi.StaticMulti

  @postgres_tables Enum.map(SukhiFedi.Store.Hosi.postgres(), & &1.__schema__(:source))

  # The store answers a query for a table it does not hold with no rows, so a
  # call meant for `SukhiFedi.AccountRepo` would pass for "not found". Every
  # query goes through here and is refused instead.
  @impl true
  def prepare_query(_operation, query, opts) do
    refuse_postgres!(query)
    {query, opts}
  end

  defp refuse_postgres!(%Ecto.Query{} = query) do
    Enum.each([query.from | query.joins], &refuse_source!/1)
    for %{subqueries: subqueries} <- query.wheres, sub <- subqueries, do: refuse_source!(sub)
  end

  defp refuse_source!(%Ecto.SubQuery{query: query}), do: refuse_postgres!(query)
  defp refuse_source!(%{source: %Ecto.SubQuery{} = sub}), do: refuse_source!(sub)

  defp refuse_source!(%{source: {table, _}}) when table in @postgres_tables do
    raise ArgumentError, "#{table} is a table of SukhiFedi.AccountRepo, not of the store"
  end

  defp refuse_source!(_), do: :ok

  # Where hosigraph keeps its files and how it reaches Datalevin, from the same
  # variables the Datalevin store read (DATALEVIN_DIR, DATALEVIN_BIN), in a
  # subdirectory of its own: the two do not share a format. `HOSI_RACKET` (the
  # images set it) runs the khana inside this process, with no other program:
  # khana-rs (Rust), which libhosi holds and which reads nothing from the
  # directory; the name is from khana-rkt, a Racket bundle, before it. Without
  # it the khana is the native `dtlv`, or with `HOSI_JAR` (and `HOSI_JAVA`)
  # Datalevin as a JVM with the standalone jar: for development and tests.
  # A switch makes the khana again from the log.
  @impl true
  def init(_type, config) do
    c = SukhiFedi.Store.Config.current()

    config =
      config
      |> Keyword.put_new(:dir, Path.join(c.dir, "ecto_hosi"))
      |> Keyword.put_new_lazy(:khana, fn -> khana(c) end)
      |> Keyword.put_new_lazy(:schemas, &SukhiFedi.Store.Hosi.schemas/0)
      |> Keyword.put_new(:ids, :uuidv7)

    {:ok, config}
  end

  defp khana(c) do
    case {System.get_env("HOSI_RACKET"), System.get_env("HOSI_JAR")} do
      {bundle, _} when is_binary(bundle) -> [racket: bundle]
      {nil, nil} -> [dtlv: c.bin]
      {nil, jar} -> [jvm: jar, java: System.get_env("HOSI_JAVA", "java")]
    end
  end
end
