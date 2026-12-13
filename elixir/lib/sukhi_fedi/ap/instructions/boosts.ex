# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AP.Instructions.Boosts do
  @moduledoc """
  Inbound `Announce`: the reblog notification for a local note, the
  boost materialisation that puts a followed booster's pick on the home
  feed, and `Undo(Announce)`.
  """

  import Ecto.Query

  alias SukhiFedi.AP.Instructions.{Extract, Resolve, UndoMatch}
  alias SukhiFedi.AP.Published
  alias SukhiFedi.Federation.{ActivityFetcher, NoteFetcher}
  alias SukhiFedi.{Notifications, Repo}
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.{Boost, Follow, Note}

  @doc "Inbound `Announce` of a local note → reblog notification."
  def maybe_notify_announce(%{
        "type" => "Announce",
        "actor" => actor_uri,
        "object" => object_uri
      }) do
    with %Note{id: note_id, account_id: recipient_id} <- Resolve.resolve_target_note(object_uri),
         {:ok, %Account{id: from_id}} <- Resolve.resolve_or_ingest_actor(actor_uri) do
      Notifications.create(%{
        account_id: recipient_id,
        from_account_id: from_id,
        note_id: note_id,
        kind: "reblog"
      })
    end

    :ok
  end

  def maybe_notify_announce(_), do: :ok

  @doc """
  Inbound `Announce` → materialise a `boosts` row so the home feed
  surfaces it as a reblog (the boost wrapper join in `Timelines`). We do
  this only when a local user actually follows the booster: a boost is
  how an un-followed author's post reaches the timeline, but a relay can
  forward Announces from anyone, and fetching every boosted note would be
  a fetch storm for rows nobody would ever see. When the booster is
  followed and we don't have the boosted note yet, fetch it (which also
  mirrors its media) so the join has something to render.

  `authority` says whether the booster is known to have sent this
  `Announce`:

    * `:proven` — it came from the booster's own server (the HTTP signer
      shares the actor's host) or carried the booster's own FEP-8b32
      proof;
    * `:unproven` — a forwarded copy, or one read back out of the archive.
      Anyone can write "Alice boosted this", or "this group announced
      it", so before anything is written the `Announce` is fetched from
      the booster's server by its own id and must say the same thing
      (`confirmed_by?/2`). The check runs only for followed boosters,
      after the cheap gates, so it costs one GET per boost someone here
      would see.

  With `keep_existing: true` (the archive's replay) a boost row already
  there is left as it is (`:exists`): the live inbox wrote it and knows
  better. Otherwise a newer Announce takes it over, and an older one (sent
  again, or published earlier) leaves it (`:exists`).

  Returns a status atom so the archive backfill can replay Announces.
  Idempotent (the boost row is unique per booster+note).
  """
  @spec materialize_boost(map(), :proven | :unproven, keyword()) ::
          :created | :exists | :not_followed | :unproven | :unresolved | :skip
  def materialize_boost(activity, authority, opts \\ [])

  def materialize_boost(
        %{"type" => "Announce", "actor" => actor_uri, "object" => object} = activity,
        authority,
        opts
      )
      when authority in [:proven, :unproven] do
    with uri when is_binary(uri) <- Extract.extract_object_id(object),
         {:ok, %Account{id: booster_id} = booster} <- Resolve.resolve_or_ingest_actor(actor_uri),
         true <- followed_locally?(booster_id),
         :ok <- confirm(activity, authority),
         {:ok, %Note{id: note_id} = note} <- resolve_or_fetch_note(uri) do
      # The home feed places a boost by its id (when it was stored here);
      # `published_at` keeps the Announce's own time, for showing it.
      # `:renew` lets a newer Announce take the row over with its id, for
      # `UndoMatch`; an older one (sent again, or published earlier) leaves
      # it. `keep_existing: true` (the archive) never replaces a row there.
      %Boost{}
      |> Boost.changeset(%{account_id: booster_id, note_id: note_id, ap_id: activity_id(activity)})
      |> Published.stamp(activity)
      |> SukhiFedi.Views.Upsert.put([:account_id, :note_id], on_found(opts))
      |> case do
        # A new row and a renewed one both count as materialised.
        {:ok, %Boost{}} ->
          stamp_group_audience(note, booster)
          :created

        {:exists, %Boost{}} ->
          :exists

        {:error, _} ->
          :unresolved
      end
    else
      false -> :not_followed
      :unproven -> :unproven
      {:error, _} -> :unresolved
      _ -> :skip
    end
  end

  def materialize_boost(_activity, _authority, _opts), do: :skip

  defp on_found(opts) do
    if opts[:keep_existing],
      do: :nothing,
      else: {:renew, [:published_at, :ap_id], newer_by: :published_at}
  end

  defp activity_id(%{"id" => id}) when is_binary(id) and id != "", do: id
  defp activity_id(_activity), do: nil

  defp confirm(_activity, :proven), do: :ok

  # The Announce's id must live on the booster's server (who else could
  # serve it?), and what that server serves under it must be this boost.
  defp confirm(%{"actor" => actor_uri} = activity, :unproven) do
    with id when is_binary(id) <- activity_id(activity),
         true <- Extract.same_host?(id, actor_uri),
         {:ok, served} <- ActivityFetcher.fetch(id),
         true <- confirmed_by?(activity, served) do
      :ok
    else
      _ -> :unproven
    end
  end

  @doc """
  True when `served` — the document the booster's server returns for the
  `claimed` Announce's id — is that same Announce: same id, same actor,
  same object. Pure; `materialize_boost/3` fetches, this decides.
  """
  @spec confirmed_by?(map(), map()) :: boolean()
  def confirmed_by?(%{"id" => id, "actor" => actor, "object" => object}, %{"type" => "Announce"} = served)
      when is_binary(id) do
    claimed_actor = Extract.extract_uri(actor)
    claimed_object = Extract.extract_uri(object)

    is_binary(claimed_actor) and is_binary(claimed_object) and
      Extract.extract_uri(served["id"]) == id and
      Extract.extract_uri(served["actor"]) == claimed_actor and
      Extract.extract_uri(served["object"]) == claimed_object
  end

  def confirmed_by?(_claimed, _served), do: false

  # FEP-1b12: a note's `audience` (the group it belongs to) is only believed
  # from the group itself. A note's own `audience` claim is never trusted — any
  # server could name any group — so it is not stored on ingest. The group's
  # Announce is the proof: `materialize_boost/3` only gets here once it knows
  # the group sent it (its own server, its own proof, or the copy its server
  # serves). The first one stamps the note. A note we already stamped (our own
  # post, a deco board) keeps its audience.
  defp stamp_group_audience(%Note{audience: nil} = note, %Account{actor_type: "Group", actor_uri: uri})
       when is_binary(uri) do
    note |> Ecto.Changeset.change(audience: uri) |> Repo.update()
  end

  defp stamp_group_audience(_note, _booster), do: :ok

  @doc """
  Undo(Announce): drop the `boosts` row so an un-boost leaves the home feed.
  Only the row that Announce made: a later re-boost of the same note keeps
  its row (`UndoMatch`).
  """
  def undo_announce(actor_uri, inner) do
    with %Note{id: note_id} <- Resolve.resolve_target_note(inner["object"]),
         {:ok, %Account{id: booster_id}} <- Resolve.resolve_or_ingest_actor(actor_uri) do
      from(b in Boost, where: b.account_id == ^booster_id and b.note_id == ^note_id)
      |> UndoMatch.scope(inner)
      |> Repo.delete_all()
    end

    :ok
  end

  # True when some local user follows `account_id` (the booster). The
  # follow row's `follower_uri` is the follower's actor URI; a local one
  # lives under our domain.
  defp followed_locally?(account_id) do
    pattern = "https://#{SukhiFedi.Config.domain!()}/%"

    Repo.exists?(
      from(f in Follow,
        where:
          f.followee_id == ^account_id and f.state == "accepted" and
            like(f.follower_uri, ^pattern)
      )
    )
  end

  # Local or already-mirrored note → use it. A remote note we don't have
  # yet → fetch + mirror. A local note that resolved to nothing is gone
  # (deleted), so don't try to fetch our own URL back.
  defp resolve_or_fetch_note(uri) do
    case Resolve.resolve_target_note(uri) do
      %Note{} = n ->
        {:ok, n}

      nil ->
        if Extract.own_host?(uri),
          do: {:error, :local_note_gone},
          else: NoteFetcher.fetch_and_mirror(uri)
    end
  end
end
