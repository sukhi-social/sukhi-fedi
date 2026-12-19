# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Keys do
  @moduledoc """
  What a key a client uploads for end-to-end encryption must be, before it
  is kept (`SukhiFedi.Matrix.Client.Keys` asks here, and nothing behind it
  asks again). Pure functions: no store.

  The server never reads anyone's messages; it keeps public keys and hands
  them out. What it checks is that a key says it belongs to whoever
  uploads it, and that a signature on it is a signature by the key it
  names, so one user's client cannot make another's devices look
  verified. Signatures are checked over the canonical JSON, as the spec
  says (Appendices, "Signing JSON"), by polyjuice_util.
  """

  alias Polyjuice.Util.Ed25519.VerifyKey
  alias Polyjuice.Util.JSON

  @usages ~w(master self_signing user_signing)

  @type error :: {:error, String.t()}

  @doc "The cross-signing key kinds, in the order they are checked."
  @spec usages() :: [String.t()]
  def usages, do: @usages

  @doc """
  Device keys a client uploads for its own device: they name that user and
  that device, list their algorithms, hold the device's ed25519 key, and
  are signed by it.
  """
  @spec device_keys(term(), String.t(), String.t()) :: :ok | error()
  def device_keys(%{} = keys, user_id, device_id) do
    ed25519 = get_in(keys, ["keys", "ed25519:" <> device_id])

    cond do
      keys["user_id"] != user_id -> {:error, "device_keys.user_id is not yours"}
      keys["device_id"] != device_id -> {:error, "device_keys.device_id is not this device"}
      not strings?(keys["algorithms"]) -> {:error, "device_keys.algorithms must be a list of strings"}
      not key_map?(keys["keys"]) -> {:error, "device_keys.keys must map key IDs to keys"}
      not is_binary(ed25519) -> {:error, "device_keys has no ed25519 key for this device"}
      not signed?(keys, user_id, ed25519, device_id) -> {:error, "device_keys is not signed by its own key"}
      true -> :ok
    end
  end

  def device_keys(_keys, _user_id, _device_id), do: {:error, "device_keys must be an object"}

  @doc """
  The device's ed25519 key from its device keys, or nil.
  """
  @spec device_ed25519(map(), String.t()) :: String.t() | nil
  def device_ed25519(keys, device_id) do
    case get_in(keys, ["keys", "ed25519:" <> device_id]) do
      key when is_binary(key) -> key
      _ -> nil
    end
  end

  @doc """
  A cross-signing key: it names the user and its usage, and holds exactly
  one ed25519 key, whose ID is the key itself. Gives that public key.
  """
  @spec cross_signing_key(term(), String.t(), String.t()) :: {:ok, String.t()} | error()
  def cross_signing_key(%{} = key, user_id, usage) when usage in @usages do
    with :ok <- check(key["user_id"] == user_id, "#{usage}_key.user_id is not yours"),
         :ok <- check(is_list(key["usage"]) and usage in key["usage"], "#{usage}_key.usage must include #{usage}") do
      case key["keys"] do
        %{} = keys when map_size(keys) == 1 ->
          case Enum.at(keys, 0) do
            {"ed25519:" <> pub, pub} when is_binary(pub) -> {:ok, pub}
            _ -> {:error, "#{usage}_key.keys must hold one ed25519 key, named by itself"}
          end

        _ ->
          {:error, "#{usage}_key.keys must hold one ed25519 key, named by itself"}
      end
    end
  end

  def cross_signing_key(_key, _user_id, usage), do: {:error, "#{usage}_key must be an object"}

  @doc "The public key of a kept cross-signing key."
  @spec public_key(map()) :: String.t() | nil
  def public_key(%{"keys" => %{} = keys}) do
    case Enum.at(keys, 0) do
      {"ed25519:" <> pub, pub} -> pub
      _ -> nil
    end
  end

  def public_key(_), do: nil

  @doc """
  Whether `object` carries a valid signature by `user_id`'s ed25519 key
  `public_key`, named `ed25519:<key_name>` (a device ID, or the public key
  itself for a cross-signing key). A key that is not one reads as false.
  """
  @spec signed?(map(), String.t(), String.t(), String.t()) :: boolean()
  def signed?(object, user_id, public_key, key_name) do
    case verify_key(public_key, key_name) do
      nil -> false
      key -> JSON.signed?(object, user_id, key)
    end
  end

  # polyjuice_util takes an unpadded base64 ed25519 key, 43 characters.
  defp verify_key(<<_::binary-size(43)>> = public_key, key_name) when is_binary(key_name) do
    case Base.decode64(public_key, padding: false) do
      {:ok, <<_::binary-size(32)>>} -> VerifyKey.from_base64(public_key, key_name)
      _ -> nil
    end
  end

  defp verify_key(_public_key, _key_name), do: nil

  @doc "Whether two signed objects are the same object, their signatures aside."
  @spec same?(map(), map()) :: boolean()
  def same?(a, b), do: unsigned(a) == unsigned(b)

  defp unsigned(object), do: Map.drop(object, ["signatures", "unsigned"])

  @doc """
  The signatures of `user_id` that `object` carries, as
  `{key_name => signature}` (key names without the `ed25519:`); other
  algorithms are left out.
  """
  @spec signatures_by(map(), String.t()) :: %{String.t() => String.t()}
  def signatures_by(object, user_id) do
    case get_in(object, ["signatures", user_id]) do
      %{} = sigs -> for {"ed25519:" <> name, sig} <- sigs, is_binary(sig), into: %{}, do: {name, sig}
      _ -> %{}
    end
  end

  @doc "`object` with one more signature by `user_id`'s key `key_name`."
  @spec add_signature(map(), String.t(), String.t(), String.t()) :: map()
  def add_signature(object, user_id, key_name, signature) do
    sigs = Map.get(object, "signatures") || %{}
    mine = Map.get(sigs, user_id) || %{}
    Map.put(object, "signatures", Map.put(sigs, user_id, Map.put(mine, "ed25519:" <> key_name, signature)))
  end

  @doc """
  A one-time or fallback key's ID: `"<algorithm>:<id>"`, both parts
  present. Gives the algorithm.
  """
  @spec algorithm(term()) :: {:ok, String.t()} | :error
  def algorithm(key_id) when is_binary(key_id) do
    case String.split(key_id, ":", parts: 2) do
      [algorithm, id] when algorithm != "" and id != "" -> {:ok, algorithm}
      _ -> :error
    end
  end

  def algorithm(_), do: :error

  defp key_map?(%{} = keys), do: Enum.all?(keys, fn {_, v} -> is_binary(v) end)
  defp key_map?(_), do: false

  defp strings?(list) when is_list(list), do: Enum.all?(list, &is_binary/1)
  defp strings?(_), do: false

  defp check(true, _message), do: :ok
  defp check(false, message), do: {:error, message}
end
