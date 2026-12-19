# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Wake do
  @moduledoc """
  A `/sync` that found nothing new waits here, keyed by the user, until a
  room it is in takes an event (`SukhiFedi.Matrix.Room` rings). A ring only
  says "look again": the waiting request reads the store itself, so a ring
  that reaches nobody, or one too many, changes nothing.

  Local to the node, as the room processes are.
  """

  @registry SukhiFedi.Matrix.WakeRegistry

  @doc "The registry, for the addon's supervision tree."
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_), do: Registry.child_spec(keys: :duplicate, name: @registry)

  @doc "Be rung for `user_id` from now on, until `stop/1`."
  @spec listen(String.t()) :: :ok
  def listen(user_id) do
    flush()
    {:ok, _} = Registry.register(@registry, user_id, nil)
    :ok
  end

  # A connection's process serves one request after another: a ring left
  # over from an earlier /sync is not news for this one.
  defp flush do
    receive do
      {__MODULE__, :ring} -> flush()
    after
      0 -> :ok
    end
  end

  @spec stop(String.t()) :: :ok
  def stop(user_id), do: Registry.unregister(@registry, user_id)

  @doc "Wait at most `ms` for a ring. Rings that came before are taken too."
  @spec wait(non_neg_integer()) :: :rung | :timeout
  def wait(ms) do
    receive do
      {__MODULE__, :ring} -> :rung
    after
      ms -> :timeout
    end
  end

  @doc "Ring everyone listening for these users."
  @spec ring([String.t()]) :: :ok
  def ring(user_ids) do
    for user_id <- Enum.uniq(user_ids) do
      Registry.dispatch(@registry, user_id, fn entries ->
        for {pid, _} <- entries, do: send(pid, {__MODULE__, :ring})
      end)
    end

    :ok
  end
end
