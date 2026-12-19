# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Nodeinfo do
  @moduledoc "One reading of a watched server's nodeinfo. It goes when the server's record goes."
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "nodeinfo")
  hosi_owner(:nobody)
  hosi_ref(:server_id, on_delete: :cascade)

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "nodeinfos" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)

    field :server_id, Ecto.Hosi.UUIDv7, source: :"nodeinfo/server"
    field :polled_at, :utc_datetime_usec, source: :"nodeinfo/polled-at"
    field :software_name, :string, source: :"nodeinfo/software-name"
    field :version, :string, source: :"nodeinfo/version"
    # the document as it came: kept whole, not searched inside
    field :raw, :map, source: :"nodeinfo/raw"
  end

  def changeset(nodeinfo, attrs) do
    nodeinfo
    |> cast(attrs, [:server_id, :polled_at, :software_name, :version, :raw])
    |> validate_required([:server_id, :polled_at])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
  end
end
