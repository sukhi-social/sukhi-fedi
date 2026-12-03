# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiShared.Uuid do
  @moduledoc """
  The id of a row in PostgreSQL (`SukhiFedi.AccountRepo`): an account, a
  session, an OAuth app, … A UUIDv7, lower-case text with hyphens, 36 bytes.
  An account is the same id wherever it is pointed at.

  `cast/1` reads one that comes from outside (a path, a form, a job's args)
  and is the one place that does. Inside, `is_uuid/1` is enough.
  """

  defguard is_uuid(id) when is_binary(id) and byte_size(id) == 36

  @doc "`{:ok, id}` in the one form used inside, or `:error`."
  @spec cast(term()) :: {:ok, String.t()} | :error
  def cast(id) when is_binary(id), do: Ecto.UUID.cast(id)
  def cast(_), do: :error
end
