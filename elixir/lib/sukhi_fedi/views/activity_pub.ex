# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.ActivityPub do
  @moduledoc """
  The shared `ap/` attributes the core records use. A rule here holds for every record that has
  the attribute, whichever view wrote it.

  `ap/actor`, `ap/object`, `ap/content` and the note's own words below (`ap/name` to
  `ap/quote-authorization`) are ActivityStreams names that the hosigraph plan's table
  (section 2.4) does not list yet.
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
    "user-domain-block",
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
    "tombstone",
    "matrix-room",
    "matrix-event",
    "matrix-state",
    "matrix-account-data",
    "matrix-device-keys",
    "matrix-one-time-key",
    "matrix-fallback-key",
    "matrix-cross-signing-key",
    "matrix-key-signature",
    "matrix-to-device",
    "matrix-receipt",
    "matrix-device",
    "matrix-alias",
    "matrix-public-room",
    "matrix-approval"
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
  # what a note says of itself, in ActivityStreams' words: its title (`name`), its content
  # warning (`summary`), whether it is `sensitive`, the note it answers (`inReplyTo`), its
  # thread (`context`), the group it was posted to (`audience`, FEP-1b12), and the note it
  # quotes with the stamp that allows it (FEP-044f `quote`, `quoteAuthorization`). The URIs
  # are kept as they came, so they can point at notes this server has not seen.
  attribute(:name, :string)
  attribute(:summary, :string)
  attribute(:sensitive, :boolean)
  attribute(:in_reply_to, :string)
  attribute(:context, :string)
  attribute(:audience, :string)
  attribute(:quote, :string)
  attribute(:quote_authorization, :string)
end
