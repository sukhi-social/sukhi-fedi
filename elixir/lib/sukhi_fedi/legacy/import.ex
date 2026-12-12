# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Legacy.Import do
  @moduledoc """
  Moves the rows of the old Datalevin store (sukhi-fedi e3eef55, written out by `sukhi-export` as
  `rows.edn`) into this version: the store's records and PostgreSQL's account rows.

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
  """

  import Ecto.Query, only: [from: 2]

  alias SukhiFedi.{AccountRepo, Repo}
  alias SukhiFedi.Legacy.Rows
  alias SukhiFedi.Schema
  alias SukhiFedi.Views

  @batch 500

  # Old tables that are moved, in the order they are written.
  @moved ~w(accounts custom_emojis media notes note_media note_tags tags polls poll_options
            preview_cards boosts reactions follows notifications markers
            conversation_participants push_subscriptions oauth_apps oauth_access_tokens sessions
            webauthn_credentials invite_codes invite_code_uses)

  @left %{
    "inbound_events" => "the old store stays as the archive",
    "outbound_events" => "delivery log",
    "delivery_receipts" => "delivery log",
    "outbox" => "drained before the switch",
    "metric_samples" => "counters",
    "peer_capabilities" => "learnt again",
    "pull_stats" => "counters",
    "map_peers" => "learnt again",
    "maintenance_runs" => "log",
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
    ensure_known!(rows_path)
    ensure_empty!()
    ensure_clean_pg!()

    rows =
      rows_path
      |> Rows.stream(@moved)
      |> Enum.group_by(fn {t, _} -> t end, fn {_, r} -> r end)

    ctx =
      merge(%{rows: rows, same: %{}, replaced: %{}, report: %{}, written: MapSet.new(), stored: MapSet.new()})
    ctx = Map.merge(ctx, %{ids: ids(ctx.rows), domain: SukhiFedi.Config.domain!()})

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
  # Each such group becomes its oldest row, and the others' old ids name that row.
  defp merge(ctx) do
    Enum.reduce(~w(accounts notes custom_emojis), ctx, fn table, ctx ->
      list = ctx.rows[table] || []

      {keep, same} =
        list
        |> Enum.group_by(&same_key(table, &1))
        |> Enum.reduce({[], %{}}, fn
          {nil, group}, {keep, same} ->
            {group ++ keep, same}

          {_, group}, {keep, same} ->
            [first | rest] = Enum.sort_by(group, &{&1["created_at"] || &1["inserted_at"], &1["id"]})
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

  defp same_key("accounts", %{"domain" => d} = a) when is_binary(d), do: a["actor_uri"]
  defp same_key("accounts", a), do: {:local, String.downcase(a["username"])}
  defp same_key("notes", n), do: n["ap_id"]
  defp same_key("custom_emojis", e), do: {e["shortcode"], e["domain"]}

  # The old id a merged row now goes by.
  defp canon(ctx, table, old), do: Map.get(ctx.same, {table, old}, old)

  ## Ids

  # The new id of every old row that gets one, by {table, old id}.
  defp ids(rows) do
    polls = Map.new(rows["polls"] || [], &{&1["id"], &1["created_at"]})

    for {table, list} <- rows, table not in ~w(note_media note_tags tags), row <- list,
        into: %{} do
      at =
        row["created_at"] || row["inserted_at"] || row["used_at"] ||
          (table == "poll_options" && polls[row["poll_id"]]) ||
          raise("#{table} #{row["id"]} has no creation time")

      {{table, row["id"]}, uuid(at, row["id"])}
    end
  end

  @doc false
  # A UUIDv7 at `micros`, with `old_id` at the head of the random part.
  def uuid(micros, old_id) do
    rand = Bitwise.bsl(rem(old_id, Bitwise.bsl(1, 40)), 34) + :rand.uniform(Bitwise.bsl(1, 34)) - 1
    <<a::12, b::62>> = <<rand::74>>
    {:ok, uuid} = Ecto.UUID.load(<<div(micros, 1000)::48, 7::4, a::12, 2::2, b::62>>)
    uuid
  end

  defp id(ctx, table, old), do: old && Map.get(ctx.ids, {table, canon(ctx, table, old)})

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
    "push_subscriptions" => [:endpoint]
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

    ctx
    |> Map.update!(:written, &MapSet.union(&1, MapSet.new(written)))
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
    |> Map.put(:actor_by_uri, Map.new(rows, &{actor_uri(&1), &1.id}))
    |> Map.put(:local, MapSet.new(for a <- rows, is_nil(a[:domain]), do: a.id))
    |> Map.put(:username, Map.new(rows, &{&1.id, &1.username}))
    |> Map.put(:closed, for(a <- rows, a[:deleted_at], do: a.id))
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
    {ctx, list} = read(ctx, "media")

    store(ctx, "media", for m <- list do
      with {:ok, owner} <- owner(ctx, m["account_id"]) do
        attrs =
          m
          |> plain(Views.Media, [:id, :type, :account_id, :registered_at, :kind])
          |> Map.merge(%{id: id(ctx, "media", m["id"]), account_id: owner, kind: m["type"]})

        {:ok, record(Views.Media, attrs)}
      end
    end)
  end

  defp notes(ctx) do
    {ctx, list} = read(ctx, "notes")

    media_of =
      (ctx.rows["note_media"] || [])
      |> Enum.sort_by(& &1["id"])
      |> Enum.group_by(&canon(ctx, "notes", &1["note_id"]), &id(ctx, "media", &1["media_id"]))

    tag_name = Map.new(ctx.rows["tags"] || [], &{&1["id"], &1["name"]})
    tags_of =
      Enum.group_by(
        ctx.rows["note_tags"] || [],
        &canon(ctx, "notes", &1["note_id"]),
        &tag_name[&1["tag_id"]]
      )

    results =
      for n <- list do
        with {:ok, owner} <- owner(ctx, n["account_id"]) do
          skip = [:id, :type, :account_id, :registered_at, :published_at, :tags, :media_ids, :ap_id]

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
              media_ids: (media_of[n["id"]] || []) |> Enum.reject(&is_nil/1) |> Enum.uniq()
            })

          {:ok, record(Views.Note, attrs)}
        end
      end

    ctx
    |> count("note_media", :read, length(ctx.rows["note_media"] || []))
    |> count("note_tags", :read, length(ctx.rows["note_tags"] || []))
    |> store("notes", results)
    |> Map.put(:note_owner, Map.new(list, &{&1["id"], id(ctx, "accounts", &1["account_id"])}))
  end

  # A local note's address, as the old version made it from its id.
  defp note_uri(ctx, owner, old_id) do
    if local?(ctx, owner),
      do: "https://#{ctx.domain}/users/#{ctx.username[owner]}/notes/#{old_id}"
  end

  # A record that belongs to a note: the note's new id and its author.
  defp of_note(ctx, old_note_id) do
    case {id(ctx, "notes", old_note_id), ctx.note_owner[canon(ctx, "notes", old_note_id)]} do
      {nil, _} -> {:skip, :no_note}
      {_, nil} -> {:skip, :no_account}
      {note, owner} -> {:ok, note, owner}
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

    owner_of = Map.new(list, &{&1["id"], ctx.note_owner[canon(ctx, "notes", &1["note_id"])]})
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
            kind: c["type"] || "link"
          })

        {:ok, record(Views.PreviewCard, attrs)}
      end
    end)
  end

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
     %{invite_code_id: "invite_codes", account_id: "accounts"}}
  ]

  # The PostgreSQL tables the import writes besides `accounts` (`@pg`, `legacy_ids`) must be empty
  # too: an alias row from an earlier try would stop the import after it had written the rest.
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
    same = Map.new(ctx.same, fn {{kind, old}, to} -> {{kind, old}, ctx.ids[{kind, to}]} end)
    ids = Map.merge(ctx.ids, same)

    # A table the store writes records for keeps an alias only for a record that was written; the
    # PostgreSQL tables are written whole.
    alive? = fn kind, id ->
      kind not in ctx.stored or MapSet.member?(ctx.written, id)
    end

    rows =
      for {{kind, old}, id} <- ids,
          id = Map.get(ctx.replaced, id, id),
          alive?.(kind, id),
          do: %{kind: kind, old_id: old, id: dump!(id)}

    rows
    |> Enum.chunk_every(@batch)
    |> Enum.each(&AccountRepo.insert_all("legacy_ids", &1))

    count(ctx, "legacy_ids", :written, length(rows))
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
