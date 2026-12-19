# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Coercion do
  @moduledoc """
  The id-coercion helper shared by the context modules. Mastodon API ids arrive as strings; every
  record's id, in the store and in PostgreSQL, is a UUIDv7. `parse_uuid/1` is lenient: a bad string
  becomes `nil` (the caller then 404s rather than crashing), the right default for anything derived
  from request params.
  """

  @doc "A record's id (`SukhiShared.Uuid`), or `nil` when it isn't one."
  @spec parse_uuid(term()) :: String.t() | nil
  def parse_uuid(id) do
    case SukhiShared.Uuid.cast(id) do
      {:ok, id} -> id
      :error -> nil
    end
  end
end
