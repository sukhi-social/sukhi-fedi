# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Views.Id do
  @moduledoc """
  Mastodon serializes ids as opaque strings. A store record has an
  integer id, emitted as its decimal string; an account (a PostgreSQL
  row) has a UUIDv7, emitted as it is. Wrapping the cast in this single
  function lets a future change of the shown form land here.
  """

  @spec encode(integer() | binary() | nil) :: String.t() | nil
  def encode(nil), do: nil
  def encode(n) when is_integer(n), do: Integer.to_string(n)
  def encode(s) when is_binary(s), do: s
end
