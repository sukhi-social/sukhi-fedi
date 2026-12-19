# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Rules.Sara do
  @moduledoc """
  The rules written in sara (sara/matrix), behind `SukhiFedi.Matrix.Rules`.

  The binary is sara/matrix/runtime, compiled from the C in the repository
  (`gen/serve.c`, `cc.sh`); `MATRIX_SARA_BIN` names it. It reads one JSON
  request per line and writes one answer per line. This process owns it as a
  Port and asks one question at a time, so answers can never be paired with
  the wrong question.

  Anything that goes wrong falls on the side of keeping the event out
  (plan §3.2): a request that takes longer than `@timeout_ms`, or a binary
  that exits, stops the binary — it is started again for the next question —
  and the question gets an error, never an "allowed".

  As a shadow it is asked in line with the primary (`SukhiFedi.Backend`), so a
  slow answer slows the event by up to `@timeout_ms`; in stage 2 only this
  server's own users send events, and the shadow is off unless the binary is
  named.
  """
  @behaviour SukhiFedi.Matrix.Rules

  use GenServer

  require Logger

  @timeout_ms 2_000
  # A line longer than this arrives in pieces ({:noeol, _}); they are joined.
  @line_bytes 65_536

  @doc "The binary, or nil when this node does not run it."
  @spec bin() :: String.t() | nil
  def bin, do: Application.get_env(:sukhi_fedi, :matrix_sara_bin)

  @impl SukhiFedi.Matrix.Rules
  def check(event, state) do
    request = %{"check" => event, "auth" => Map.values(state)}

    case ask(request) do
      {:ok, %{"allowed" => true}} -> :allowed
      {:ok, %{"rejected" => reason}} when is_binary(reason) -> :rejected
      {:ok, %{"error" => reason}} -> raise ArgumentError, "sara could not read the check: #{reason}"
      {:error, reason} -> raise RuntimeError, "sara did not answer: #{inspect(reason)}"
    end
  end

  @doc "Send one request (a map) and wait for its answer."
  @spec ask(map(), GenServer.server()) :: {:ok, map()} | {:error, term()}
  def ask(request, server \\ __MODULE__) when is_map(request) do
    GenServer.call(server, {:ask, JSON.encode!(request)}, @timeout_ms + 1_000)
  end

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl GenServer
  def init(opts), do: {:ok, %{bin: Keyword.get(opts, :bin, bin()), port: nil}}

  # The answer is waited for inside the call, so the next question is not
  # read until this one is answered: one at a time, by construction.
  @impl GenServer
  def handle_call({:ask, _line}, _from, %{bin: nil} = st), do: {:reply, {:error, :no_binary}, st}

  def handle_call({:ask, line}, _from, st) do
    st = ensure_port(st)
    true = Port.command(st.port, [line, ?\n])
    deadline = System.monotonic_time(:millisecond) + @timeout_ms

    case await_line(st.port, [], deadline) do
      {:ok, answer} ->
        {:reply, decode(answer), st}

      {:exit, status} ->
        Logger.warning("matrix sara rules exited with status #{status}; started again on the next question")
        {:reply, {:error, {:exit, status}}, %{st | port: nil}}

      :timeout ->
        Logger.warning("matrix sara rules took longer than #{@timeout_ms} ms; stopped")
        {:reply, {:error, :timeout}, stop_port(st)}
    end
  end

  # An exit while no question was waiting: started again on the next one.
  @impl GenServer
  def handle_info({port, {:exit_status, _}}, %{port: port} = st), do: {:noreply, %{st | port: nil}}
  def handle_info(_msg, st), do: {:noreply, st}

  defp await_line(port, buf, deadline) do
    wait = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, {:noeol, part}}} -> await_line(port, [buf, part], deadline)
      {^port, {:data, {:eol, part}}} -> {:ok, IO.iodata_to_binary([buf, part])}
      {^port, {:exit_status, status}} -> {:exit, status}
    after
      wait -> :timeout
    end
  end

  defp decode(answer) do
    case JSON.decode(answer) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, :unreadable_answer}
    end
  end

  defp ensure_port(%{port: nil, bin: bin} = st) do
    port =
      Port.open({:spawn_executable, bin}, [:binary, :exit_status, :use_stdio, {:line, @line_bytes}])

    %{st | port: port}
  end

  defp ensure_port(st), do: st

  defp stop_port(%{port: port} = st) do
    Port.close(port)
    flush(port)
    %{st | port: nil}
  rescue
    ArgumentError -> %{st | port: nil}
  end

  # Whatever the stopped binary had already written is for nobody.
  defp flush(port) do
    receive do
      {^port, _} -> flush(port)
    after
      0 -> :ok
    end
  end
end
