# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Fedi.FetcherRedirectTest do
  # The cache tables are named and shared: not async.
  use ExUnit.Case, async: false

  alias SukhiFedi.Cache.Ets
  alias SukhiFedi.Fedi.Fetcher

  setup do
    # Bypass listens on plain http on localhost, which the URL guard refuses.
    prev = Application.get_env(:sukhi_shared, :disable_url_guard)
    Application.put_env(:sukhi_shared, :disable_url_guard, true)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:sukhi_shared, :disable_url_guard),
        else: Application.put_env(:sukhi_shared, :disable_url_guard, prev)
    end)

    start_supervised!(Ets)
    {:ok, _} = Application.ensure_all_started(:bypass)
    %{bypass: Bypass.open()}
  end

  defp redirect(bypass, location) do
    Bypass.expect(bypass, "GET", "/key", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("location", location)
      |> Plug.Conn.resp(302, "")
    end)
  end

  test "a redirect that changes only the host's case is followed", %{bypass: bypass} do
    redirect(bypass, "http://LOCALHOST:#{bypass.port}/doc")
    Bypass.expect_once(bypass, "GET", "/doc", &Plug.Conn.resp(&1, 200, ~s({"id":"doc"})))

    assert {:ok, %{"id" => "doc"}} =
             Fetcher.fetch_cached("http://localhost:#{bypass.port}/key", [:fresh])
  end

  test "a redirect to another host is refused", %{bypass: bypass} do
    redirect(bypass, "http://127.0.0.1:#{bypass.port}/doc")

    assert {:error, :redirect_off_host} =
             Fetcher.fetch_cached("http://localhost:#{bypass.port}/key", [:fresh])
  end
end
