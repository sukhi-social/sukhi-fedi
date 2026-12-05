# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.ActivityPub do
  @moduledoc """
  The shared `ap/` attributes the core records use. A rule here holds for every record that has
  the attribute, whichever view wrote it.

  `ap/actor`, `ap/object` and `ap/content` are ActivityStreams names that the hosigraph plan's
  table (section 2.4) does not list yet.
  """
  use Ecto.Hosi.Vocabulary, prefix: "ap"

  @types [
    "actor",
    "profile",
    "note",
    "announce",
    "like",
    "follow",
    "server",
    "nodeinfo",
    "relay",
    "emoji",
    "media",
    "poll",
    "poll-option",
    "preview-card",
    "bookmark",
    "pin",
    "block",
    "mute",
    "account-note",
    "list",
    "list-member",
    "draft",
    "scheduled",
    "marker",
    "notification",
    "push-subscription",
    "poll-vote",
    "follow-request",
    "follow-invite",
    "group-membership",
    "conversation-participant",
    "announcement-dismissal",
    "quote-authorization",
    "cleanup-entry",
    "pull-entry",
    "pull-head",
    "deco",
    "deco-note",
    "deco-follower",
    "deco-pref",
    "report",
    "feedback",
    "inbound-event",
    "outbound-event",
    "tombstone"
  ]

  attribute(:type, :keyword, values: @types, record_type: true)
  attribute(:former_type, :keyword, values: @types -- ["tombstone"])
  attribute(:uri, :string, unique: true, final: true)
  # who made it: an actor's name record (`SukhiFedi.Views.Actor`), whose id is its PostgreSQL account's
  attribute(:attributed_to, :ref, on_delete: :keep, final: true)
  attribute(:actor, :ref, on_delete: :keep, final: true)
  # what an activity is about: it goes when that goes
  attribute(:object, :ref, on_delete: :cascade, final: true)
  attribute(:content, :string)
  # an actor's name: AS `preferredUsername`
  attribute(:preferred_username, :string, final: true)
  attribute(:tag, :string, many: true)
  attribute(:attachment, :ref, many: true, on_delete: :nilify)
  # when the record was stored here: the time in its id. What the timelines sort by.
  attribute(:registered_at, :utc_datetime)
  # when its server says it was published. Shown, never sorted by.
  attribute(:published, :utc_datetime)
  attribute(:deleted, :utc_datetime_usec)
end
