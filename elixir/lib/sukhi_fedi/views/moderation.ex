# SPDX-License-Identifier: AGPL-3.0-or-later
# What the operators keep: reports and feedback. Nobody's, so they stay; who sent them, who was
# reported and who handled them are forgotten (nilify) when those accounts are closed.

defmodule SukhiFedi.Views.Report do
  @moduledoc "A report of an actor, or of one of their notes."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "report")
  hosi_owner(:nobody)
  hosi_ref(:account_id, on_delete: :nilify)
  hosi_ref(:target_id, on_delete: :nilify)
  hosi_ref(:note_id, on_delete: :nilify)
  hosi_ref(:resolved_by_id, on_delete: :nilify)
  hosi_keyword(:status, ["open", "resolved"])

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "reports" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"report/by"
    field :target_id, Ecto.Hosi.UUIDv7, source: :"report/target"
    field :note_id, Ecto.Hosi.UUIDv7, source: :"report/note"
    field :comment, :string, source: :"report/comment"
    field :status, :string, default: "open", source: :"report/status"
    field :resolved_by_id, Ecto.Hosi.UUIDv7, source: :"report/resolved-by"
    field :resolved_at, :utc_datetime, source: :"report/resolved-at"
  end

  def changeset(report, attrs) do
    report
    |> cast(attrs, [
      :account_id,
      :target_id,
      :note_id,
      :comment,
      :status,
      :resolved_by_id,
      :resolved_at
    ])
    |> validate_required([:target_id])
    |> validate_inclusion(:status, ["open", "resolved"])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
  end
end

defmodule SukhiFedi.Views.Feedback do
  @moduledoc "One piece of feedback in the operators' inbox (docs/FEEDBACK.md)."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "feedback")
  hosi_owner(:nobody)
  hosi_ref(:account_id, on_delete: :nilify)
  hosi_ref(:handled_by_id, on_delete: :nilify)

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "feedback" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)
    field :account_id, Ecto.Hosi.UUIDv7, source: :"feedback/by"
    field :body, :string, source: :"feedback/body"
    field :screen, :string, source: :"feedback/screen"
    field :lang, :string, source: :"feedback/lang"
    field :version, :string, source: :"feedback/version"
    field :handled_at, :utc_datetime, source: :"feedback/handled-at"
    field :handled_by_id, Ecto.Hosi.UUIDv7, source: :"feedback/handled-by"
  end

  def changeset(feedback, attrs) do
    feedback
    |> cast(attrs, [:account_id, :body, :screen, :lang, :version, :handled_at, :handled_by_id])
    |> validate_required([:body])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
  end

  @body_max 2000

  @doc """
  What a sender may give: the body (trimmed, 1..#{@body_max} characters) and the small
  `screen`, `lang`, `version`. `account_id` is never read from the request; the caller passes
  the verified sender, or nil.
  """
  def submit_changeset(attrs, account_id) do
    %__MODULE__{account_id: account_id}
    |> cast(attrs, [:body, :screen, :lang, :version])
    |> update_change(:body, &String.trim/1)
    |> validate_required([:body])
    |> validate_length(:body, min: 1, max: @body_max)
    |> validate_length(:screen, max: 64)
    |> validate_length(:lang, max: 16)
    |> validate_length(:version, max: 64)
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
  end

  @doc "The handled-mark: who, and when."
  def handled_changeset(%__MODULE__{} = item, admin_id) do
    change(item,
      handled_at: DateTime.utc_now() |> DateTime.truncate(:second),
      handled_by_id: admin_id
    )
  end
end
