# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.StatusHydration do
  @moduledoc """
  Render notes into Mastodon Status JSON with the per-note context that
  has to be batch-fetched from the gateway: the Sukhi reaction chips
  (`reactions_for_notes`), the interaction counts (`counts_for_notes`)
  and the viewer's own favourite / boost / bookmark flags
  (`viewer_flags_many`).

  Every status-returning endpoint should render through here. The view
  itself only shows this context when it's handed in via the render
  context, so any path that calls `MastodonStatus.render/1` bare drops
  it silently — which is how the note page and profile once lost their
  reaction chips, and how the timeline showed every post as
  un-favourited and un-bookmarked even right after you'd favourited it.
  Funnelling the hydration here keeps the timeline, the profile, the
  note page and its thread in step instead of each capability
  re-deriving (and drifting on) the context.
  """

  alias SukhiApi.GatewayRpc
  alias SukhiApi.Views.MastodonStatus

  # 平らに並べる面（友デコ）が返信へ添える、親の一行。natadeco の
  # 話す板と同じ `SukhiFedi.Notes.Parents` から来る ── スレッドを
  # 組まない画面で、誰に向けた言葉かだけを一段ぶん見せるため。
  # Mastodon の spec には無い鍵なので、他のクライアントは素通りする。

  @doc "Render one note (or nil) with reaction chips from `viewer`'s view."
  @spec one(map() | nil, map() | nil) :: map() | nil
  def one(nil, _viewer), do: nil
  def one(note, viewer), do: [note] |> many(viewer) |> hd()

  @doc "Render a list of notes with reaction chips from `viewer`'s view."
  @spec many([map()], map() | nil) :: [map()]
  def many([], _viewer), do: []

  def many(notes, viewer) when is_list(notes) do
    # Key off `context_key` so a boost wrapper's context (counts, the viewer's
    # flags, reactions) is fetched for the boosted note (its real id), not the
    # synthesized wrapper id.
    note_ids = Enum.map(notes, &MastodonStatus.context_key/1)
    viewer_id = viewer && viewer.id

    counts =
      case GatewayRpc.run(SukhiFedi.Notes, :counts_for_notes, [note_ids]) do
        {:ok, m} when is_map(m) -> m
        _ -> %{}
      end

    viewer_flags =
      case GatewayRpc.run(SukhiFedi.Notes, :viewer_flags_many, [viewer_id, note_ids]) do
        {:ok, m} when is_map(m) -> m
        _ -> %{}
      end

    reactions =
      case GatewayRpc.run(SukhiFedi.Notes, :reactions_for_notes, [note_ids, viewer_id]) do
        {:ok, m} when is_map(m) -> m
        _ -> %{}
      end

    cards =
      case GatewayRpc.run(SukhiFedi.PreviewCards, :for_notes, [note_ids]) do
        {:ok, m} when is_map(m) -> m
        _ -> %{}
      end

    parents =
      case GatewayRpc.run(SukhiFedi.Notes, :parents_for_notes, [note_ids]) do
        {:ok, m} when is_map(m) -> m
        _ -> %{}
      end

    deliveries = deliveries(notes, viewer_id)

    notes
    |> with_group_accounts()
    |> MastodonStatus.render_list(counts, viewer_flags, reactions, cards, parents, deliveries)
  end

  # Resolve every post's audience in one actor query, including the note
  # inside a boost shell. Views stay pure; this is the one hydration point.
  # No post names a group → no call at all (most lists).
  defp with_group_accounts(notes) do
    uris =
      notes
      |> Enum.flat_map(fn n -> [Map.get(n, :audience), audience_of_boost(n)] end)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    with [_ | _] <- uris,
         {:ok, groups} when is_map(groups) <- GatewayRpc.run(SukhiFedi.Accounts, :map_by_actor_uris, [uris]) do
      Enum.map(notes, &put_group_account(&1, groups))
    else
      _ -> notes
    end
  end

  defp audience_of_boost(%{note: inner}) when is_map(inner), do: Map.get(inner, :audience)
  defp audience_of_boost(_), do: nil

  defp put_group_account(%{note: inner} = boost, groups) when is_map(inner) do
    Map.put(boost, :note, put_group_account(inner, groups))
  end

  defp put_group_account(note, groups) do
    case groups[Map.get(note, :audience)] do
      nil -> note
      group -> Map.put(note, :group_account, group)
    end
  end

  # Delivery state is the author's to see, so only the viewer's own notes
  # are asked about; a feed of other people's posts costs no call at all.
  defp deliveries(_notes, nil), do: %{}

  defp deliveries(notes, viewer_id) do
    own_ids =
      for %{account_id: ^viewer_id} = n <- notes, not Map.get(n, :__boost__, false), do: n.id

    if own_ids == [] do
      %{}
    else
      case GatewayRpc.run(SukhiFedi.DeliveryStatus, :for_own_notes, [viewer_id, own_ids]) do
        {:ok, m} when is_map(m) -> m
        _ -> %{}
      end
    end
  end
end
