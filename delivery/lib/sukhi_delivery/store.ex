# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiDelivery.Store do
  @moduledoc """
  The store, as the delivery node asks it: `SukhiShared.Store`, answered by
  the gateway in the same BEAM. The release names the module
  (`config :sukhi_delivery, :store, Mod`); a delivery node on its own has no
  store, and does not start (`check!/0`).
  """

  @behaviour SukhiShared.Store

  @doc "Refuse to start without a store to ask."
  def check! do
    case Application.get_env(:sukhi_delivery, :store) do
      nil ->
        raise "no store: the delivery node runs inside the combined release, " <>
                "which sets `config :sukhi_delivery, :store`"

      mod ->
        Code.ensure_loaded!(mod)
        :ok
    end
  end

  defp impl, do: Application.fetch_env!(:sukhi_delivery, :store)

  @impl true
  def followers(account_ids), do: impl().followers(account_ids)
  @impl true
  def following(actor_uri), do: impl().following(actor_uri)
  @impl true
  def forget_follows(follow_ids), do: impl().forget_follows(follow_ids)
  @impl true
  def erase_account(account_id), do: impl().erase_account(account_id)
  @impl true
  def relay_inboxes, do: impl().relay_inboxes()
  @impl true
  def local_emoji(shortcode), do: impl().local_emoji(shortcode)
  @impl true
  def forget_push_subscription(id), do: impl().forget_push_subscription(id)
  @impl true
  def pull_append(account_id, activity_id, body),
    do: impl().pull_append(account_id, activity_id, body)

  @impl true
  def pull_retract(activity_id), do: impl().pull_retract(activity_id)
  @impl true
  def pull_prune(now, keep_days, keep_per_actor),
    do: impl().pull_prune(now, keep_days, keep_per_actor)

  @impl true
  def pull_after(after_id), do: impl().pull_after(after_id)
  @impl true
  def pull_heads_after(after_id), do: impl().pull_heads_after(after_id)
end
