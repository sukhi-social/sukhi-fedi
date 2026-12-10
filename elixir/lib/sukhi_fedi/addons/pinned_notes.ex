# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Addons.PinnedNotes do
  @moduledoc """
  Pinned-notes addon — featured collection for actor profiles
  (FEP-e232 / Mastodon featured collection).
  """

  use SukhiFedi.Addon, id: :pinned_notes

  import Ecto.Query
  alias SukhiFedi.Repo
  alias SukhiFedi.Views.{Note, Pin}

  def pin(account_id, note_id) do
    %Pin{}
    |> Pin.changeset(%{account_id: account_id, note_id: note_id})
    |> SukhiFedi.Views.Upsert.put([:account_id, :note_id], :nothing)
    |> SukhiFedi.Views.Upsert.ok()
  end

  def unpin(account_id, note_id) do
    from(p in Pin,
      where: p.account_id == ^account_id and p.note_id == ^note_id
    )
    |> Repo.delete_all()

    :ok
  end

  # The pins in their order, then their notes in one read.
  def list_for_account(account_id) do
    ids =
      from(p in Pin,
        where: p.account_id == ^account_id,
        order_by: [asc: p.position, asc: p.id],
        select: p.note_id
      )
      |> Repo.all()

    notes = Repo.all(from(n in Note, where: n.id in ^ids)) |> Map.new(&{&1.id, &1})
    Enum.flat_map(ids, &List.wrap(notes[&1]))
  end

  def list_for_username(username) do
    account = SukhiFedi.Accounts.by_local_username(username)
    if account, do: list_for_account(account.id), else: []
  end

  def featured_uri(actor_uri), do: "#{actor_uri}/featured"
end
