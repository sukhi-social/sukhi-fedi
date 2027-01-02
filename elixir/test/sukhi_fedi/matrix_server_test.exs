# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.MatrixServerTest do
  # What is said to sukhi-matrix, and what its answers are taken for. No DB: the
  # devices themselves are in test/integration/matrix_server_test.exs.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SukhiFedi.MatrixServer
  alias SukhiFedi.Schema.Account

  @secret String.duplicate("s", 32)
  @basic "Basic " <> Base.encode64("sukhi-matrix:" <> @secret)

  # `mix test --no-start` (make test-elixir) leaves Req's own processes (Req.Test) down.
  setup_all do
    {:ok, _} = Application.ensure_all_started(:req)
    :ok
  end

  setup do
    keys = [:introspection_client, :matrix_server_url, :matrix_server_req_options]
    previous = for key <- keys, do: {key, Application.get_env(:sukhi_fedi, key)}

    Application.put_env(:sukhi_fedi, :introspection_client, {"sukhi-matrix", @secret})
    Application.put_env(:sukhi_fedi, :matrix_server_url, "http://sukhi-matrix:4000")
    Application.put_env(:sukhi_fedi, :matrix_server_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      for {key, value} <- previous do
        if value == nil,
          do: Application.delete_env(:sukhi_fedi, key),
          else: Application.put_env(:sukhi_fedi, key, value)
      end
    end)
  end

  defp answer(status, body) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, sent, conn} = Plug.Conn.read_body(conn)
      send(test, {:asked, conn.method, conn.request_path, Plug.Conn.get_req_header(conn, "authorization"), sent})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, JSON.encode!(body))
    end)
  end

  defp account, do: %Account{id: Ecto.UUID.generate(), username: "mx_kai"}

  test "connected only with a URL and the client that is shown to it" do
    assert MatrixServer.connected?()
    Application.delete_env(:sukhi_fedi, :introspection_client)
    refute MatrixServer.connected?()

    Application.put_env(:sukhi_fedi, :introspection_client, {"sukhi-matrix", @secret})
    Application.delete_env(:sukhi_fedi, :matrix_server_url)
    refute MatrixServer.connected?()
  end

  test "an approval names the account, and shows the client's secret" do
    answer(200, %{"reset_until" => 1_800_000_000_000})
    account = account()

    assert MatrixServer.approve_reset(account) == {:ok, 1_800_000_000_000}
    assert_received {:asked, "POST", "/_sukhi/v1/users/mx_kai/cross_signing_reset", [@basic], body}
    assert JSON.decode!(body) == %{"sub" => account.id}
  end

  test "an account that never used Matrix has no keys to replace" do
    answer(404, %{"errcode" => "M_NOT_FOUND", "error" => "no such user"})
    assert MatrixServer.approve_reset(account()) == {:error, :no_matrix_account}
  end

  test "anything else is no approval, and the log does not say who" do
    for {status, body} <- [
          {401, %{"errcode" => "M_UNAUTHORIZED"}},
          {404, %{"error" => "another server's page"}},
          {200, %{"reset_until" => "soon"}},
          {500, %{}}
        ] do
      answer(status, body)

      log = capture_log(fn -> assert MatrixServer.approve_reset(account()) == {:error, :unavailable} end)
      assert log =~ "answered #{status}"
      refute log =~ "mx_kai"
    end

    Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :econnrefused))
    log = capture_log(fn -> assert MatrixServer.approve_reset(account()) == {:error, :unavailable} end)
    assert log =~ "econnrefused"
  end

  test "a redirect is not followed" do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test, {:host, conn.host})

      conn
      |> Plug.Conn.put_resp_header("location", "http://elsewhere.example/")
      |> Plug.Conn.send_resp(302, "")
    end)

    capture_log(fn -> assert MatrixServer.approve_reset(account()) == {:error, :unavailable} end)
    assert_received {:host, "sukhi-matrix"}
    refute_received {:host, _}
  end

  test "a homeserver that is away is tried for a day or so" do
    worker = SukhiFedi.MatrixServer.DeviceGone
    max = worker.__opts__()[:max_attempts]
    waits = for attempt <- 1..(max - 1), do: worker.backoff(%Oban.Job{attempt: attempt})

    assert Enum.sum(waits) > 24 * 60 * 60
    assert Enum.max(waits) == 4 * 60 * 60
  end

  test "a signed-out device: its ID is one part of the path, whatever is in it" do
    answer(200, %{})
    assert MatrixServer.device_gone("mx_kai", "A/../B?c") == :ok
    assert_received {:asked, "DELETE", "/_sukhi/v1/users/mx_kai/devices/A%2F..%2FB%3Fc", [@basic], _}

    # not there: nothing left to say
    answer(404, %{"errcode" => "M_NOT_FOUND"})
    assert MatrixServer.device_gone("mx_kai", "GONE") == :ok

    answer(503, %{})
    capture_log(fn -> assert MatrixServer.device_gone("mx_kai", "LATER") == {:error, :unavailable} end)
  end
end
