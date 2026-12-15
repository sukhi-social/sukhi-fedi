# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Announcements do
  @moduledoc """
  Server announcements context.

  An announcement is a note the admin pins for the people on this box.
  It is local only — never federated — and surfaces through Mastodon's
  `/api/v1/announcements`. Two audiences read from here:

    * **readers** — `active_for/1` returns the announcements a logged-in
      account should see right now (published, inside their optional
      time window), each tagged with whether that reader has dismissed
      it; `dismiss/2` records "I've seen this".

    * **the admin** — `list_all/0`, `create/2`, `update/3`, `delete/2`
      manage the set, drafts included. Authoring is admin-gated one
      layer up (`SukhiApi.Capabilities.Admin`, `/admin`); this module
      trusts its caller, the same way `Lists` trusts the viewer id handed
      to it. Each change takes the admin's id and writes an
      `admin_audits` row in the same transaction, like the other admin
      actions: `announcement_created`, `announcement_updated`,
      `announcement_published`, `announcement_unpublished`,
      `announcement_deleted`, with the announcement's id in `metadata`.

  Publishing is a flag, not a separate verb: set `published: true` and,
  if no `published_at` was given, we stamp it now so the reader-facing
  `published_at` is honest.
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  import Ecto.Query

  alias Ecto.Multi
  alias SukhiFedi.{AccountRepo, Audit, Repo}
  alias SukhiFedi.Schema.Announcement
  alias SukhiFedi.Views.AnnouncementDismissal

  # ── readers ───────────────────────────────────────────────────────────────

  @doc """
  Active announcements for a reader, newest first, each as
  `{announcement, read?}` where `read?` is whether the reader dismissed
  it. "Active" = published and inside its optional `starts_at`..`ends_at`
  window.
  """
  @spec active_for(String.t()) :: [{Announcement.t(), boolean()}]
  def active_for(viewer_id) when is_uuid(viewer_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    announcements =
      AccountRepo.all(
        from a in Announcement,
          where: a.published == true,
          where: is_nil(a.starts_at) or a.starts_at <= ^now,
          where: is_nil(a.ends_at) or a.ends_at >= ^now,
          order_by: [desc: a.published_at, desc: a.id]
      )

    dismissed = dismissed_ids(viewer_id, Enum.map(announcements, & &1.id))
    Enum.map(announcements, fn a -> {a, MapSet.member?(dismissed, a.id)} end)
  end

  defp dismissed_ids(_viewer_id, []), do: MapSet.new()

  defp dismissed_ids(viewer_id, ids) do
    Repo.all(
      from d in AnnouncementDismissal,
        where: d.account_id == ^viewer_id and d.announcement_id in ^ids,
        select: d.announcement_id
    )
    |> MapSet.new()
  end

  @doc """
  Mark an announcement read for one reader. Idempotent — dismissing
  twice is fine (the unique index makes the second a no-op). Returns
  `{:error, :not_found}` for an announcement that isn't active, so a
  reader can't probe drafts.
  """
  @spec dismiss(String.t(), String.t()) :: :ok | {:error, :not_found}
  def dismiss(viewer_id, id) when is_uuid(viewer_id) do
    with {:ok, ann} <- fetch_active(viewer_id, id) do
      %AnnouncementDismissal{}
      |> AnnouncementDismissal.changeset(%{announcement_id: ann.id, account_id: viewer_id})
      |> SukhiFedi.Views.Upsert.put([:announcement_id, :account_id], :nothing)

      :ok
    end
  end

  defp fetch_active(viewer_id, id) do
    case SukhiFedi.Coercion.parse_uuid(id) do
      nil ->
        {:error, :not_found}

      n ->
        active_for(viewer_id)
        |> Enum.find(fn {a, _read} -> a.id == n end)
        |> case do
          {a, _read} -> {:ok, a}
          nil -> {:error, :not_found}
        end
    end
  end

  # ── admin ─────────────────────────────────────────────────────────────────

  @spec list_all() :: [Announcement.t()]
  def list_all do
    AccountRepo.all(from a in Announcement, order_by: [desc: a.id])
  end

  @spec get(String.t()) :: {:ok, Announcement.t()} | {:error, :not_found}
  def get(id) do
    case SukhiFedi.Coercion.parse_uuid(id) do
      nil -> {:error, :not_found}
      n -> AccountRepo.get(Announcement, n) |> wrap()
    end
  end

  @spec create(map(), binary()) :: {:ok, Announcement.t()} | {:error, Ecto.Changeset.t()}
  def create(attrs, by_id) when is_uuid(by_id) do
    changeset = Announcement.changeset(%Announcement{}, stamp_published(stringify(attrs)))

    Multi.new()
    |> Multi.insert(:announcement, changeset)
    |> audit("announcement_created", by_id)
    |> commit()
  end

  @spec update(String.t(), map(), binary()) ::
          {:ok, Announcement.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def update(id, attrs, by_id) when is_uuid(by_id) do
    with {:ok, ann} <- get(id) do
      changeset = Announcement.changeset(ann, stamp_published(stringify(attrs), ann))

      Multi.new()
      |> Multi.update(:announcement, changeset)
      |> audit(update_action(ann, changeset), by_id)
      |> commit()
    end
  end

  @spec delete(String.t(), binary()) :: {:ok, Announcement.t()} | {:error, :not_found}
  def delete(id, by_id) when is_uuid(by_id) do
    with {:ok, ann} <- get(id) do
      Multi.new()
      |> Multi.delete(:announcement, ann)
      |> audit("announcement_deleted", by_id)
      |> commit()
    end
  end

  # Turning published on or off is the change worth naming; anything else
  # (the text, the window) is an edit.
  defp update_action(%Announcement{published: was}, changeset) do
    case Ecto.Changeset.fetch_change(changeset, :published) do
      {:ok, true} when was != true -> "announcement_published"
      {:ok, false} when was == true -> "announcement_unpublished"
      _ -> "announcement_updated"
    end
  end

  defp audit(multi, action, by_id) do
    Audit.add_multi(multi, fn %{announcement: a} ->
      %{action: action, admin_account_id: by_id, metadata: %{announcement_id: a.id}}
    end)
  end

  defp commit(multi) do
    case AccountRepo.transaction(multi) do
      {:ok, %{announcement: a}} -> {:ok, a}
      {:error, _step, reason, _} -> {:error, reason}
    end
  end

  # When an announcement turns published and carries no `published_at`,
  # stamp it now so the reader-facing timestamp is real. We never clear
  # it on unpublish — a re-publish keeps the original "first published"
  # instant unless the admin sets a new one.
  defp stamp_published(attrs, existing \\ %Announcement{}) do
    becoming_published? = attrs["published"] in [true, "true", "1"]
    already_stamped? = not is_nil(existing.published_at) or not is_nil(attrs["published_at"])

    if becoming_published? and not already_stamped? do
      Map.put(attrs, "published_at", DateTime.utc_now() |> DateTime.truncate(:second))
    else
      attrs
    end
  end

  defp stringify(attrs), do: Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

  defp wrap(nil), do: {:error, :not_found}
  defp wrap(%Announcement{} = a), do: {:ok, a}
end
