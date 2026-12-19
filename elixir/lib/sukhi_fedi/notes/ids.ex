# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Notes.Ids do
  @moduledoc """
  Note ids and AP URLs, both directions.

  Every note keeps its AP id (`ap/uri`). A remote note's is the one its server gave; a local
  note's is `https://<domain>/users/<u>/notes/<id>`, made with its id before it is written
  (`new_local/1`), since `ap/uri` cannot change once written.
  """

  import Ecto.Query

  alias SukhiFedi.{Accounts, Repo}
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.Note

  @uuid "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"

  @doc "Parse a note id (a UUID); nil otherwise."
  @spec parse_id(term()) :: String.t() | nil
  def parse_id(id), do: SukhiFedi.Coercion.parse_uuid(id)

  @doc "Parse an integer or numeric string (a count, a number of seconds); nil otherwise."
  @spec parse_int(term()) :: integer() | nil
  def parse_int(n) when is_integer(n), do: n

  def parse_int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  def parse_int(_), do: nil

  @doc """
  The id and AP id of a note `account_id` is about to write here: `%{id:, ap_id:}`, to put in
  the note's attrs. Nil when the account is not a local one.
  """
  @spec new_local(String.t(), String.t() | nil) :: %{id: String.t(), ap_id: String.t()} | nil
  def new_local(account_id, id \\ nil) do
    case Accounts.get(account_id) do
      %Account{domain: nil, username: username} ->
        id = id || new_id()
        %{id: id, ap_id: local_url(username, id)}

      _ ->
        nil
    end
  end

  @doc "A new note id (UUIDv7): made in the order of writing, as the timelines read it."
  @spec new_id() :: String.t()
  def new_id, do: Ecto.UUID.generate(version: 7, precision: :monotonic)

  @doc "The AP URL of a local note."
  def local_url(username, note_id),
    do: "https://#{SukhiFedi.Config.domain!()}/users/#{username}/notes/#{note_id}"

  @doc "A note's AP id, looked up by id. Nil when the note doesn't exist."
  @spec note_ap_id(String.t()) :: String.t() | nil
  def note_ap_id(note_id) do
    Repo.one(from(n in Note, where: n.id == ^note_id, select: n.ap_id))
  end

  @doc "A note's AP id, from the note."
  @spec local_note_ap_id(Note.t() | term()) :: String.t() | nil
  def local_note_ap_id(%Note{ap_id: ap_id}), do: ap_id
  def local_note_ap_id(_), do: nil

  @doc """
  The id from one of our own note URLs; nil otherwise. A note imported from before UUIDv7 keeps
  its old address (`/users/alice/notes/123`): its id is found by that address.
  """
  @spec local_note_id_from_uri(term()) :: String.t() | nil
  def local_note_id_from_uri(uri) when is_binary(uri) do
    domain = Regex.escape(SukhiFedi.Config.domain!())

    case Regex.run(~r{^https?://#{domain}/users/[^/]+/notes/(#{@uuid})$}, uri) do
      [_, id] -> id
      _ -> if Regex.match?(~r{^https?://#{domain}/users/[^/]+/notes/[^/]+$}, uri), do: by_ap_id(uri)
    end
  end

  def local_note_id_from_uri(_), do: nil

  defp by_ap_id(uri), do: Repo.one(from(n in Note, where: n.ap_id == ^uri, select: n.id))
end
