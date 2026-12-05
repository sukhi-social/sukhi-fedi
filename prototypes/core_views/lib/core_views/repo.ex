# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule CoreViews.Repo do
  use Ecto.Repo, otp_app: :core_views, adapter: Ecto.Adapters.Hosi

  def views do
    [
      CoreViews.Actor,
      CoreViews.Profile,
      CoreViews.Note,
      CoreViews.Media,
      CoreViews.Poll,
      CoreViews.PollOption,
      CoreViews.PreviewCard,
      CoreViews.Bookmark,
      CoreViews.Pin,
      CoreViews.Block,
      CoreViews.Mute,
      CoreViews.AccountNote,
      CoreViews.List,
      CoreViews.ListMember,
      CoreViews.Draft,
      CoreViews.Scheduled,
      CoreViews.Marker,
      CoreViews.Notification,
      CoreViews.PushSubscription,
      CoreViews.PollVote,
      CoreViews.FollowRequest,
      CoreViews.FollowInvite,
      CoreViews.GroupMembership,
      CoreViews.ConversationParticipant,
      CoreViews.AnnouncementDismissal,
      CoreViews.QuoteAuthorization,
      CoreViews.CleanupEntry,
      CoreViews.PullEntry,
      CoreViews.PullHead,
      CoreViews.Deco,
      CoreViews.DecoNote,
      CoreViews.DecoFollower,
      CoreViews.DecoPref,
      CoreViews.Report,
      CoreViews.Feedback,
      CoreViews.InboundEvent,
      CoreViews.OutboundEvent,
      CoreViews.Tombstone,
      CoreViews.Boost,
      CoreViews.Reaction,
      CoreViews.Follow,
      CoreViews.Server,
      CoreViews.Nodeinfo,
      CoreViews.Relay,
      CoreViews.Emoji
    ]
  end
end
