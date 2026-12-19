# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Rules.Polyjuice do
  @moduledoc """
  `polyjuice_util`'s auth rules behind `SukhiFedi.Matrix.Rules`.

  `auth_events` is passed as `nil`: checking that an event names the right
  auth events is the edge's job (the same split sara/matrix/wire.sara makes),
  so both implementations answer the same question.
  """
  @behaviour SukhiFedi.Matrix.Rules

  alias Polyjuice.Util.RoomVersion
  alias SukhiFedi.Matrix.Rules

  @impl true
  def check(event, state) do
    with {:ok, version} <- Rules.room_version(event, state),
         true <- RoomVersion.authorized?(version, event, state, nil, nil) do
      :allowed
    else
      _ -> :rejected
    end
  end
end
