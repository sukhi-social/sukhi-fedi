# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.MatrixServer do
  @moduledoc """
  The one door to sukhi-matrix, the Matrix homeserver that takes our tokens
  and shares no database with us (its `docs/SUKHI_OIDC.md` says what each side
  serves). Open when `MATRIX_SERVER_URL` names it.

  Each server proves itself to the other with the one secret they share, the
  introspection client's (`SukhiFedi.OAuth.Introspection`): sukhi-matrix shows
  it when it asks us, and we show it here.

  A Matrix device is a sign-in here: a token granted for it. So the list of
  devices is ours, and signing one out is revoking its tokens. What is
  sukhi-matrix's is the names users gave their devices, their encryption keys,
  and the approval to replace those. It is told when a device is signed out
  (`signed_out/1`, `SukhiFedi.MatrixServer.DeviceGone`), so that it forgets the
  device's keys and others stop encrypting to it.

  The URL is the operator's own setting and may well be a private address, so it
  does not pass `UrlGuard`. Redirects are not followed: the secret goes there and
  nowhere else.
  """

  alias SukhiFedi.{Matrix, OAuth}
  alias SukhiFedi.Matrix.Client.Devices
  alias SukhiFedi.MatrixServer.DeviceGone
  alias SukhiFedi.Schema.Account

  require Logger

  @device "urn:matrix:client:device:"

  @type device :: %{String.t() => String.t() | integer()}

  @doc "Whether a homeserver is connected that we can ask."
  @spec connected?() :: boolean()
  def connected?, do: is_binary(url()) and OAuth.Introspection.configured?()

  # ── devices ─────────────────────────────────────────────────────────────

  @doc """
  The Matrix devices the account is signed in on, as Matrix shows them
  (`device_id`, `display_name`, `last_seen_ts`), by their app's name unless
  `names` (device ID to name) has another.
  """
  @spec devices(String.t(), %{String.t() => String.t()}) :: [device()]
  def devices(account_id, names \\ %{}) do
    account_id
    |> OAuth.scoped_sessions(@device)
    |> Devices.from_sessions("", Map.new(names, fn {id, name} -> {{"", id}, name} end))
  end

  @doc "Whether the account is signed in on this Matrix device."
  @spec signed_in?(String.t(), String.t()) :: boolean()
  def signed_in?(account_id, device_id), do: Enum.any?(devices(account_id), &(&1["device_id"] == device_id))

  @doc "Sign the device out: revoke its tokens. sukhi-matrix is then told (`signed_out/1`)."
  @spec sign_out(Account.t(), String.t()) :: :ok | {:error, :not_found}
  def sign_out(%Account{id: id}, device_id) do
    if signed_in?(id, device_id) do
      _ = OAuth.revoke_scoped(id, @device <> device_id)
      :ok
    else
      {:error, :not_found}
    end
  end

  @doc """
  These tokens (`{account_id, scopes}`) were revoked. For each Matrix device
  among them, a job tells sukhi-matrix, unless the device is still signed in
  when it runs. A job that cannot be queued does not undo the revoking: it is
  logged.
  """
  @spec signed_out([{String.t() | nil, String.t()}]) :: :ok
  def signed_out(tokens) do
    if connected?() do
      devices =
        for {account_id, scopes} <- tokens,
            account_id != nil,
            @device <> device_id <- String.split(scopes),
            device_id != "",
            uniq: true,
            do: {account_id, device_id}

      Enum.each(devices, fn {account_id, device_id} -> DeviceGone.enqueue(account_id, device_id) end)
    end

    :ok
  end

  # ── what sukhi-matrix keeps ─────────────────────────────────────────────

  @doc """
  What the account's settings show: its Matrix ID, its devices, and until when
  (ms) its cross-signing keys may be replaced. A homeserver that does not
  answer takes only its own part away (the names and the approval): a device
  can still be seen and signed out. `:not_found` when the name is not this
  account's there.
  """
  @spec state(Account.t()) :: {:ok, map()} | {:error, :not_found}
  def state(%Account{} = account) do
    case request(:get, account.username, "", params: [sub: account.id]) do
      {:ok, %{status: 200, body: %{"user_id" => user_id, "device_names" => %{} = names} = body}} ->
        {:ok, %{user_id: user_id, devices: devices(account.id, names), reset_until: body["reset_until"]}}

      {:ok, %{status: 404, body: %{"errcode" => "M_NOT_FOUND"}}} ->
        {:error, :not_found}

      other ->
        failed("describe a user", other)

        case Matrix.user_id(account.username) do
          nil -> {:error, :not_found}
          user_id -> {:ok, %{user_id: user_id, devices: devices(account.id), reset_until: nil}}
        end
    end
  end

  @doc """
  The user said yes, and proved it is them, to replacing their cross-signing
  keys. Until when (ms) it is good. `:no_matrix_account` for an account that has
  never used Matrix: it has no keys to replace.
  """
  @spec approve_reset(Account.t()) :: {:ok, integer()} | {:error, :no_matrix_account | :unavailable}
  def approve_reset(%Account{} = account) do
    case request(:post, account.username, "/cross_signing_reset", json: %{sub: account.id}) do
      {:ok, %{status: 200, body: %{"reset_until" => until}}} when is_integer(until) ->
        {:ok, until}

      {:ok, %{status: 404, body: %{"errcode" => "M_NOT_FOUND"}}} ->
        {:error, :no_matrix_account}

      other ->
        failed("approve new keys", other)
        {:error, :unavailable}
    end
  end

  @doc "Say that a device was signed out (`SukhiFedi.MatrixServer.DeviceGone`). Twice is fine."
  @spec device_gone(String.t(), String.t()) :: :ok | {:error, :unavailable}
  def device_gone(username, device_id) do
    case request(:delete, username, "/devices/" <> segment(device_id), []) do
      # 404: a name that cannot be a Matrix ID has no device there
      {:ok, %{status: status}} when status in [200, 404] ->
        :ok

      other ->
        failed("sign a device out", other)
        {:error, :unavailable}
    end
  end

  # The body and the names in the path stay out of the log.
  defp failed(what, {:ok, %{status: status}}), do: Logger.error("sukhi-matrix, asked to #{what}, answered #{status}")
  defp failed(what, {:error, reason}), do: Logger.error("sukhi-matrix, asked to #{what}: #{inspect(reason)}")

  defp request(method, username, path, options) do
    {id, secret} = Application.fetch_env!(:sukhi_fedi, :introspection_client)

    [
      method: method,
      url: url() <> "/_sukhi/v1/users/" <> segment(username) <> path,
      auth: {:basic, id <> ":" <> secret},
      retry: false,
      redirect: false,
      connect_options: [timeout: 2_000],
      receive_timeout: 3_000
    ]
    |> Keyword.merge(options)
    |> Keyword.merge(Application.get_env(:sukhi_fedi, :matrix_server_req_options, []))
    |> Req.request()
  end

  defp segment(text), do: URI.encode(text, &URI.char_unreserved?/1)

  defp url, do: Application.get_env(:sukhi_fedi, :matrix_server_url)
end
