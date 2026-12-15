# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Pdu do
  @moduledoc """
  Sealing an event this server makes: its content hash, its signature, its
  event ID. Pure — the key and the server name come in.

  https://spec.matrix.org/v1.16/server-server-api/#signing-events
  https://spec.matrix.org/v1.16/rooms/v11/#event-ids

  In order:

    1. the content hash: sha256 of the event's canonical JSON, without
       `signatures`, `unsigned` and `hashes`, in `hashes.sha256`;
    2. the signature: of the event redacted under its room version (which
       keeps `hashes`), in `signatures.<server>`;
    3. the event ID: `$` and the URL-safe base64 of the reference hash, the
       sha256 of the redacted event without `signatures` and `unsigned`.

  From room version 3 on the event ID is not part of the event that is sent:
  it is worked out from it. Inside sukhi an event carries its ID as
  `event_id` (the rules read it there); `wire/1` takes it off for sending.
  The hashing, redaction and canonical JSON are polyjuice_util's.
  """

  alias Polyjuice.Util.JSON
  alias Polyjuice.Util.RoomVersion

  @typedoc "An event as a map of its JSON."
  @type event :: map()

  @doc """
  Hash, sign and name `event` (without `hashes`, `signatures` or
  `event_id`), made by `server_name` under room `version`.
  """
  @spec seal(String.t(), event(), String.t(), Polyjuice.Util.SigningKey.t()) ::
          {:ok, event()} | :error
  def seal(version, event, server_name, key) when is_binary(version) and is_map(event) do
    event = Map.drop(event, ["event_id", "hashes", "signatures", "unsigned"])

    with {:ok, hash} <- RoomVersion.compute_content_hash(version, event),
         hashed = Map.put(event, "hashes", %{"sha256" => Base.encode64(hash, padding: false)}),
         {:ok, redacted} <- RoomVersion.redact(version, hashed),
         {:ok, %{"signatures" => signatures}} <- JSON.sign(redacted, server_name, key),
         signed = Map.put(hashed, "signatures", signatures),
         {:ok, id} <- event_id(version, signed) do
      {:ok, Map.put(signed, "event_id", id)}
    end
  end

  @doc "The event ID of `event`, from its reference hash."
  @spec event_id(String.t(), event()) :: {:ok, String.t()} | :error
  def event_id(version, event) do
    with {:ok, hash} <- RoomVersion.compute_reference_hash(version, wire(event)) do
      {:ok, "$" <> Base.url_encode64(hash, padding: false)}
    end
  end

  @doc """
  The room ID a create event makes. From room version 12 the room is named
  by its create event; before, the create event carries the ID it was given.
  """
  @spec room_id(String.t(), event()) :: String.t()
  def room_id("12", %{"event_id" => "$" <> hash}), do: "!" <> hash
  def room_id(_version, %{"room_id" => room_id}), do: room_id

  @doc "The event as it is sent to another server: without its `event_id`."
  @spec wire(event()) :: event()
  def wire(event), do: Map.delete(event, "event_id")
end
