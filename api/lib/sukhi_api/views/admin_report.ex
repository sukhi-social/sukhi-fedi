# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Views.AdminReport do
  @moduledoc """
  JSON shape for an admin dashboard report row. Reporter, target, and
  note are rendered as compact references; full expansion can be added
  when the UI needs it.
  """

  alias SukhiApi.Views.{AdminAccount, Id, Timestamp}

  @spec render(map() | nil) :: map() | nil
  def render(nil), do: nil

  def render(report) do
    %{
      id: Id.encode(report.id),
      status: report.status,
      comment: Map.get(report, :comment),
      reporter: report |> Map.get(:account) |> AdminAccount.render(),
      target: report |> Map.get(:target) |> AdminAccount.render(),
      note: render_note_ref(Map.get(report, :note)),
      resolved_at: Timestamp.iso8601(Map.get(report, :resolved_at)),
      resolved_by: report |> Map.get(:resolved_by) |> AdminAccount.render(),
      created_at: Timestamp.iso8601(Map.get(report, :registered_at))
    }
  end

  @doc """
  The context `GET /api/admin/reports/:id` carries beside the report: the
  other reports about the same account (`open`, `total`, the newest as
  `recent`) and the admin actions on that account or its server.
  """
  @spec render_context(map()) :: map()
  def render_context(context) do
    reports = Map.get(context, :reports, %{})

    %{
      reports: %{
        open: Map.get(reports, :open, 0),
        total: Map.get(reports, :total, 0),
        recent:
          for r <- Map.get(reports, :recent, []) do
            %{
              id: Id.encode(r.id),
              status: r.status,
              comment: Map.get(r, :comment),
              created_at: Timestamp.iso8601(Map.get(r, :registered_at))
            }
          end
      },
      actions:
        for a <- Map.get(context, :actions, []) do
          %{
            action: a.action,
            reason: Map.get(a, :reason),
            metadata: Map.get(a, :metadata) || %{},
            target_domain: Map.get(a, :target_domain),
            admin_id: Id.encode(Map.get(a, :admin_account_id)),
            created_at: Timestamp.iso8601(Map.get(a, :created_at))
          }
        end
    }
  end

  @spec render_list([map()]) :: [map()]
  def render_list(reports) when is_list(reports), do: Enum.map(reports, &render/1)

  defp render_note_ref(nil), do: nil

  defp render_note_ref(note) do
    %{
      id: Id.encode(Map.get(note, :id)),
      content: Map.get(note, :content),
      ap_id: Map.get(note, :ap_id)
    }
  end
end
