# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.AccountManagement do
  @moduledoc """
  The second proof that it is the user, before a Matrix client may do the
  few things that could lock them out or let someone else in: replacing
  their cross-signing keys, and signing a device out.

  With OAuth, Matrix leaves this to the account's own page (MSC4191,
  MSC4312): the server answers the client with where to go, and the user
  says yes there. sukhi's page is its settings (`/settings/matrix`), where
  the user proves it is them the same way as for any other change of
  their account (`SukhiFedi.Web.Auth.SecurityController.reauth_ok/2`).
  There is one sukhi account, so there is one proof: Matrix has no secret
  of its own.

    * Replacing cross-signing keys: the user approves it in settings, and
      the approval is good for one replacement, for 10 minutes.
    * Signing a device out: the user does it in settings themselves; a
      client that asks is sent there.

  This module is the one place that says how long an approval lasts, what
  the page's address is, and what a client is told.
  """

  alias SukhiFedi.Matrix
  alias SukhiFedi.Matrix.Store.Approvals

  @window_ms 600_000

  @reset "org.matrix.cross_signing_reset"
  @actions [
    @reset,
    "org.matrix.devices_list",
    "org.matrix.device_view",
    "org.matrix.device_delete",
    "org.matrix.sessions_list",
    "org.matrix.session_view",
    "org.matrix.session_end"
  ]

  @doc "How long an approval to replace cross-signing keys is good for, in ms."
  @spec window_ms() :: pos_integer()
  def window_ms, do: @window_ms

  @doc "The actions the account page takes (`account_management_actions_supported`)."
  @spec actions() :: [String.t()]
  def actions, do: @actions

  @doc "The account page (`account_management_uri`)."
  @spec page() :: String.t()
  def page, do: Matrix.client_base_url() <> "/settings/matrix"

  @doc "The account page, opened at `action` (with `device_id` where it names one)."
  @spec page(String.t(), map()) :: String.t()
  def page(action, params \\ %{}) do
    page() <> "?" <> URI.encode_query(Map.put(params, "action", action))
  end

  # ── replacing cross-signing keys ────────────────────────────────────────

  @doc "The user said yes, in settings, to replacing their cross-signing keys. Until when (ms)."
  @spec approve_reset(String.t(), integer()) :: integer()
  def approve_reset(user_id, now_ms \\ now_ms()) do
    until = now_ms + @window_ms
    :ok = Approvals.put(user_id, until)
    until
  end

  @doc "Until when the user's yes to replacing their cross-signing keys is good, or nil."
  @spec reset_until(String.t(), integer()) :: integer() | nil
  def reset_until(user_id, now_ms \\ now_ms()) do
    case Approvals.until_ms(user_id) do
      until when is_integer(until) and until > now_ms -> until
      _ -> nil
    end
  end

  @doc "Use the user's yes to replace their cross-signing keys: once, and in time."
  @spec take_reset(String.t(), integer()) :: :ok | :none
  def take_reset(user_id, now_ms \\ now_ms()), do: Approvals.take(user_id, now_ms)

  @doc "What a client is told when replacing cross-signing keys needs the user's yes first."
  @spec reset_needed() :: {401, map()}
  def reset_needed do
    go_to(@reset, %{}, "Approve replacing your cross-signing keys in your account settings, then try again")
  end

  # ── signing devices out ─────────────────────────────────────────────────

  @doc "What a client is told when it asks to sign a device out: do it in settings."
  @spec delete_device_needed(String.t()) :: {401, map()}
  def delete_device_needed(device_id) do
    go_to("org.matrix.device_delete", %{"device_id" => device_id}, "Sign the device out in your account settings")
  end

  @doc "What a client is told when it asks to sign several devices out: do it in settings."
  @spec delete_devices_needed() :: {401, map()}
  def delete_devices_needed do
    go_to("org.matrix.devices_list", %{}, "Sign the devices out in your account settings")
  end

  # The spec's user-interactive authentication, with the one stage that
  # OAuth leaves (`m.oauth`, and its older name); the session is a token
  # the client sends back, and nothing here is kept for it: a retry is
  # checked anew.
  defp go_to(action, params, message) do
    url = page(action, params)

    {401,
     %{
       "session" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false),
       "flows" => [%{"stages" => ["m.oauth"]}, %{"stages" => [@reset]}],
       "params" => %{"m.oauth" => %{"url" => url}, @reset => %{"url" => url}},
       "msg" => message
     }}
  end

  defp now_ms, do: System.system_time(:millisecond)
end
