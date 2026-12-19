# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Ids do
  @moduledoc """
  The IDs of a record. The record's own id is a UUIDv7 (the Repo has `ids: :uuidv7`), and the API
  gives it as it is, local or remote. `s1k..` is the same UUID in a form for URLs (35 characters,
  reversible, `sukhi_id_s1_section_draft.md`).
  """

  import Ecto.Query, only: [where: 3, from: 2]

  @alphabet ~c"0123456789abcdefghjkmnpqrstvwxyz"
  @digits Map.new(Enum.with_index(@alphabet))
  @day_ms 86_400_000

  @doc "The `s1` ID of a UUIDv7. `code` is the category: `\"on\"`, `\"xa\"`, `\"xl\"`, `\"xf\"`."
  def s1(<<_::128>> = bin, <<_::binary-2>> = code) do
    <<ms::48, 7::4, rand_a::12, 2::2, rand_b::62>> = bin
    at = DateTime.from_unix!(ms, :millisecond)
    date = at |> DateTime.to_date() |> Date.to_iso8601(:basic)
    <<rand::74>> = <<rand_a::12, rand_b::62>>
    "s1k" <> code <> date <> "t" <> base32(rem(ms, @day_ms), 6) <> base32(rand, 15)
  end

  def s1(uuid, code) do
    {:ok, bin} = Ecto.UUID.dump(uuid)
    s1(bin, code)
  end

  @doc "`{:ok, %{uuid:, code:, unix_ms:}}` from a canonical `s1` ID."
  def decode_s1(
        <<"s1k", code::binary-2, y::binary-4, m::binary-2, d::binary-2, "t", ms::binary-6,
          rand::binary-15>>
      ) do
    with {:ok, date} <- Date.from_iso8601("#{y}-#{m}-#{d}"),
         {:ok, ms} when ms < @day_ms <- number(ms),
         {:ok, rand} when rand < 0x4000000000000000000 <- number(rand) do
      unix_ms = Date.diff(date, ~D[1970-01-01]) * @day_ms + ms
      <<rand_a::12, rand_b::62>> = <<rand::74>>
      {:ok, uuid} = Ecto.UUID.load(<<unix_ms::48, 7::4, rand_a::12, 2::2, rand_b::62>>)
      {:ok, %{uuid: uuid, code: code, unix_ms: unix_ms}}
    else
      _ -> :error
    end
  end

  def decode_s1(_), do: :error

  @doc """
  Give a new record its id, and put the time in that id into `field`: when the record was stored
  here. The pair (that time, id) sorts as the id does, so an index on it walks in id order. An id
  already given (an import, a test) is kept.
  """
  def put_new_id(%{data: %{id: nil}} = changeset, field) do
    id =
      Ecto.Changeset.get_field(changeset, :id) ||
        Ecto.UUID.generate(version: 7, precision: :monotonic)

    case Ecto.Type.cast(Ecto.Hosi.UUIDv7, id) do
      {:ok, id} ->
        changeset
        |> Ecto.Changeset.put_change(:id, id)
        |> Ecto.Changeset.put_change(field, stored_at(id))

      :error ->
        Ecto.Changeset.add_error(changeset, :id, "is not a UUIDv7")
    end
  end

  def put_new_id(changeset, _field), do: changeset

  @doc "The time in a UUIDv7, to the second."
  def stored_at(uuid) do
    {:ok, <<ms::48, _::80>>} = Ecto.UUID.dump(uuid)
    ms |> DateTime.from_unix!(:millisecond) |> DateTime.truncate(:second)
  end

  @doc "A new UUIDv7 that says `at`."
  def id_at(%DateTime{} = at) do
    {:ok, <<_::48, rest::80>>} = Ecto.UUID.dump(Ecto.UUID.generate(version: 7))
    {:ok, id} = Ecto.UUID.load(<<DateTime.to_unix(at, :millisecond)::48, rest::80>>)
    id
  end

  @doc """
  The least UUIDv7 at `at`: none made at or after `at` sorts below it. A bound, not a record's id;
  it keeps the version and variant bits, so it casts as a UUIDv7.
  """
  def first_at(%DateTime{} = at) do
    ms = DateTime.to_unix(at, :millisecond)
    {:ok, id} = Ecto.UUID.load(<<ms::48, 7::4, 0::12, 2::2, 0::62>>)
    id
  end

  @doc """
  The place a page starts after, given as an API ID (the UUID, or its `s1k` form). The one place
  a cursor from outside is read.

    * `{:ok, id}` – a record has the id, or had it (a deleted note, an undone boost)
    * `{:unknown, id}` – no record ever had it. hosigraph refuses such an id in an ordering
      comparison, so it must not reach one; a page after it is empty
    * `:error` – not an ID
  """
  def cursor(nil), do: :error

  def cursor(api_id) do
    with {:ok, id} <- parse_cursor(api_id) do
      if held?(id), do: {:ok, id}, else: {:unknown, id}
    end
  end

  # The tables an old number of each kind was counted in, in the order to look (a status was a
  # note or, in a timeline, a boost; notes counted from snowflakes, boosts from 1, so they do not
  # meet).
  @legacy %{
    status: ["notes", "boosts"],
    note: ["notes"],
    account: ["accounts"],
    notification: ["notifications"],
    poll: ["polls"],
    media: ["media"]
  }

  @doc """
  The UUID an ID from outside names, or `nil`: the one place the forms are turned into it. Takes
  the UUID, its `s1k` form, or a number the server gave before UUIDv7 (`kind` says what it
  numbered: #{inspect(Map.keys(@legacy))}; the migration tool kept the numbers in `legacy_ids`).
  """
  def to_uuid(api_id, kind \\ nil), do: hd(to_uuids([{api_id, kind}]))

  @doc "`to_uuid/2` for many `{api_id, kind}`, in order, with one read of `legacy_ids`."
  def to_uuids(pairs) do
    read = Enum.map(pairs, fn {api_id, kind} -> {read_id(api_id), kind} end)

    olds =
      for {{:old, n}, kind} <- read, Map.has_key?(@legacy, kind), uniq: true, do: n

    # the kinds asked for, so the read begins at the primary key's first column (kind, old_id)
    tables =
      for {{:old, _}, kind} <- read, table <- Map.get(@legacy, kind, []), uniq: true, do: table

    found = legacy(olds, tables)

    Enum.map(read, fn
      {{:ok, id}, _} -> id
      {{:old, n}, kind} -> Enum.find_value(Map.get(@legacy, kind, []), &found[{&1, n}])
      _ -> nil
    end)
  end

  defp read_id(api_id) do
    with :error <- parse_cursor(api_id) do
      case is_binary(api_id) && Integer.parse(api_id) do
        {n, ""} when n > 0 and n < 0x8000000000000000 -> {:old, n}
        _ -> :error
      end
    end
  end

  defp legacy([], _tables), do: %{}

  defp legacy(olds, tables) do
    from(l in "legacy_ids",
      where: l.kind in ^tables and l.old_id in ^olds,
      select: {{l.kind, l.old_id}, type(l.id, Ecto.UUID)}
    )
    |> SukhiFedi.AccountRepo.all()
    |> Map.new()
  end

  @doc """
  A record's id from outside (a UUID), when a record has it or had it; `nil` otherwise. hosigraph
  refuses an id no record ever had in any condition but a lone `id ==`: an id from outside that
  meets other conditions goes through here first.
  """
  def held(api_id) do
    case SukhiFedi.Coercion.parse_uuid(api_id) do
      nil -> nil
      id -> if held?(id), do: id
    end
  end

  @doc """
  Whether a record has the id (a UUID), or had it. ecto_hosi's own question before an insert with
  a given id (a delete keeps the id taken until an erase). `Repo.facts/1` cannot tell: a record
  deleted outright, like an undone boost, has no facts left.
  """
  def held?(id) do
    meta = Ecto.Hosi.RepoApi.meta(SukhiFedi.Repo)
    Ecto.Hosi.Backend.taken?(meta, Ecto.Hosi.RepoApi.entity_id(meta, id, "Views.Ids.cursor/1"))
  end

  @doc """
  `query` past a cursor from outside: its records whose `field` (the first binding's) is `:lt`,
  `:gt` or `:gte` the place `api_id` names. Not an ID: no cursor. An ID no record ever had: no
  records, by a condition that does not carry it (hosigraph refuses it in any condition but a
  lone `id ==`).
  """
  def after_cursor(query, op, api_id, field \\ :id) do
    case cursor(api_id) do
      {:ok, id} -> compare(query, op, field, id)
      {:unknown, _} -> nothing(query)
      :error -> query
    end
  end

  @doc "`query` with no records left: what a cursor no record ever had leaves."
  def nothing(query), do: where(query, [r], r.id in ^[])

  defp compare(query, :lt, field, id), do: where(query, [r], field(r, ^field) < ^id)
  defp compare(query, :gt, field, id), do: where(query, [r], field(r, ^field) > ^id)
  defp compare(query, :gte, field, id), do: where(query, [r], field(r, ^field) >= ^id)

  defp parse_cursor(api_id) do
    case Ecto.Type.cast(Ecto.Hosi.UUIDv7, api_id) do
      {:ok, id} ->
        {:ok, id}

      :error ->
        case decode_s1(normalize(api_id)) do
          {:ok, %{uuid: id}} -> {:ok, id}
          :error -> :error
        end
    end
  end

  @doc "A queried ID as it is searched (draft section 2.6). Only `s1k` is changed."
  def normalize(id) when is_binary(id) do
    case String.downcase(id) do
      "s1" <> _ = lower ->
        <<head::binary-size(5), rest::binary>> = pad_head(String.replace(lower, "-", ""))
        rest = String.replace(rest, ["o", "i", "l"], fn c -> if c == "o", do: "0", else: "1" end)

        case head <> rest do
          <<date::binary-13, "t", _::binary>> = ok when byte_size(date) == 13 -> ok
          <<date::binary-13, tail::binary>> -> date <> "t" <> tail
          other -> other
        end

      _ ->
        id
    end
  end

  # shorter than the head: nothing can match it
  defp pad_head(id) when byte_size(id) < 5, do: String.pad_trailing(id, 5, "?")
  defp pad_head(id), do: id

  defp base32(n, length) do
    for shift <- (length - 1)..0//-1, into: "" do
      <<Enum.at(@alphabet, Bitwise.band(Bitwise.bsr(n, shift * 5), 31))>>
    end
  end

  defp number(text) do
    text
    |> String.to_charlist()
    |> Enum.reduce_while({:ok, 0}, fn c, {:ok, n} ->
      case @digits do
        %{^c => d} -> {:cont, {:ok, n * 32 + d}}
        _ -> {:halt, :error}
      end
    end)
  end
end
