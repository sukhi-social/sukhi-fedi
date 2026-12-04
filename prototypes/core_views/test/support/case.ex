# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule CoreViews.Case do
  @moduledoc "A Repo on an empty store for each test."
  use ExUnit.CaseTemplate

  alias CoreViews.{Boost, Follow, Note, Reaction, Repo}

  using do
    quote do
      import CoreViews.Case
      import Ecto.Query
      alias CoreViews.{Actor, Boost, Follow, Note, Reaction, Repo, Timelines, Tombstone}
    end
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "core_views_#{System.os_time()}")
    File.rm_rf!(dir)

    backend =
      cond do
        System.get_env("HOSI_REAL") == nil ->
          [hosi: Ecto.Hosi.Fake]

        dtlv = System.get_env("HOSI_DTLV") ->
          [khana: [dtlv: dtlv]]

        true ->
          java = System.get_env("HOSI_JAVA", "java")
          [khana: [jvm: System.fetch_env!("HOSI_JAR"), java: java]]
      end

    start_supervised!(
      {Repo, [dir: dir, schemas: Repo.views(), ids: :uuidv7] ++ backend},
      restart: :temporary
    )

    on_exit(fn -> File.rm_rf!(dir) end)

    # the accounts the tests use: a reference must name a record that is there
    for n <- [2, 3, 4], do: actor!(n)
    :ok
  end

  @doc "The name record of `account(n)`."
  def actor!(n) do
    insert!(%CoreViews.Actor{}, &CoreViews.Actor.changeset/2, %{
      id: account(n),
      ap_id: uri(account(n)),
      username: "u#{n}"
    })
  end

  def note!(account_id, attrs \\ %{}) do
    attrs = Map.merge(%{account_id: account_id, content: "hello"}, Map.new(attrs))
    insert!(%Note{}, &Note.changeset/2, attrs)
  end

  def boost!(account_id, note, attrs \\ %{}) do
    attrs = Map.merge(%{account_id: account_id, note_id: note.id}, Map.new(attrs))
    insert!(%Boost{}, &Boost.changeset/2, attrs)
  end

  def react(account_id, note, emoji) do
    attrs = %{account_id: account_id, note_id: note.id, emoji: emoji}
    insert(%Reaction{}, &Reaction.changeset/2, attrs)
  end

  def follow!(follower_id, followee_id, state \\ "accepted") do
    insert!(%Follow{}, &Follow.changeset/2, %{
      follower_id: follower_id,
      follower_uri: uri(follower_id),
      followee_id: followee_id,
      state: state
    })
  end

  def insert(struct, changeset, attrs), do: Repo.insert(changeset.(struct, attrs))

  def insert!(struct, changeset, attrs) do
    {:ok, record} = insert(struct, changeset, attrs)
    record
  end

  @doc "An account id as PostgreSQL gives it: a UUIDv7, not a record of hosigraph."
  def account(n), do: "01900000-0000-7000-8000-" <> String.pad_leading("#{n}", 12, "0")

  @doc """
  Many records through their changesets, in batches of 2,000 (`insert_all` passes the changeset
  by, so a row would have no stored time, and it cannot be given an id).
  """
  def insert_many(struct, changeset, attrs_list) do
    attrs_list
    |> Enum.chunk_every(2_000)
    |> Enum.flat_map(fn chunk ->
      steps =
        for {attrs, i} <- Enum.with_index(chunk), do: {:insert, {i, changeset.(struct, attrs)}}

      {:ok, written} = Repo.write_batch(steps, timeout: 120_000)
      for i <- 0..(length(chunk) - 1), do: Map.fetch!(written, i)
    end)
  end

  @doc """
  A UUID as ecto_hosi keeps it, a 128-bit integer. `Repo.facts/1` answers ids in this form, and
  it and `Repo.erase_account/1` take an id only in this form (README, "What does not fit").
  """
  def kept(uuid) do
    {:ok, n} = Ecto.Type.dump(Ecto.Hosi.UUIDv7, uuid)
    n
  end

  def uri(account_id), do: "https://here.test/users/#{account_id}"
end
