# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.RemoteRetention do
  @moduledoc """
  Which remote notes this server may hollow, and which it must keep as they are. The one place
  for the rule; `Maintenance.HollowRemote` does the work.

  A remote note is a copy of something another server keeps, and a public one can be fetched
  again. When it is old, the nightly care takes its body out and keeps a **shell**: the id,
  `ap_id`, author, times, visibility and the links (reply, conversation, quote). Bookmarks,
  notifications, reactions and replies keep pointing at the same id, so nothing breaks. Fetching
  a shell again into the same id is the read side's part and has not landed yet: until it does,
  a shell reads as a note with no body, and nothing here brings the body back.

  A note may be hollowed when it is remote, public or unlisted (followers-only and direct notes
  cannot be fetched back), stored here longer ago than `after_days`, not hollow already, and not
  held. Held: an open report names it or its author, or a `retention_holds` row does
  (a preservation request, a dispute).

  Settings come from the instance config, `maintenance.hollow_remote_notes`
  (`SukhiShared.InstanceConfig.hollow_remote_notes/1`). Off by default.
  """

  import Ecto.Query

  alias SukhiFedi.{AccountRepo, Notes, Repo, Visibility}
  alias SukhiFedi.Schema.RetentionHold
  alias SukhiFedi.Views.{Note, Report}
  alias SukhiShared.InstanceConfig

  @type held :: %{note_ids: [String.t()], account_ids: [String.t()]}

  @doc "Whether a note is a shell. Takes a plain map too: notes cross nodes as maps."
  @spec hollow?(map()) :: boolean()
  def hollow?(%{hollowed_at: %DateTime{}}), do: true
  def hollow?(_note), do: false

  @doc "`maintenance.hollow_remote_notes` of the loaded instance config, defaults filled in."
  @spec settings() :: %{String.t() => term()}
  def settings do
    :sukhi_fedi
    |> Application.get_env(:instance_config, %{})
    |> InstanceConfig.hollow_remote_notes()
  end

  @doc "Notes stored here before this time are old enough to hollow."
  @spec cutoff(%{String.t() => term()}, DateTime.t()) :: DateTime.t()
  def cutoff(%{"after_days" => days}, %DateTime{} = now),
    do: DateTime.add(now, -days * 86_400, :second)

  @doc """
  What may not be hollowed now, read once per run: the notes and the authors that an open report
  names, and the `retention_holds` that have not expired.
  """
  @spec held(DateTime.t()) :: held()
  def held(%DateTime{} = now) do
    reports =
      Repo.all(from(r in Report, where: r.status == "open", select: {r.note_id, r.target_id}))

    holds =
      AccountRepo.all(
        from(h in RetentionHold,
          where: is_nil(h.expires_at) or h.expires_at > ^now,
          select: {h.note_id, h.account_id}
        )
      )

    pairs = reports ++ holds

    %{
      note_ids: pairs |> Enum.map(&elem(&1, 0)) |> present(),
      account_ids: pairs |> Enum.map(&elem(&1, 1)) |> present()
    }
  end

  @doc "The notes that may be hollowed: old enough, public or unlisted, remote, not held."
  @spec hollowable(DateTime.t(), held()) :: Ecto.Query.t()
  def hollowable(%DateTime{} = cutoff, %{note_ids: note_ids, account_ids: account_ids}) do
    Note
    |> Notes.remote_notes()
    |> where([n], n.visibility in ^Visibility.public_only())
    |> where([n], n.registered_at < ^cutoff)
    |> where([n], is_nil(n.hollowed_at))
    |> without(:id, note_ids)
    |> without(:account_id, account_ids)
  end

  @doc """
  Hold a note or every note of an account: `note_id:` or `account_id:`, `reason:`, and
  `days:` (nil holds until `release/1`). `placed_by:` says who.
  """
  @spec hold(keyword()) :: {:ok, RetentionHold.t()} | {:error, Ecto.Changeset.t()}
  def hold(opts) do
    expires_at =
      case opts[:days] do
        nil -> nil
        days when is_integer(days) and days > 0 -> DateTime.add(now(), days * 86_400, :second)
      end

    %RetentionHold{}
    |> RetentionHold.changeset(%{
      note_id: opts[:note_id],
      account_id: opts[:account_id],
      reason: opts[:reason],
      placed_by: opts[:placed_by],
      expires_at: expires_at
    })
    |> AccountRepo.insert()
  end

  @doc "Take a hold away."
  @spec release(String.t()) :: :ok
  def release(hold_id) do
    {_, _} = AccountRepo.delete_all(from(h in RetentionHold, where: h.id == ^hold_id))
    :ok
  end

  # `not in []` is always true but still costs the store a check: leave the clause out.
  defp without(query, _field, []), do: query
  defp without(query, :id, ids), do: where(query, [n], n.id not in ^ids)
  defp without(query, :account_id, ids), do: where(query, [n], n.account_id not in ^ids)

  defp present(ids), do: ids |> Enum.reject(&is_nil/1) |> Enum.uniq()

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
