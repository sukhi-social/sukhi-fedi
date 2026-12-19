# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AP.Instructions.Route do
  @moduledoc """
  The one table of which handlers a `save` activity reaches, by its `type`.

  `AP.Instructions.execute/3` used to call every `maybe_*` handler on every
  activity and let each one's function head decide whether it applied, so
  "what does an inbound `Accept` do?" was answered by reading sixteen heads.
  Here it is one row: an `Accept` reaches the relay table, our Follow, our
  Join and our QuoteRequest — in that order, the order `execute` always ran
  them in. Each handler still checks its own details (an `Accept` whose
  object is not a Follow leaves `:follow_accept` a no-op); the table only
  names who looks.

  The keys are also the kinds `Fedi.Inbox` passes through as `save`, so the
  classifier and the dispatcher cannot drift apart: a kind is accepted only
  if it has a row, and a row with no handlers says so out loud.

  Pure: no DB, no config. `docs/CODE_STYLE.md` §2 (classify once, at the
  edge); `sara/fedi/inbox.sara` is the same shape written as a closed sum.
  """

  @typedoc "A handler that `AP.Instructions` runs for a `save` activity."
  @type step ::
          :dm
          | :relay_reply
          | :follow_accept
          | :join_reply
          | :mirror_create
          | :quote_accept
          | :quote_reject
          | :reaction
          | :notify_boost
          | :materialize_boost
          | :pin
          | :delete
          | :actor_delete
          | :mirror_update
          | :actor_update
          | :move
          | :undo
          | :relayed

  # The signer is the actor's own server: the inline body is the actor's word.
  @trusted %{
    # A letter (no Public, no `/followers`) goes to DMs; anything else is
    # mirrored. Each handler checks the audience; only one of them acts.
    "Create" => [:dm, :mirror_create],
    # A reblog notification comes from the booster's own server only; the
    # boost row rides both paths, a forwarded copy confirmed with the
    # booster's server first (`Boosts.materialize_boost/3`).
    "Announce" => [:notify_boost, :materialize_boost],
    "Like" => [:reaction],
    "EmojiReact" => [:reaction],
    # Every answer is offered to the relay table; it settles a row only
    # for an answer to the Follow we sent that relay (`Relays.settle/3`,
    # which also reads a relay that echoes only the Follow's id). FEP-044f:
    # the quoted author answers our outbound QuoteRequest the same way.
    "Accept" => [:relay_reply, :follow_accept, :join_reply, :quote_accept],
    "Reject" => [:relay_reply, :join_reply, :quote_reject],
    "Update" => [:mirror_update, :actor_update],
    # A note's Delete removes the mirror; an actor's own Delete (object = actor) closes its
    # account here once its server confirms it is gone (`ActorDelete`).
    "Delete" => [:delete, :actor_delete],
    "Add" => [:pin],
    "Remove" => [:pin],
    "Move" => [:move],
    "Undo" => [:undo],
    # Accepted (the sender gets its 2xx) but nothing acts on them yet. Kept
    # as rows so the gap is written down instead of implied.
    "Block" => [],
    "Flag" => []
  }

  @kinds @trusted |> Map.keys() |> Enum.sort()

  @doc "The activity types `Fedi.Inbox` classifies as `save`."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  Handlers for an activity whose signer is its actor's own server (or an
  `:internal` replay), in the order they run.
  """
  @spec trusted(term()) :: [step()]
  def trusted(kind) when is_binary(kind), do: Map.get(@trusted, kind, [])
  def trusted(_kind), do: []

  @doc """
  Handlers for a forwarded copy (the signer is not the actor's server).
  Only handlers that re-fetch from the origin run: a relayed boost is
  materialised once the booster's server serves the same Announce, with
  the note fetched back, and a
  subscribed relay's forward is mirrored by `Instructions.Relayed`, which
  decides for itself whether the signer is such a relay.
  """
  @spec forwarded(term()) :: [step()]
  def forwarded("Announce"), do: [:materialize_boost, :relayed]
  def forwarded(_kind), do: [:relayed]
end
