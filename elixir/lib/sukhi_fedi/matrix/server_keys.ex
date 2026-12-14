# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.ServerKeys do
  @moduledoc """
  The one door to the ed25519 keys this server signs Matrix with.

  Nothing else makes, reads or signs with them. The first call makes the
  current key (the `slot` column is unique, so nodes racing to make it end
  with one), then the keys are held in `:persistent_term`: the key document
  is read by every server that talks to us, and the signing key will sign
  every event we send, so the table is read once per node, not per request.

  Keys are never deleted: one that is retired stays as an old key, because
  events signed with it are still checked against it. (Retiring is not built
  yet; when it is, it goes here and calls `forget/0`.)

  `document/3` is the pure part, the `GET /_matrix/key/v2/server` body:
  https://spec.matrix.org/v1.16/server-server-api/#get_matrixkeyv2server
  Its shape follows `Polyjuice.Server.Plug.Key` (polyjuice_server a6b2b88,
  Apache-2.0, © 2021 Hubert Chathi), written again here against our store.
  """

  import Ecto.Query, only: [from: 2]

  alias Polyjuice.Util.Ed25519.SigningKey
  alias SukhiFedi.AccountRepo
  alias SukhiFedi.Schema.MatrixServerKey

  @cache {__MODULE__, :keys}

  # How long another server may keep our key document before asking again:
  # a day, as Synapse does. The spec allows up to seven; shorter means a
  # retired key stops being trusted sooner.
  @valid_for_ms 24 * 60 * 60 * 1000

  @key_alphabet ~c"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"

  @typedoc "What the endpoints need: the key we sign with, and the retired ones."
  @type keys :: %{current: MatrixServerKey.t(), old: [MatrixServerKey.t()]}

  @doc "The key we sign with, as polyjuice_util takes it. Made on first use."
  @spec signing_key() :: SigningKey.t()
  def signing_key, do: to_signing_key(keys().current)

  @doc "The signed key document for `GET /_matrix/key/v2/server`."
  @spec document() :: map()
  def document do
    document(SukhiFedi.Matrix.server_name(), keys(), System.system_time(:millisecond))
  end

  @doc """
  The key document for `server_name`, signed with the current key, valid for
  a day from `now_ms`. Pure: the keys come in, nothing is read.
  """
  @spec document(String.t(), keys(), integer()) :: map()
  def document(server_name, %{current: current, old: old}, now_ms)
      when is_binary(server_name) and is_integer(now_ms) do
    body = %{
      "server_name" => server_name,
      "valid_until_ts" => now_ms + @valid_for_ms,
      "verify_keys" => %{current.key_id => %{"key" => current.public_key}},
      "old_verify_keys" =>
        Map.new(old, fn key ->
          {key.key_id,
           %{"key" => key.public_key, "expired_ts" => DateTime.to_unix(key.expired_at, :millisecond)}}
        end)
    }

    {:ok, signed} = Polyjuice.Util.JSON.sign(body, server_name, to_signing_key(current))
    signed
  end

  @doc """
  A fresh key row (not stored): a random seed, its public half, and a key id
  `ed25519:<6 letters>` (the spec allows `[a-zA-Z0-9_]` after the colon).
  """
  @spec new_key() :: MatrixServerKey.t()
  def new_key do
    {public, seed} = :crypto.generate_key(:eddsa, :ed25519)

    %MatrixServerKey{
      key_id: "ed25519:" <> random_version(6),
      signing_seed: seed,
      public_key: Base.encode64(public, padding: false)
    }
  end

  @doc "Drop the cached keys, so the next call reads the table again."
  @spec forget() :: :ok
  def forget do
    _ = :persistent_term.erase(@cache)
    :ok
  end

  @spec keys() :: keys()
  defp keys do
    case :persistent_term.get(@cache, nil) do
      nil ->
        keys = load()
        :persistent_term.put(@cache, keys)
        keys

      keys ->
        keys
    end
  end

  defp load do
    current = current_row() || make_current()
    old = AccountRepo.all(from(k in MatrixServerKey, where: is_nil(k.slot), order_by: k.created_at))
    %{current: current, old: old}
  end

  defp current_row, do: AccountRepo.get_by(MatrixServerKey, slot: "current")

  # Two nodes may get here at once; the unique slot keeps one row, and both
  # read back the one that won.
  defp make_current do
    {:ok, _} =
      AccountRepo.insert(%{new_key() | slot: "current"},
        on_conflict: :nothing,
        conflict_target: :slot
      )

    %MatrixServerKey{} = current_row()
  end

  defp to_signing_key(%MatrixServerKey{key_id: "ed25519:" <> version, signing_seed: seed})
       when byte_size(seed) == 32,
       do: SigningKey.from_base64(Base.encode64(seed, padding: false), version)

  defp random_version(n) do
    for <<b <- :crypto.strong_rand_bytes(n)>>, into: "" do
      <<Enum.at(@key_alphabet, rem(b, length(@key_alphabet)))>>
    end
  end
end
