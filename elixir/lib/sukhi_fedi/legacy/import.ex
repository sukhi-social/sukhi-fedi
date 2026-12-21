# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Legacy.Import do
  @moduledoc """
  Moves the rows of an old store, written out as `rows.edn`, into this version: the store's records
  and PostgreSQL's account rows. Two old stores write that file: the Datalevin store of e3eef55
  (`sukhi-export`), and the PostgreSQL store of the 0.4 line, a6253f7
  (`SukhiFedi.Legacy.ExportPg`). Both name tables and columns as a6253f7's PostgreSQL did.

  - Every old row gets a new UUIDv7. Its time is the row's own creation time, so old posts keep
    their place in the timelines; the old id, in the random part, keeps the order of rows made in
    the same millisecond.
  - `legacy_ids` gets `(old table, old id) → new id`, so old numbers and old addresses still open.
  - Values are written as the old store kept them, through `Ecto.Changeset.change/2`: the
    changesets that render or clean what a person typed already ran when the row was first
    written, and running them again would escape a post twice.
  - Records the store keeps go through `Repo.write_batch/1`, so they are in hosigraph's log, and
    an erase reaches them.

  It only writes into an empty store and an empty `accounts` table: an import over data would
  overwrite records. Tables not moved (the raw inbound archive, counters, receipts, logs, codes
  that live minutes) are listed in `@left`, with the reason.

  Memory does not grow with the big tables' rows (`@large`): they are read from the file again
  for each pass, a chunk at a time. What is kept for every row (its new id, a note's author,
  which records were written) is small and lives in ETS, outside the process heap.
  """

  import Ecto.Query, only: [from: 2]

  alias SukhiFedi.{AccountRepo, Repo}
  alias SukhiFedi.Legacy.{ExportPg, Rows}
  alias SukhiFedi.Schema
  alias SukhiFedi.Views

  @batch 500

  # Tables too big to hold in memory: never in `ctx.rows`, read with `each_chunk/3`.
  @large ~w(media notes note_media)

  # Old tables that are moved, in the order they are written.
  @moved ~w(accounts custom_emojis media notes note_media note_tags tags polls poll_options
            preview_cards boosts reactions follows notifications markers
            conversation_participants push_subscriptions oauth_apps oauth_access_tokens sessions
            webauthn_credentials invite_codes invite_code_uses
            blocks mutes bookmarks pinned_notes account_notes lists list_accounts follow_requests
            poll_votes follow_invites instance_blocks bubble_instances map_peers
            monitored_instances relays reports feedback_items quote_authorizations notes_drafts
            decos deco_notes deco_followers deco_prefs announcements announcement_dismissals
            admin_audits account_deletions)

  @left %{
    "inbound_events" => "the old store stays as the archive",
    "outbound_events" => "delivery log",
    "delivery_receipts" => "delivery log",
    "outbox" => "drained before the switch",
    "metric_samples" => "counters",
    "peer_capabilities" => "learnt again",
    "pull_stats" => "counters",
    "maintenance_runs" => "log",
    "note_cleanup_ledger" => "log",
    "nodeinfo_snapshots" => "history, polled again",
    "pull_log" => "log",
    "pull_cursors" => "learnt again",
    "pull_heads" => "learnt again",
    "pull_hosts" => "learnt again",
    "pull_peer_stats" => "counters",
    "pull_peers" => "learnt again",
    "pull_pending" => "learnt again",
    "webauthn_challenges" => "lives minutes",
    # Its Oban job stays in the old queue: published or cancelled before the switch
    # (docs/OPS_MIGRATE_FROM_0_4.ja.md).
    "scheduled_statuses" => "published or cancelled before the switch",
    "oban_jobs" => "the queue is in PostgreSQL",
    "email_codes" => "lives minutes",
    "oauth_authorization_codes" => "lives minutes"
  }

  @doc "What is not moved, and why."
  def left, do: @left

  @doc """
  The tables that have rows in `rows_path` and are neither moved nor listed in `@left`, sorted.
  A table the import has never heard of would be dropped without a word; `run/1` refuses to
  start while there is one, so someone decides what becomes of it first.
  """
  @spec unknown_tables(Path.t()) :: [String.t()]
  def unknown_tables(rows_path) do
    known = MapSet.new(@moved ++ Map.keys(@left))

    rows_path |> Rows.tables() |> MapSet.difference(known) |> Enum.sort()
  end

  @doc """
  Import `rows_path`. Returns a report: per old table, the rows read, written, and left out with
  the reason. Raises before writing anything if the file has rows in a table not listed here
  (`unknown_tables/1`), or if the store or `accounts` is not empty.
  """
  @spec run(Path.t()) :: map()
  def run(rows_path) do
    ensure_new_database!()
    ensure_known!(rows_path)
    ensure_empty!()
    ensure_clean_pg!()

    # Ecto logs every query with its parameters at :debug: millions of rows' worth.
    level = Logger.get_process_level(self())
    Logger.put_process_level(self(), :info)

    tables = for name <- [:ids, :note_owner, :written], into: %{}, do: {name, :ets.new(name, [:set])}

    try do
      import_rows(rows_path, tables)
    after
      Enum.each(Map.values(tables), &:ets.delete/1)

      if level,
        do: Logger.put_process_level(self(), level),
        else: Logger.delete_process_level(self())
    end
  end

  defp import_rows(rows_path, tables) do
    rows =
      rows_path
      |> Rows.stream(@moved -- @large)
      |> Enum.group_by(fn {t, _} -> t end, fn {_, r} -> r end)

    ctx = Map.merge(tables, %{path: rows_path, rows: rows, same: %{}, replaced: %{}})
    ctx = Map.merge(ctx, %{report: %{}, stored: MapSet.new()})

    ctx = ctx |> merge() |> merge_names() |> merge_notes()
    :ok = ids(ctx)
    ctx = Map.put(ctx, :domain, SukhiFedi.Config.domain!())

    ctx
    |> accounts()
    |> emojis()
    |> media()
    |> notes()
    |> polls()
    |> preview_cards()
    |> boosts()
    |> reactions()
    |> follows()
    |> notifications()
    |> markers()
    |> participants()
    |> push_subscriptions()
    |> marks()
    |> lists()
    |> asks()
    |> servers()
    |> relays()
    |> moderation()
    |> quote_authorizations()
    |> drafts()
    |> decos()
    |> dismissals()
    |> pg_tables()
    |> legacy_ids()
    |> close_accounts()
    |> Map.fetch!(:report)
  end

  defp ensure_known!(rows_path) do
    case unknown_tables(rows_path) do
      [] ->
        :ok

      tables ->
        raise "rows.edn has rows in tables this import does not know: " <>
                Enum.join(tables, ", ") <>
                ". Move them, or list them in @left with a reason, before the import."
    end
  end

  defp ensure_empty! do
    store = Repo.exists?(Views.Actor) or Repo.exists?(Views.Note)
    pg = AccountRepo.exists?(Schema.Account)

    if store or pg,
      do: raise("the store or accounts already holds rows: the import only fills empty ones")
  end

  ## Rows the old store kept twice

  # The old store had no unique keys, so a remote account or a note fetched twice is there twice.
  # Each such group becomes its oldest row, and the others' old ids name that row. A server that
  # fetched its own account kept it a second time as a remote one, at the same address: that copy
  # is merged into the local account, which stays whatever their ages.
  defp merge(ctx) do
    Enum.reduce(~w(accounts custom_emojis), ctx, fn table, ctx ->
      list = ctx.rows[table] || []

      {keep, same} =
        list
        |> Enum.group_by(&same_key(table, &1))
        |> Enum.reduce({[], %{}}, fn
          {nil, group}, {keep, same} ->
            {group ++ keep, same}

          {_, group}, {keep, same} ->
            [first | rest] =
              Enum.sort_by(group, &{remote_account?(table, &1), &1["created_at"] || &1["inserted_at"], &1["id"]})

            {[first | keep], Enum.reduce(rest, same, &Map.put(&2, {table, &1["id"]}, first["id"]))}
        end)

      case length(list) - length(keep) do
        0 ->
          ctx

        n ->
          %{ctx | rows: Map.put(ctx.rows, table, Enum.sort_by(keep, & &1["id"])),
                  same: Map.merge(ctx.same, same)}
          |> count(table, :read, n)
          |> count(table, {:left, :merged}, n)
      end
    end)
  end

  defp same_key("accounts", %{"domain" => d} = a) when is_binary(d) do
    if a["actor_uri"] == SukhiFedi.AP.ActorJson.actor_uri(a["username"]),
      do: {:local, String.downcase(a["username"])},
      else: a["actor_uri"]
  end

  defp same_key("accounts", a), do: {:local, String.downcase(a["username"])}
  defp same_key("custom_emojis", e), do: {e["shortcode"], e["domain"]}

  defp remote_account?("accounts", a), do: is_binary(a["domain"])
  defp remote_account?(_table, _row), do: false

  # Another server's name can be held by one account only. Two addresses under one name (the
  # server was set up again, or changed how it writes addresses) become the one fetched last;
  # the others' old ids and addresses name it.
  defp merge_names(ctx) do
    list = ctx.rows["accounts"] || []

    gone =
      list
      |> Enum.filter(&remote_account?("accounts", &1))
      |> Enum.group_by(&{&1["username"], &1["domain"]})
      |> Enum.flat_map(fn {_, group} ->
        [keep | rest] = Enum.sort_by(group, &{&1["last_fetched_at"] || &1["created_at"], &1["id"]}, :desc)
        Enum.map(rest, &{&1, keep["id"]})
      end)

    case gone do
      [] ->
        ctx

      _ ->
        into = Map.new(gone, fn {a, keep} -> {a["id"], keep} end)

        # rows merged into one that goes now follow it
        same =
          Map.new(ctx.same, fn
            {{"accounts", old}, to} -> {{"accounts", old}, Map.get(into, to, to)}
            other -> other
          end)

        same = Enum.reduce(into, same, fn {old, to}, acc -> Map.put(acc, {"accounts", old}, to) end)
        kept = Enum.reject(list, &is_map_key(into, &1["id"]))
        aliases = Enum.map(gone, fn {a, keep} -> {a["actor_uri"], keep} end)

        %{ctx | rows: Map.put(ctx.rows, "accounts", kept), same: same}
        |> Map.put(:aliases, aliases)
        |> count("accounts", :read, length(gone))
        |> count("accounts", {:left, :merged}, length(gone))
    end
  end

  # The same for notes, without holding them: by address, only the oldest seen so far is kept.
  # A note with no address is never merged.
  defp merge_notes(ctx) do
    oldest = :ets.new(:oldest_note, [:set])

    try do
      losers =
        ctx.path
        |> Rows.stream(["notes"])
        |> Enum.reduce([], fn
          {_, %{"ap_id" => ap_id} = n}, losers ->
            key = :crypto.hash(:sha256, ap_id)
            this = {n["created_at"] || n["inserted_at"], n["id"]}

            case :ets.lookup(oldest, key) do
              [] ->
                :ets.insert(oldest, {key, this})
                losers

              [{_, first}] when this < first ->
                :ets.insert(oldest, {key, this})
                [{elem(first, 1), key} | losers]

              _ ->
                [{n["id"], key} | losers]
            end

          _, losers ->
            losers
        end)

      same =
        Map.new(losers, fn {old, key} ->
          [{_, {_, first}}] = :ets.lookup(oldest, key)
          {{"notes", old}, first}
        end)

      case map_size(same) do
        0 ->
          ctx

        n ->
          %{ctx | same: Map.merge(ctx.same, same)}
          |> count("notes", :read, n)
          |> count("notes", {:left, :merged}, n)
      end
    after
      :ets.delete(oldest)
    end
  end

  # The rows of a `@large` table that were not merged into another, a chunk at a time.
  defp each_chunk(ctx, table, fun) do
    ctx.path
    |> Rows.stream([table])
    |> Stream.map(&elem(&1, 1))
    |> Stream.reject(&is_map_key(ctx.same, {table, &1["id"]}))
    |> Stream.chunk_every(@batch)
    |> Enum.reduce(ctx, fun)
  end

  # The old id a merged row now goes by.
  defp canon(ctx, table, old), do: Map.get(ctx.same, {table, old}, old)

  ## Ids

  # The new id of every old row that gets one, by {table, old id}, as 16 bytes in `ctx.ids`.
  defp ids(ctx) do
    polls = Map.new(ctx.rows["polls"] || [], &{&1["id"], &1["created_at"]})
    decos = Map.new(ctx.rows["decos"] || [], &{&1["id"], &1["created_at"]})

    put = fn table, row ->
      at =
        row["created_at"] || row["inserted_at"] || row["used_at"] || row["requested_at"] ||
          (table == "poll_options" && polls[row["poll_id"]]) ||
          (table == "deco_prefs" && (row["seen_at"] || decos[row["deco_id"]])) ||
          raise("#{table} #{row["id"]} has no creation time")

      :ets.insert(ctx.ids, {{table, row["id"]}, dump!(uuid(at, row["id"]))})
    end

    for {table, list} <- ctx.rows, table not in ~w(note_tags tags list_accounts), row <- list do
      put.(table, row)
    end

    ctx.path
    |> Rows.stream(@large -- ["note_media"])
    |> Stream.reject(fn {table, row} -> is_map_key(ctx.same, {table, row["id"]}) end)
    |> Enum.each(fn {table, row} -> put.(table, row) end)
  end

  @doc false
  # A UUIDv7 at `micros`, with `old_id` at the head of the random part.
  def uuid(micros, old_id) do
    # Some servers date posts before 1970, which an id cannot say: its time stops at 1970. The
    # row keeps its own date.
    micros = max(micros, 0)
    rand = Bitwise.bsl(rem(old_id, Bitwise.bsl(1, 40)), 34) + :rand.uniform(Bitwise.bsl(1, 34)) - 1
    <<a::12, b::62>> = <<rand::74>>
    {:ok, uuid} = Ecto.UUID.load(<<div(micros, 1000)::48, 7::4, a::12, 2::2, b::62>>)
    uuid
  end

  defp id(ctx, table, old), do: old && lookup_id(ctx, {table, canon(ctx, table, old)})

  defp lookup_id(ctx, key) do
    case :ets.lookup(ctx.ids, key) do
      [{_, bin}] -> Ecto.UUID.load!(bin)
      [] -> nil
    end
  end

  ## Values, as the old store kept them

  defp at(nil), do: nil
  defp at(us), do: us |> DateTime.from_unix!(:microsecond) |> DateTime.truncate(:second)

  defp json(nil), do: nil

  defp json(text) do
    case Jason.decode(text) do
      {:ok, v} -> v
      {:error, _} -> text
    end
  end

  defp inner_json(text) when is_binary(text), do: json(text)
  defp inner_json(v), do: v

  # Every field of `schema` the old row has, converted to the field's type.
  defp plain(row, schema, skip) do
    for f <- schema.__schema__(:fields), f not in skip, (v = row[to_string(f)]) != nil,
        into: %{} do
      {f, value(schema.__schema__(:type, f), v)}
    end
  end

  defp value(t, us) when t in [:utc_datetime, :naive_datetime], do: at(us)
  defp value(t, us) when t in [:utc_datetime_usec, :naive_datetime_usec],
    do: DateTime.from_unix!(us, :microsecond)

  defp value(:date, days), do: Date.from_gregorian_days(days)
  defp value(:map, text), do: text |> json() |> inner_json()
  # The old store kept a jsonb[] as a JSON array of JSON texts: `["{\"name\":…}"]`.
  defp value({:array, :map}, text), do: text |> json() |> List.wrap() |> Enum.map(&inner_json/1)
  defp value({:array, _}, text), do: json(text)
  defp value(:binary, text), do: Base.decode64!(text)

  # An enum (a note's visibility) is its name as text in the old row, an atom here.
  defp value(t, v) when is_tuple(t) and elem(t, 0) == :parameterized do
    case Ecto.Type.cast(t, v) do
      {:ok, cast} -> cast
      _ -> v
    end
  end

  defp value(_, v), do: v

  ## Writing

  defp count(ctx, table, key, n \\ 1) do
    update_in(ctx, [:report, Access.key(table, %{})], &Map.update(&1, key, n, fn m -> m + n end))
  end

  defp read(ctx, table) do
    list = ctx.rows[table] || []
    {count(ctx, table, :read, length(list)), list}
  end

  # The keys the store keeps unique where merged accounts and notes can make a record twice.
  @unique %{
    "boosts" => [:account_id, :note_id],
    "reactions" => [:account_id, :note_id, :emoji],
    "follows" => [:follower_uri, :followee_id],
    "polls" => [:note_id],
    "poll_options" => [:poll_id, :position],
    "preview_cards" => [:note_id],
    "notifications" => [:account_id, :from_account_id, :kind, :note_id],
    "conversation_participants" => [:conversation_ap_id, :account_id],
    "push_subscriptions" => [:endpoint],
    "blocks" => [:account_id, :target_id],
    "mutes" => [:account_id, :target_id],
    "bookmarks" => [:account_id, :note_id],
    "pinned_notes" => [:account_id, :note_id],
    "account_notes" => [:account_id, :target_id],
    "list_accounts" => [:list_id, :account_id],
    "follow_requests" => [:followee_id, :follower_id],
    "poll_votes" => [:account_id, :poll_id, :option_id],
    "follow_invites" => [:code],
    "relays" => [:actor_uri],
    "quote_authorizations" => [:note_id, :interacting_object_uri],
    "notes_drafts" => [:account_id],
    "decos" => [:slug],
    "deco_notes" => [:note_id],
    "deco_followers" => [:deco_id, :follower_id],
    "deco_prefs" => [:account_id, :deco_id],
    "announcement_dismissals" => [:announcement_id, :account_id]
  }

  # Store records, in batches. `changesets` is a list of `{:ok, changeset} | {:skip, reason}`.
  defp store(ctx, table, results) do
    {ok, skipped} = Enum.split_with(results, &match?({:ok, _}, &1))
    ctx = Enum.reduce(skipped, ctx, fn {:skip, why}, ctx -> count(ctx, table, {:left, why}) end)
    {ctx, ok} = once(ctx, table, ok)

    ok
    |> Enum.chunk_every(@batch)
    |> Enum.each(fn chunk ->
      steps = for {{:ok, cs}, i} <- Enum.with_index(chunk), do: {:insert, {i, cs}}

      case Repo.write_batch(steps) do
        {:ok, _} -> :ok
        other -> raise "#{table}: a batch was refused: #{inspect(other, limit: 20)}"
      end
    end)

    written = for {:ok, cs} <- ok, do: Ecto.Changeset.get_field(cs, :id)

    :ets.insert(ctx.written, Enum.map(written, &{&1}))

    ctx
    |> Map.update!(:stored, &MapSet.put(&1, table))
    |> count(table, :written, length(ok))
  end

  # Of records with the same unique key, the oldest; the others are counted as merged, and their
  # ids name it (`replaced`).
  defp once(ctx, table, ok) do
    case @unique[table] do
      nil ->
        {ctx, ok}

      key ->
        field = &Ecto.Changeset.get_field(elem(&1, 1), &2)

        {ok, gone} =
          ok
          |> Enum.sort_by(&field.(&1, :id))
          |> Enum.group_by(fn r -> Enum.map(key, &field.(r, &1)) end)
          |> Enum.reduce({[], []}, fn {_, [first | rest]}, {ok, gone} ->
            {[first | ok], Enum.map(rest, &{field.(&1, :id), field.(first, :id)}) ++ gone}
          end)

        ctx = %{ctx | replaced: Map.merge(ctx.replaced, Map.new(gone))}
        ctx = if gone == [], do: ctx, else: count(ctx, table, {:left, :merged}, length(gone))
        {ctx, ok}
    end
  end

  defp record(schema, attrs) do
    schema
    |> struct()
    |> Ecto.Changeset.change(attrs)
    |> Views.Ids.put_new_id(:registered_at)
  end

  ## Accounts: a PostgreSQL row and a name record, with one id

  defp accounts(ctx) do
    {ctx, list} = read(ctx, "accounts")

    rows =
      for a <- list do
        a
        |> plain(Schema.Account, [:id, :suspended_by_id])
        |> Map.merge(%{
          id: id(ctx, "accounts", a["id"]),
          suspended_by_id: id(ctx, "accounts", a["suspended_by_id"])
        })
      end

    rows
    |> Enum.chunk_every(@batch)
    |> Enum.each(&AccountRepo.insert_all(Schema.Account, &1))

    names =
      for a <- rows do
        {:ok,
         Views.Actor
         |> struct()
         |> Views.Actor.changeset(%{
           id: a.id,
           ap_id: actor_uri(a),
           username: a.username,
           domain: a[:domain],
           kind: if(is_nil(a[:domain]) and a[:is_bot], do: "Service", else: "Person")
         })}
      end

    ctx
    |> count("accounts", :written, length(rows))
    |> store("actors", names)
    |> Map.put(:actor_by_uri, actors_by_uri(ctx, rows))
    |> Map.put(:local, MapSet.new(for a <- rows, is_nil(a[:domain]), do: a.id))
    |> Map.put(:username, Map.new(rows, &{&1.id, &1.username}))
    |> Map.put(:closed, for(a <- rows, a[:deleted_at], do: a.id))
  end

  # A follow or a request knows the other side by its address, a merged one's included.
  defp actors_by_uri(ctx, rows) do
    aliases = Map.get(ctx, :aliases, [])
    Map.new(Enum.map(aliases, fn {uri, old} -> {uri, id(ctx, "accounts", old)} end) ++
              Enum.map(rows, &{actor_uri(&1), &1.id}))
  end

  # As `SukhiFedi.Names` makes it: an account of this server by its name, any other by its URI.
  defp actor_uri(a) do
    if a[:domain], do: a[:actor_uri], else: SukhiFedi.AP.ActorJson.actor_uri(a.username)
  end

  defp local?(ctx, account_id), do: MapSet.member?(ctx.local, account_id)

  # The name record a row points at, or why the row is left out.
  defp owner(ctx, old_account_id) do
    case id(ctx, "accounts", old_account_id) do
      nil -> {:skip, :no_account}
      id -> {:ok, id}
    end
  end

  ## Records

  defp emojis(ctx) do
    {ctx, list} = read(ctx, "custom_emojis")

    store(ctx, "custom_emojis", for e <- list do
      attrs =
        e
        |> plain(Views.Emoji, [:id, :type, :registered_at])
        |> Map.put(:id, id(ctx, "custom_emojis", e["id"]))

      {:ok, record(Views.Emoji, attrs)}
    end)
  end

  defp media(ctx) do
    ctx = ctx |> count("media", :read, 0) |> count("media", :written, 0)

    each_chunk(ctx, "media", fn list, ctx ->
      results =
        for m <- list do
          with {:ok, owner} <- owner(ctx, m["account_id"]) do
            attrs =
              m
              |> plain(Views.Media, [:id, :type, :account_id, :registered_at, :kind])
              |> Map.merge(%{id: id(ctx, "media", m["id"]), account_id: owner, kind: m["type"]})

            {:ok, record(Views.Media, attrs)}
          end
        end

      ctx
      |> count("media", :read, length(list))
      |> store("media", results)
    end)
  end

  defp notes(ctx) do
    # {note_media id, old media id} by note: the media are put in the order of the former.
    {media_of, joins} =
      ctx.path
      |> Rows.stream(["note_media"])
      |> Enum.reduce({%{}, 0}, fn {_, r}, {acc, n} ->
        note = canon(ctx, "notes", r["note_id"])
        item = {r["id"], r["media_id"]}
        {Map.update(acc, note, [item], &[item | &1]), n + 1}
      end)

    tag_name = Map.new(ctx.rows["tags"] || [], &{&1["id"], &1["name"]})

    tags_of =
      Enum.group_by(
        ctx.rows["note_tags"] || [],
        &canon(ctx, "notes", &1["note_id"]),
        &tag_name[&1["tag_id"]]
      )

    ctx =
      ctx
      |> count("note_media", :read, joins)
      |> count("note_tags", :read, length(ctx.rows["note_tags"] || []))
      |> count("notes", :read, 0)
      |> count("notes", :written, 0)

    skip = [:id, :type, :account_id, :registered_at, :published_at, :tags, :media_ids, :ap_id]

    each_chunk(ctx, "notes", fn list, ctx ->
      results =
        for n <- list do
          with {:ok, owner} <- owner(ctx, n["account_id"]) do
            media_ids =
              for {_, media} <- Enum.sort(Map.get(media_of, n["id"], [])),
                  uuid = id(ctx, "media", media),
                  uniq: true,
                  do: uuid

            attrs =
              n
              |> plain(Views.Note, skip)
              |> Map.merge(%{
                id: id(ctx, "notes", n["id"]),
                account_id: owner,
                ap_id: n["ap_id"] || note_uri(ctx, owner, n["id"]),
                published_at: at(n["created_at"]),
                sensitive: n["sensitive"] || false,
                tags: (tags_of[n["id"]] || []) |> Enum.reject(&is_nil/1) |> Enum.uniq(),
                media_ids: media_ids
              })

            {:ok, record(Views.Note, attrs)}
          end
        end

      # the author's old id: `of_note/2` finds the new one
      :ets.insert(ctx.note_owner, Enum.map(list, &{&1["id"], &1["account_id"]}))

      ctx
      |> count("notes", :read, length(list))
      |> store("notes", results)
    end)
  end

  # A local note's address, as the old version made it from its id.
  defp note_uri(ctx, owner, old_id) do
    if local?(ctx, owner),
      do: "https://#{ctx.domain}/users/#{ctx.username[owner]}/notes/#{old_id}"
  end

  # A record that belongs to a note: the note's new id and its author.
  defp of_note(ctx, old_note_id) do
    case {id(ctx, "notes", old_note_id), note_owner(ctx, old_note_id)} do
      {nil, _} -> {:skip, :no_note}
      {_, nil} -> {:skip, :no_account}
      {note, owner} -> {:ok, note, owner}
    end
  end

  # The new id of a note's author.
  defp note_owner(ctx, old_note_id) do
    case :ets.lookup(ctx.note_owner, canon(ctx, "notes", old_note_id)) do
      [{_, account}] -> id(ctx, "accounts", account)
      [] -> nil
    end
  end

  defp polls(ctx) do
    {ctx, list} = read(ctx, "polls")

    polls =
      for p <- list do
        with {:ok, note, owner} <- of_note(ctx, p["note_id"]) do
          attrs =
            p
            |> plain(Views.Poll, [:id, :type, :account_id, :registered_at, :note_id])
            |> Map.merge(%{id: id(ctx, "polls", p["id"]), note_id: note, account_id: owner})

          {:ok, record(Views.Poll, attrs)}
        end
      end

    owner_of = Map.new(list, &{&1["id"], note_owner(ctx, &1["note_id"])})
    ctx = store(ctx, "polls", polls)
    {ctx, options} = read(ctx, "poll_options")

    store(ctx, "poll_options", for o <- options do
      poll = id(ctx, "polls", o["poll_id"])

      case {poll, owner_of[o["poll_id"]]} do
        {nil, _} ->
          {:skip, :no_poll}

        # its poll was left out: its note or its account is not in the export
        {_, nil} ->
          {:skip, :no_poll}

        # its note was merged into one that has a poll already
        _ when is_map_key(ctx.replaced, poll) ->
          {:skip, :merged}

        {poll, owner} ->
          attrs =
            o
            |> plain(Views.PollOption, [:id, :type, :account_id, :registered_at, :poll_id])
            |> Map.merge(%{id: id(ctx, "poll_options", o["id"]), poll_id: poll, account_id: owner})

          {:ok, record(Views.PollOption, attrs)}
      end
    end)
  end

  defp preview_cards(ctx) do
    {ctx, list} = read(ctx, "preview_cards")
    skip = [:id, :type, :account_id, :registered_at, :note_id, :kind]

    store(ctx, "preview_cards", for c <- list do
      with {:ok, note, owner} <- of_note(ctx, c["note_id"]) do
        attrs =
          c
          |> plain(Views.PreviewCard, skip)
          |> Map.merge(%{
            id: id(ctx, "preview_cards", c["id"]),
            note_id: note,
            account_id: owner,
            kind: card_kind(c["type"])
          })

        {:ok, record(Views.PreviewCard, attrs)}
      end
    end)
  end

  # The old version kept the page's og:type or oEmbed type as it was ("website", "article", ...);
  # the store takes four kinds. What is not one of them is a plain link.
  defp card_kind(type) when type in ["link", "photo", "video", "rich"], do: type
  defp card_kind(_), do: "link"

  # A boost, a reaction or a follow of a local account had no stored address: the old version
  # made it from the row's id. It is kept, so the old address is still known.
  defp activity_uri(ctx, owner, path, old_id),
    do: if(local?(ctx, owner), do: "https://#{ctx.domain}/#{path}/#{old_id}")

  defp boosts(ctx) do
    {ctx, list} = read(ctx, "boosts")

    store(ctx, "boosts", for b <- list do
      with {:ok, owner} <- owner(ctx, b["account_id"]),
           {:ok, note, _} <- of_note(ctx, b["note_id"]) do
        {:ok,
         record(Views.Boost, %{
           id: id(ctx, "boosts", b["id"]),
           account_id: owner,
           note_id: note,
           published_at: at(b["created_at"]),
           ap_id: activity_uri(ctx, owner, "announces", b["id"])
         })}
      end
    end)
  end

  defp reactions(ctx) do
    {ctx, list} = read(ctx, "reactions")

    store(ctx, "reactions", for r <- list do
      with {:ok, owner} <- owner(ctx, r["account_id"]),
           {:ok, note, _} <- of_note(ctx, r["note_id"]) do
        {:ok,
         record(Views.Reaction, %{
           id: id(ctx, "reactions", r["id"]),
           account_id: owner,
           note_id: note,
           emoji: r["emoji"],
           ap_id: activity_uri(ctx, owner, "likes", r["id"])
         })}
      end
    end)
  end

  # The old follow knew its follower only by URI.
  defp follows(ctx) do
    {ctx, list} = read(ctx, "follows")

    store(ctx, "follows", for f <- list do
      with {:ok, followee} <- owner(ctx, f["followee_id"]),
           {:ok, follower} <- follower(ctx, f["follower_uri"]) do
        {:ok,
         record(Views.Follow, %{
           id: id(ctx, "follows", f["id"]),
           follower_id: follower,
           followee_id: followee,
           follower_uri: f["follower_uri"],
           state: f["state"],
           ap_id: activity_uri(ctx, follower, "follows", f["id"])
         })}
      end
    end)
  end

  defp follower(ctx, uri) do
    case ctx.actor_by_uri[uri] do
      nil -> {:skip, :follower_unknown}
      id -> {:ok, id}
    end
  end

  defp notifications(ctx) do
    {ctx, list} = read(ctx, "notifications")

    store(ctx, "notifications", for n <- list do
      with {:ok, owner} <- owner(ctx, n["account_id"]) do
        {:ok,
         record(Views.Notification, %{
           id: id(ctx, "notifications", n["id"]),
           account_id: owner,
           from_account_id: id(ctx, "accounts", n["from_account_id"]),
           note_id: id(ctx, "notes", n["note_id"]),
           kind: n["type"],
           read_at: at(n["read_at"]),
           dismissed_at: at(n["dismissed_at"])
         })}
      end
    end)
  end

  defp markers(ctx) do
    {ctx, list} = read(ctx, "markers")

    store(ctx, "markers", for m <- list do
      with {:ok, owner} <- owner(ctx, m["account_id"]) do
        attrs =
          m
          |> plain(Views.Marker, [:id, :type, :account_id, :registered_at, :last_read_id])
          |> Map.merge(%{
            id: id(ctx, "markers", m["id"]),
            account_id: owner,
            last_read_id: marker_id(ctx, m["timeline"], m["last_read_id"])
          })

        {:ok, record(Views.Marker, attrs)}
      end
    end)
  end

  # Where a timeline was read up to, as the new id: a note or a boost for `home`, a notification for
  # `notifications`. "0" is what the web client keeps for "nothing yet", and stays "0".
  defp marker_id(_ctx, "notifications", "0"), do: "0"
  defp marker_id(ctx, "notifications", text), do: surviving(ctx, text, ["notifications"])
  defp marker_id(ctx, _home, text), do: surviving(ctx, text, ["notes", "boosts"])

  # An old id as the id of the record that stands for it now (a merged record's id names the one
  # it was merged into).
  defp surviving(ctx, text, tables) do
    with true <- is_binary(text),
         {n, ""} <- Integer.parse(text),
         uuid when is_binary(uuid) <- Enum.find_value(tables, &id(ctx, &1, n)) do
      Map.get(ctx.replaced, uuid, uuid)
    else
      _ -> nil
    end
  end

  defp participants(ctx) do
    {ctx, list} = read(ctx, "conversation_participants")
    skip = [:id, :type, :account_id, :registered_at]

    store(ctx, "conversation_participants", for p <- list do
      with {:ok, owner} <- owner(ctx, p["account_id"]) do
        attrs =
          p
          |> plain(Views.ConversationParticipant, skip)
          |> Map.merge(%{id: id(ctx, "conversation_participants", p["id"]), account_id: owner})

        {:ok, record(Views.ConversationParticipant, attrs)}
      end
    end)
  end

  defp push_subscriptions(ctx) do
    {ctx, list} = read(ctx, "push_subscriptions")
    skip = [:id, :type, :account_id, :registered_at]

    store(ctx, "push_subscriptions", for p <- list do
      with {:ok, owner} <- owner(ctx, p["account_id"]) do
        attrs =
          p
          |> plain(Views.PushSubscription, skip)
          |> Map.merge(%{id: id(ctx, "push_subscriptions", p["id"]), account_id: owner})

        {:ok, record(Views.PushSubscription, attrs)}
      end
    end)
  end

  ## The rest of a 0.4 server: marks, lists, asks, servers, moderation, boards

  # The new id of a record an old row points at, only if that record was written (or the one it
  # was merged into). A store reference to a record that is not there would be refused.
  defp ref(_ctx, _table, nil), do: nil

  defp ref(ctx, table, old) do
    with uuid when is_binary(uuid) <- id(ctx, table, old),
         uuid = Map.get(ctx.replaced, uuid, uuid),
         true <- :ets.member(ctx.written, uuid) do
      uuid
    else
      _ -> nil
    end
  end

  # `refs`: field => how to find it in the old row.
  #   {:must, column, table} — the record `column` points at in `table`; the row is left out
  #                            without it
  #   {:may, column, table}  — the same, nil when it is not there
  #   {:pg, column, table}   — the new id of a row of a PostgreSQL table (`@pg`)
  #   {:actor, column}       — the name record of the actor URI in `column`
  #   {:author, column}      — the author of the note `column` points at
  defp resolve(ctx, row, refs) do
    Enum.reduce_while(refs, {:ok, %{}}, fn {field, how}, {:ok, acc} ->
      case resolve_one(ctx, row, how) do
        {:skip, why} -> {:halt, {:skip, why}}
        value -> {:cont, {:ok, Map.put(acc, field, value)}}
      end
    end)
  end

  defp resolve_one(ctx, row, {:must, column, table}) do
    case ref(ctx, table, row[column]) do
      nil -> {:skip, :"no_#{singular(table)}"}
      uuid -> uuid
    end
  end

  defp resolve_one(ctx, row, {:may, column, table}), do: ref(ctx, table, row[column])

  # a PostgreSQL row's new id: those tables are written whole
  defp resolve_one(ctx, row, {:pg, column, table}) do
    case id(ctx, table, row[column]) do
      nil -> {:skip, :"no_#{singular(table)}"}
      uuid -> uuid
    end
  end

  defp resolve_one(ctx, row, {:actor, column}) do
    case ctx.actor_by_uri[row[column]] do
      nil -> {:skip, :actor_unknown}
      uuid -> uuid
    end
  end

  defp resolve_one(ctx, row, {:author, column}) do
    case of_note(ctx, row[column]) do
      {:ok, _note, owner} -> owner
      skip -> skip
    end
  end

  defp singular("accounts"), do: :account
  defp singular("notes"), do: :note
  defp singular(table), do: String.trim_trailing(table, "s")

  # A table whose rows become records one for one: the old row's columns by name, its references
  # found again, its id the new one.
  defp moved(ctx, table, schema, refs, extra \\ fn _ -> %{} end) do
    {ctx, list} = read(ctx, table)
    skip = [:id, :type, :registered_at | Map.keys(refs)]

    store(ctx, table, for r <- list do
      with {:ok, found} <- resolve(ctx, r, refs) do
        attrs =
          r
          |> plain(schema, skip)
          |> Map.merge(found)
          |> Map.merge(extra.(r))
          |> Map.put(:id, id(ctx, table, r["id"]))

        {:ok, record(schema, attrs)}
      end
    end)
  end

  defp marks(ctx) do
    ctx
    |> moved("blocks", Views.Block, %{
      account_id: {:must, "account_id", "accounts"},
      target_id: {:must, "target_id", "accounts"}
    })
    |> moved("mutes", Views.Mute, %{
      account_id: {:must, "account_id", "accounts"},
      target_id: {:must, "target_id", "accounts"}
    })
    |> moved("bookmarks", Views.Bookmark, %{
      account_id: {:must, "account_id", "accounts"},
      note_id: {:must, "note_id", "notes"}
    })
    |> moved("pinned_notes", Views.Pin, %{
      account_id: {:must, "account_id", "accounts"},
      note_id: {:must, "note_id", "notes"}
    })
    |> moved("account_notes", Views.AccountNote, %{
      account_id: {:must, "author_account_id", "accounts"},
      target_id: {:must, "target_account_id", "accounts"}
    })
  end

  # A list's members had no id and no time of their own: each becomes a record of the list's owner.
  defp lists(ctx) do
    ctx = moved(ctx, "lists", Views.List, %{account_id: {:must, "account_id", "accounts"}})
    owner = Map.new(ctx.rows["lists"] || [], &{&1["id"], ref(ctx, "accounts", &1["account_id"])})

    moved(
      ctx,
      "list_accounts",
      Views.ListMember,
      %{list_id: {:must, "list_id", "lists"}, account_id: {:must, "account_id", "accounts"}},
      &%{owner_id: owner[&1["list_id"]]}
    )
  end

  defp asks(ctx) do
    ctx
    |> moved("follow_requests", Views.FollowRequest, %{
      follower_id: {:actor, "follower_uri"},
      followee_id: {:must, "followee_id", "accounts"}
    })
    |> moved("poll_votes", Views.PollVote, %{
      account_id: {:must, "account_id", "accounts"},
      poll_id: {:must, "poll_id", "polls"},
      option_id: {:must, "option_id", "poll_options"}
    })
    |> moved("follow_invites", Views.FollowInvite, %{account_id: {:must, "account_id", "accounts"}})
  end

  # Four old tables said four things about another server; this version keeps them on one record
  # per domain. The oldest row's id is the record's; the others' old ids name it.
  @server_tables ~w(instance_blocks bubble_instances map_peers monitored_instances)

  defp servers(ctx) do
    {ctx, rows} =
      Enum.reduce(@server_tables, {ctx, []}, fn table, {ctx, acc} ->
        {ctx, list} = read(ctx, table)
        {ctx, acc ++ Enum.map(list, &{table, &1})}
      end)

    groups = Enum.group_by(rows, fn {_, r} -> String.downcase(r["domain"]) end)

    {results, gone} =
      Enum.reduce(groups, {[], []}, fn {domain, group}, {results, gone} ->
        [keep | rest] = Enum.map(group, fn {t, r} -> id(ctx, t, r["id"]) end) |> Enum.sort()

        attrs =
          Enum.reduce(group, %{id: keep, domain: domain}, fn {t, r}, acc ->
            # the first table that says a thing says it
            Map.merge(server_attrs(ctx, t, r), acc)
          end)

        {[{:ok, record(Views.Server, attrs)} | results], Enum.map(rest, &{&1, keep}) ++ gone}
      end)

    ctx
    |> store("servers", results)
    |> Map.update!(:replaced, &Map.merge(&1, Map.new(gone)))
    |> Map.update!(:stored, &MapSet.union(&1, MapSet.new(@server_tables)))
  end

  defp server_attrs(ctx, "instance_blocks", r) do
    compact(%{
      block_severity: r["severity"],
      block_reason: r["reason"],
      decided_by_id: ref(ctx, "accounts", r["created_by_id"])
    })
  end

  defp server_attrs(ctx, "bubble_instances", r),
    do: compact(%{bubble: true, decided_by_id: ref(ctx, "accounts", r["created_by_id"])})

  defp server_attrs(ctx, "map_peers", r),
    do: compact(%{on_map: true, decided_by_id: ref(ctx, "accounts", r["created_by_id"])})

  defp server_attrs(ctx, "monitored_instances", r) do
    r
    |> plain(Views.Server, [:id, :type, :registered_at, :domain, :version])
    |> Map.merge(%{version: r["last_version"], watcher_id: ref(ctx, "accounts", r["actor_id"])})
    |> compact()
  end

  defp compact(map), do: for({k, v} <- map, v != nil, into: %{}, do: {k, v})

  defp relays(ctx),
    do: moved(ctx, "relays", Views.Relay, %{decided_by_id: {:may, "created_by_id", "accounts"}})

  defp moderation(ctx) do
    ctx
    |> moved("reports", Views.Report, %{
      account_id: {:may, "account_id", "accounts"},
      target_id: {:must, "target_id", "accounts"},
      note_id: {:may, "note_id", "notes"},
      resolved_by_id: {:may, "resolved_by_id", "accounts"}
    })
    |> moved("feedback_items", Views.Feedback, %{
      account_id: {:may, "account_id", "accounts"},
      handled_by_id: {:may, "handled_by_id", "accounts"}
    })
  end

  defp quote_authorizations(ctx) do
    moved(ctx, "quote_authorizations", Views.QuoteAuthorization, %{
      account_id: {:author, "note_id"},
      note_id: {:must, "note_id", "notes"},
      requester_id: {:actor, "requester_actor_uri"}
    })
  end

  defp drafts(ctx),
    do: moved(ctx, "notes_drafts", Views.Draft, %{account_id: {:must, "account_id", "accounts"}})

  # A board with a plate (`has_actor`) was its own actor, `{slug}-deco`, with keys on the board's
  # row. This version keeps such an actor as an `accounts` row (Group) and a name record; the keys
  # and the address stay the same, so the fediverse's follows of the board still reach it.
  defp decos(ctx) do
    {ctx, plates} = plates(ctx)

    ctx =
      moved(
        ctx,
        "decos",
        Views.Deco,
        %{
          created_by_id: {:may, "created_by_id", "accounts"},
          topic_by_id: {:may, "topic_by_id", "accounts"}
        },
        &compact(%{actor_id: plates[&1["id"]]})
      )

    ctx
    |> moved("deco_notes", Views.DecoNote, %{
      account_id: {:author, "note_id"},
      deco_id: {:must, "deco_id", "decos"},
      note_id: {:must, "note_id", "notes"}
    })
    |> moved("deco_followers", Views.DecoFollower, %{
      follower_id: {:actor, "follower_uri"},
      deco_id: {:must, "deco_id", "decos"}
    })
    |> moved("deco_prefs", Views.DecoPref, %{
      account_id: {:must, "account_id", "accounts"},
      deco_id: {:must, "deco_id", "decos"}
    })
  end

  # The plates' accounts and name records. Returns them by the old board id.
  defp plates(ctx) do
    taken = MapSet.new(for {id, u} <- ctx.username, local?(ctx, id), do: String.downcase(u))

    rows =
      for d <- ctx.rows["decos"] || [], d["has_actor"], d["slug"] do
        %{
          id: uuid(d["created_at"], d["id"]),
          username: SukhiFedi.AP.GroupJson.deco_username(d["slug"]),
          slug: d["slug"],
          display_name: d["name"],
          summary: d["description"] || "",
          actor_type: "Group",
          created_at: at(d["created_at"]),
          public_key_pem: d["public_key_pem"],
          public_key_jwk: value(:map, d["public_key_jwk"]),
          private_key_jwk: value(:map, d["private_key_jwk"]),
          ed25519_private_key_jwk: value(:map, d["ed25519_private_key_jwk"]),
          ed25519_public_multibase: d["ed25519_public_multibase"],
          old: d["id"]
        }
        |> compact()
      end

    # an account of the old server that already had the plate's name keeps it
    {rows, clash} = Enum.split_with(rows, &(not MapSet.member?(taken, String.downcase(&1.username))))
    ctx = if clash == [], do: ctx, else: count(ctx, "decos", {:left, :plate_name_taken}, length(clash))

    rows
    |> Enum.map(&Map.drop(&1, [:old, :slug]))
    |> Enum.chunk_every(@batch)
    |> Enum.each(&AccountRepo.insert_all(Schema.Account, &1))

    names =
      for p <- rows do
        {:ok,
         Views.Actor
         |> struct()
         |> Views.Actor.changeset(%{
           id: p.id,
           ap_id: SukhiFedi.AP.GroupJson.actor_uri(p.slug),
           username: p.username,
           kind: "Group"
         })}
      end

    ctx =
      ctx
      |> count("decos", :plates, length(rows))
      |> store("actors", names)

    {ctx, Map.new(rows, &{&1.old, &1.id})}
  end

  defp dismissals(ctx) do
    moved(
      ctx,
      "announcement_dismissals",
      Views.AnnouncementDismissal,
      %{
        account_id: {:must, "account_id", "accounts"},
        announcement_id: {:pg, "announcement_id", "announcements"}
      }
    )
  end

  ## PostgreSQL: signing in and invites

  # field => the old table its id points into
  @pg [
    {"oauth_apps", Schema.OauthApp, %{owner_account_id: "accounts"}},
    {"oauth_access_tokens", Schema.OauthAccessToken,
     %{app_id: "oauth_apps", account_id: "accounts"}},
    {"sessions", Schema.Session, %{account_id: "accounts"}},
    {"webauthn_credentials", Schema.WebauthnCredential, %{account_id: "accounts"}},
    {"invite_codes", Schema.InviteCode, %{issued_by_id: "accounts", on_behalf_of_id: "accounts"}},
    {"invite_code_uses", Schema.InviteCodeUse,
     %{invite_code_id: "invite_codes", account_id: "accounts"}},
    {"announcements", Schema.Announcement, %{}},
    {"admin_audits", Schema.AdminAudit,
     %{admin_account_id: "accounts", target_account_id: "accounts"}},
    {"account_deletions", Schema.AccountDeletion, %{account_id: "accounts"}}
  ]

  @doc "The PostgreSQL tables an import writes: what a reset empties (`Release.reset_legacy_import/1`)."
  def pg_tables_written, do: ["accounts", "legacy_ids" | Enum.map(@pg, &elem(&1, 0))]

  # The PostgreSQL tables the import writes besides `accounts` (`@pg`, `legacy_ids`) must be empty
  # too: an alias row from an earlier try would stop the import after it had written the rest.
  @doc """
  Raises if the database `AccountRepo` points at is a 0.4 server's, i.e. has a6253f7's newest
  migration in `schema_migrations`. Import and reset write and migrate their target; aimed at the
  old database by mistake (a host name the script cannot tell apart), they would break the one
  thing the move promises: the old database is only read.
  """
  def ensure_new_database! do
    %{rows: [[present]]} =
      AccountRepo.query!(
        """
        SELECT to_regclass('schema_migrations') IS NOT NULL
           AND EXISTS (SELECT 1 FROM schema_migrations WHERE version = $1)
        """,
        [ExportPg.version()]
      )

    if present do
      raise "this database holds a6253f7's newest migration (#{ExportPg.version()}): it is a " <>
              "0.4 server's, not the new one's. The import and the reset write their target, " <>
              "and the old database is only ever read. Point DB_NAME at the new database."
    end

    :ok
  end

  defp ensure_clean_pg! do
    case Enum.find(["legacy_ids" | Enum.map(@pg, &elem(&1, 0))], fn table ->
           AccountRepo.exists?(from(r in table, select: 1))
         end) do
      nil -> :ok
      table -> raise("PostgreSQL table #{table} already holds rows: the import only fills empty ones")
    end
  end

  defp pg_tables(ctx) do
    Enum.reduce(@pg, ctx, fn {table, schema, refs}, ctx ->
      {ctx, list} = read(ctx, table)

      rows =
        for r <- list do
          r
          |> plain(schema, [:id | Map.keys(refs)])
          |> Map.put(:id, id(ctx, table, r["id"]))
          |> Map.merge(Map.new(refs, fn {f, to} -> {f, id(ctx, to, r[to_string(f)])} end))
        end

      rows |> Enum.chunk_every(@batch) |> Enum.each(&AccountRepo.insert_all(schema, &1))
      count(ctx, table, :written, length(rows))
    end)
  end

  ## The old ids

  defp legacy_ids(ctx) do
    # a merged row's old id names the row it was merged into
    same =
      Stream.map(ctx.same, fn {{kind, old}, to} -> {{kind, old}, lookup_id(ctx, {kind, to})} end)

    ids =
      Stream.resource(
        fn -> :ets.select(ctx.ids, [{:"$1", [], [:"$1"]}], @batch) end,
        fn
          :"$end_of_table" -> {:halt, nil}
          {found, more} -> {found, :ets.select(more)}
        end,
        fn _ -> :ok end
      )
      |> Stream.map(fn {key, bin} -> {key, Ecto.UUID.load!(bin)} end)

    # A table the store writes records for keeps an alias only for a record that was written; the
    # PostgreSQL tables are written whole.
    alive? = fn kind, id ->
      kind not in ctx.stored or :ets.member(ctx.written, id)
    end

    written =
      ids
      |> Stream.concat(same)
      |> Stream.flat_map(fn {{kind, old}, id} ->
        id = Map.get(ctx.replaced, id, id)

        if id && alive?.(kind, id),
          do: [%{kind: kind, old_id: old, id: dump!(id)}],
          else: []
      end)
      |> Stream.chunk_every(@batch)
      |> Enum.reduce(0, fn rows, n ->
        AccountRepo.insert_all("legacy_ids", rows)
        n + length(rows)
      end)

    count(ctx, "legacy_ids", :written, written)
  end

  defp dump!(uuid) do
    {:ok, bin} = Ecto.UUID.dump(uuid)
    bin
  end

  ## Closed accounts

  # Closed here, they are closed again the way this version closes one: what they made is erased,
  # and the name record stays as a tombstone, so the name is not given again.
  defp close_accounts(ctx) do
    Enum.reduce(ctx.closed, ctx, fn id, ctx ->
      {:ok, _} = Repo.erase_account(id)
      count(ctx, "accounts", :closed)
    end)
  end

  @doc "The rows `legacy_ids` holds, by old table (for checking an import)."
  def legacy_counts do
    AccountRepo.all(from(l in "legacy_ids", group_by: l.kind, select: {l.kind, count()}))
    |> Map.new()
  end
end
