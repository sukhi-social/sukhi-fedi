# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.Server do
  @moduledoc """
  Another server, by its domain: what this one knows of it and has decided about it. sukhi keeps
  this in four tables (`instance_blocks`, `bubble_instances`, `map_peers`,
  `monitored_instances`); here it is one record.

    * blocked: `block_severity` (`"silence"` keeps its posts off the shared timelines,
      `"suspend"` drops what it sends) and `block_reason`
    * `bubble`: in the bubble timeline; `on_map`: shown on the map
    * watched: `watcher_id` is the local bot account that posts what changes; the nodeinfo it
      reads is kept as `SukhiFedi.Views.Nodeinfo` records

  It belongs to no one. `decided_by_id` is the name record of who last decided about it; when
  that account goes, the reference goes.
  """
  use Ecto.Schema
  use Ecto.Hosi.View
  import Ecto.Changeset

  hosi_where(type: "server")
  hosi_owner(:nobody)
  hosi_unique(:domain)
  hosi_keyword(:block_severity, ["silence", "suspend"])
  hosi_ref(:watcher_id, on_delete: :nilify)
  hosi_ref(:decided_by_id, on_delete: :nilify)

  @primary_key {:id, Ecto.Hosi.UUIDv7, read_after_writes: true}
  schema "servers" do
    hosi_attributes(SukhiFedi.Views.ActivityPub, type: :type, registered_at: :registered_at)

    field :domain, :string, source: :"server/domain"
    field :block_severity, :string, source: :"server/block-severity"
    field :block_reason, :string, source: :"server/block-reason"
    field :bubble, :boolean, default: false, source: :"server/bubble"
    field :on_map, :boolean, default: false, source: :"server/on-map"
    field :watcher_id, Ecto.Hosi.UUIDv7, source: :"server/watcher"
    field :software_name, :string, source: :"server/software-name"
    field :version, :string, source: :"server/version"
    field :last_polled_at, :utc_datetime_usec, source: :"server/last-polled-at"
    field :consecutive_failures, :integer, default: 0, source: :"server/consecutive-failures"
    field :inactive, :boolean, default: false, source: :"server/inactive"
    field :decided_by_id, Ecto.Hosi.UUIDv7, source: :"server/decided-by"
  end

  @fields [
    :domain,
    :block_severity,
    :block_reason,
    :bubble,
    :on_map,
    :watcher_id,
    :software_name,
    :version,
    :last_polled_at,
    :consecutive_failures,
    :inactive,
    :decided_by_id
  ]

  def changeset(server, attrs) do
    server
    |> cast(attrs, @fields)
    |> update_change(:domain, &(&1 |> String.trim() |> String.downcase()))
    |> validate_required([:domain])
    |> validate_format(:domain, ~r/^[a-z0-9.-]+\.[a-z]{2,}$/)
    |> validate_inclusion(:block_severity, ["silence", "suspend"])
    |> SukhiFedi.Views.Ids.put_new_id(:registered_at)
    |> unique_constraint(:domain, name: "servers_server/domain_index")
  end
end
