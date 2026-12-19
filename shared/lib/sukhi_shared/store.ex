# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiShared.Store do
  @moduledoc """
  What the delivery node asks of the store (hosigraph). The store has one
  entry, the gateway: it implements this over its views, and the delivery
  node calls it in the same BEAM (the combined release names the module:
  `config :sukhi_delivery, :store, Mod`). The delivery node holds no schema
  of the store and no repo for it.

  Ids are UUID text: an account's is its PostgreSQL `accounts.id`, a follow's
  and a pull log entry's are their records' (UUIDv7, so a later entry has a
  larger id).
  """

  @type id :: String.t()

  @typedoc "An accepted follow of a local or remote account."
  @type follower :: %{follow_id: id(), account_id: id(), actor_uri: String.t()}

  @typedoc "An entry of an account's pull log."
  @type pull_entry :: %{
          id: id(),
          account_id: id(),
          seq: pos_integer(),
          activity_id: String.t(),
          body: map()
        }

  ## Follows

  @doc "The accepted followers of these accounts."
  @callback followers(account_ids :: [id()]) :: [follower()]

  @doc "The accounts this actor follows or asked to follow (accepted or pending)."
  @callback following(actor_uri :: String.t()) :: [id()]

  @doc "Take these follows away (they are no longer true at the other server)."
  @callback forget_follows(follow_ids :: [id()]) :: :ok

  ## Closing an account

  @doc """
  Erase what a closed account of this server made, history and files too; its name record stays
  as a tombstone. Called once the account's `Delete` is queued for every inbox, since the inboxes
  are read from what this erases. Cannot be undone. Safe to run again.
  """
  @callback erase_account(account_id :: id()) :: :ok | {:error, term()}

  ## Relays, emoji, push

  @doc "The inboxes of the relays that accepted us."
  @callback relay_inboxes() :: [String.t()]

  @doc "This server's emoji of this shortcode, or nil."
  @callback local_emoji(shortcode :: String.t()) ::
              %{url: String.t(), static_url: String.t() | nil} | nil

  @doc "Forget a push subscription its service revoked."
  @callback forget_push_subscription(id()) :: :ok

  ## The pull log (what a puller reads; written by the delivery node, served by the gateway)

  @doc """
  Append a signed activity body to an account's log, numbered by the account's
  next seq. Idempotent on `activity_id`: `{:existing, numbers}` of the entry already there.
  """
  @callback pull_append(account_id :: id(), activity_id :: String.t(), body :: map()) ::
              {:appended | :existing, %{id: id(), seq: pos_integer()}}

  @doc "Take an activity out of the log. Its seq stays used. Returns how many went."
  @callback pull_retract(activity_id :: String.t()) :: non_neg_integer()

  @doc """
  Drop entries older than `keep_days` or past the newest `keep_per_actor` of
  an account, and remember per account how far that reached. Returns how many went.
  """
  @callback pull_prune(
              now :: DateTime.t(),
              keep_days :: pos_integer(),
              keep_per_actor :: pos_integer()
            ) ::
              non_neg_integer()

  @doc "Every entry after the entry `after_id` (nil: from the start), oldest first."
  @callback pull_after(after_id :: id() | nil) :: [pull_entry()]

  @doc "Per account with entries after `after_id`: its newest seq and the newest entry's id."
  @callback pull_heads_after(after_id :: id() | nil) ::
              [%{account_id: id(), seq: pos_integer(), max_id: id()}]
end
