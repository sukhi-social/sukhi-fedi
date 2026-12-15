# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Store.Hosi do
  @moduledoc """
  What `SukhiFedi.Repo` hands to `Ecto.Adapters.Hosi` (docs/STORE.md).

  `ecto_hosi` derives the hosigraph schema from its views (`SukhiFedi.Views.*`),
  so it needs the list of them: `schemas/0`. The `SukhiFedi.Schema.*` modules
  named in `@postgres` are `SukhiFedi.AccountRepo`'s tables, and
  `SukhiFedi.Repo` refuses a query for one.
  """

  @postgres Enum.map(
              ~w(Account AccountDeletion AdminAudit EmailCode InviteCode InviteCodeUse JoinApplication
                 OauthAccessToken OauthApp OauthAuthorizationCode OutboxEvent Session
                 WebauthnChallenge WebauthnCredential
                 Announcement DeliveryReceipt MaintenanceRun MetricSample PeerCapability
                 PullCursor PullHost PullPeer PullPeerStat PullPending PullStat),
              &Module.concat(SukhiFedi.Schema, &1)
            )

  @doc "The schemas whose tables are in PostgreSQL."
  @spec postgres() :: [module()]
  def postgres, do: @postgres

  @doc "The views the store holds."
  @spec schemas() :: [module()]
  def schemas do
    [
      SukhiFedi.Views.Actor,
      SukhiFedi.Views.Profile,
      SukhiFedi.Views.Note,
      SukhiFedi.Views.Media,
      SukhiFedi.Views.Poll,
      SukhiFedi.Views.PollOption,
      SukhiFedi.Views.PreviewCard,
      SukhiFedi.Views.Bookmark,
      SukhiFedi.Views.Pin,
      SukhiFedi.Views.Block,
      SukhiFedi.Views.Mute,
      SukhiFedi.Views.UserDomainBlock,
      SukhiFedi.Views.AccountNote,
      SukhiFedi.Views.List,
      SukhiFedi.Views.ListMember,
      SukhiFedi.Views.Draft,
      SukhiFedi.Views.Scheduled,
      SukhiFedi.Views.Marker,
      SukhiFedi.Views.Notification,
      SukhiFedi.Views.PushSubscription,
      SukhiFedi.Views.PollVote,
      SukhiFedi.Views.FollowRequest,
      SukhiFedi.Views.FollowInvite,
      SukhiFedi.Views.GroupMembership,
      SukhiFedi.Views.ConversationParticipant,
      SukhiFedi.Views.AnnouncementDismissal,
      SukhiFedi.Views.QuoteAuthorization,
      SukhiFedi.Views.CleanupEntry,
      SukhiFedi.Views.PullEntry,
      SukhiFedi.Views.PullHead,
      SukhiFedi.Views.Deco,
      SukhiFedi.Views.DecoNote,
      SukhiFedi.Views.DecoFollower,
      SukhiFedi.Views.DecoPref,
      SukhiFedi.Views.Report,
      SukhiFedi.Views.Feedback,
      SukhiFedi.Views.InboundEvent,
      SukhiFedi.Views.OutboundEvent,
      SukhiFedi.Views.Tombstone,
      SukhiFedi.Views.Boost,
      SukhiFedi.Views.Reaction,
      SukhiFedi.Views.Follow,
      SukhiFedi.Views.Server,
      SukhiFedi.Views.Nodeinfo,
      SukhiFedi.Views.Relay,
      SukhiFedi.Views.Emoji,
      SukhiFedi.Views.MatrixRoom,
      SukhiFedi.Views.MatrixEvent,
      SukhiFedi.Views.MatrixState,
      SukhiFedi.Views.MatrixAccountData,
      SukhiFedi.Views.MatrixDeviceKeys,
      SukhiFedi.Views.MatrixOneTimeKey,
      SukhiFedi.Views.MatrixFallbackKey,
      SukhiFedi.Views.MatrixCrossSigningKey,
      SukhiFedi.Views.MatrixKeySignature,
      SukhiFedi.Views.MatrixToDevice,
      SukhiFedi.Views.MatrixReceipt,
      SukhiFedi.Views.MatrixDevice,
      SukhiFedi.Views.MatrixAlias,
      SukhiFedi.Views.MatrixPublicRoom,
      SukhiFedi.Views.MatrixApproval
    ]
  end

  @doc """
  Remove every row of every schema, really (`Repo.erase/1`). For tests: the
  hosi store has no sandbox, so each test starts from an empty database.
  """
  @spec wipe!() :: :ok
  def wipe! do
    import Ecto.Query, only: [from: 2]

    for schema <- schemas(),
        ids = SukhiFedi.Repo.all(from(s in schema, select: s.id)),
        ids != [] do
      SukhiFedi.Repo.erase([[:ids, ids]])
    end

    :ok
  end
end
