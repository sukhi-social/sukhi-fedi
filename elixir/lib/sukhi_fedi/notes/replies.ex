# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Notes.Replies do
  @moduledoc """
  The public replies to a note, for FEP-7458's `replies` collection.

  A reply is any note pointing back at the parent through
  `in_reply_to_ap_id`. The caller passes every form the parent is known by
  and we match on all of them.

  Only public replies are listed — a collection a remote can read should
  never surface a follower-only or direct reply.
  """

  import Ecto.Query

  alias SukhiFedi.Repo
  alias SukhiFedi.Views.Note

  @spec public_reply_uris([String.t()]) :: [String.t()]
  def public_reply_uris(parent_ap_ids) when is_list(parent_ap_ids) do
    from(n in Note,
      where: n.in_reply_to_ap_id in ^parent_ap_ids and n.visibility == ^:public,
      order_by: [asc: n.id],
      # only what `shown_to_peers?/1` weighs, not the bodies
      select: %{ap_id: n.ap_id, visibility: n.visibility, local_only: n.local_only}
    )
    |> Repo.all()
    # a reply kept on this server is not listed to peers
    |> Enum.filter(&SukhiFedi.Visibility.shown_to_peers?/1)
    |> Enum.map(& &1.ap_id)
  end
end
