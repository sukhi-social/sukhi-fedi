# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Legacy.Rows do
  @moduledoc """
  Reads `rows.edn`, the rows of the old Datalevin store as `sukhi-export` wrote them: one row a
  line, `{:notes/id 10 :notes/content "…" …}`. A column that was NULL is not there.

  The values are what the old store kept, and nothing else: integers (ids, times in microseconds,
  dates in days), `true` / `false`, and strings (text, and also jsonb, arrays as JSON, bytea as
  Base64, decimals). Anything else in a line is refused, so a line that was not understood is
  never half read.
  """

  @doc "The rows of `tables` in `path`, as `{table, %{column => value}}`, in file order."
  @spec stream(Path.t(), [String.t()]) :: Enumerable.t()
  def stream(path, tables) do
    wanted = MapSet.new(tables)

    path
    |> File.stream!(:line)
    |> Stream.with_index(1)
    |> Stream.flat_map(fn {line, n} ->
      line = String.trim_trailing(line, "\n")

      case table_of(line) do
        nil ->
          raise ArgumentError, "rows.edn line #{n} is not a row"

        table ->
          if MapSet.member?(wanted, table), do: [{table, parse!(line, n)}], else: []
      end
    end)
  end

  @doc """
  The tables that have at least one row in `path`, read from each line's first key without
  parsing the line. A line that is not a row is refused, as in `stream/2`.
  """
  @spec tables(Path.t()) :: MapSet.t(String.t())
  def tables(path) do
    path
    |> File.stream!(:line)
    |> Stream.with_index(1)
    |> Enum.reduce(MapSet.new(), fn {line, n}, acc ->
      case table_of(String.trim_trailing(line, "\n")) do
        nil -> raise ArgumentError, "rows.edn line #{n} is not a row"
        table -> MapSet.put(acc, table)
      end
    end)
  end

  # The table, read from the first key without parsing the line: most of the file is tables
  # that are not moved.
  defp table_of("{:" <> rest) do
    case :binary.split(rest, "/") do
      [table, _] -> table
      _ -> nil
    end
  end

  defp table_of(_), do: nil

  @doc "One line's columns, as `%{column => value}`."
  @spec parse!(String.t(), pos_integer()) :: %{String.t() => term()}
  def parse!("{" <> rest, n), do: pairs(rest, %{}, n, nil)
  def parse!(_, n), do: raise(ArgumentError, "rows.edn line #{n} is not a row")

  # `table` is the first key's table; a later key of another table is not part of this row.
  defp pairs("}", acc, _n, _table), do: acc
  defp pairs(" " <> rest, acc, n, table), do: pairs(rest, acc, n, table)

  defp pairs(":" <> rest, acc, n, table) do
    [key, rest] = :binary.split(rest, " ")
    [this, col] = :binary.split(key, "/")

    if table not in [nil, this],
      do: raise(ArgumentError, "rows.edn line #{n}: a column of #{this} in a row of #{table}")

    {value, rest} = value(rest, n)
    pairs(rest, Map.put(acc, col, value), n, this)
  end

  defp pairs(_, _acc, n, _table), do: raise(ArgumentError, "rows.edn line #{n}: unexpected text")

  defp value("\"" <> rest, n), do: string(rest, [], n)
  defp value("true" <> rest, _n), do: {true, rest}
  defp value("false" <> rest, _n), do: {false, rest}

  defp value(rest, n) do
    case Regex.run(~r/\A-?\d+/, rest) do
      [digits] ->
        size = byte_size(digits)
        {String.to_integer(digits), binary_part(rest, size, byte_size(rest) - size)}

      nil ->
        raise ArgumentError,
              "rows.edn line #{n}: a value that is not an integer, a boolean or a string"
    end
  end

  # Clojure's printed string: \" \\ \n \t \r \b \f, and \uXXXX to be safe.
  defp string("\"" <> rest, acc, _n), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  defp string("\\\"" <> rest, acc, n), do: string(rest, ["\"" | acc], n)
  defp string("\\\\" <> rest, acc, n), do: string(rest, ["\\" | acc], n)
  defp string("\\n" <> rest, acc, n), do: string(rest, ["\n" | acc], n)
  defp string("\\t" <> rest, acc, n), do: string(rest, ["\t" | acc], n)
  defp string("\\r" <> rest, acc, n), do: string(rest, ["\r" | acc], n)
  defp string("\\b" <> rest, acc, n), do: string(rest, ["\b" | acc], n)
  defp string("\\f" <> rest, acc, n), do: string(rest, ["\f" | acc], n)

  defp string("\\u" <> <<hex::binary-4, rest::binary>>, acc, n),
    do: string(rest, [<<String.to_integer(hex, 16)::utf8>> | acc], n)

  defp string("\\" <> _, _acc, n), do: raise(ArgumentError, "rows.edn line #{n}: unknown escape")
  defp string("", _acc, n), do: raise(ArgumentError, "rows.edn line #{n}: unterminated string")

  defp string(text, acc, n) do
    # Copy up to the next quote or backslash in one piece.
    case :binary.match(text, ["\"", "\\"]) do
      {at, _} ->
        rest = binary_part(text, at, byte_size(text) - at)
        string(rest, [binary_part(text, 0, at) | acc], n)

      :nomatch -> string("", acc, n)
    end
  end
end
