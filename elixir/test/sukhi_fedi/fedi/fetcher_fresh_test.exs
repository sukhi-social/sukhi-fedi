# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Fedi.FetcherFreshTest do
  # The cache tables are named and shared: not async.
  use ExUnit.Case, async: false

  alias SukhiFedi.Cache.Ets
  alias SukhiFedi.Fedi.Fetcher

  # An address the URL guard refuses, so the fetch fails at once and never
  # leaves the machine. What matters is whether a fetch was tried.
  @uri "https://127.0.0.1/users/m"

  setup do
    prev = Application.get_env(:sukhi_shared, :disable_url_guard)
    Application.put_env(:sukhi_shared, :disable_url_guard, false)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:sukhi_shared, :disable_url_guard),
        else: Application.put_env(:sukhi_shared, :disable_url_guard, prev)
    end)

    start_supervised!(Ets)
    :ok
  end

  test "a second :fresh within the minute is served from the cache" do
    # The first :fresh tries a fetch (it fails here: nothing is cached).
    assert {:error, _} = Fetcher.fetch_cached(@uri, [:fresh])

    Ets.put(:fedi_documents, @uri, %{"id" => "cached"}, 60)

    # The second does not fetch again; the cached copy answers.
    assert {:ok, %{"id" => "cached"}} = Fetcher.fetch_cached(@uri, [:fresh])
  end

  test "another document has its own minute" do
    assert {:error, _} = Fetcher.fetch_cached(@uri, [:fresh])
    Ets.put(:fedi_documents, @uri <> "/other", %{"id" => "other"}, 60)

    # Not limited by the first document's fetch: this one is tried.
    assert {:error, _} = Fetcher.fetch_cached(@uri <> "/other", [:fresh])
  end
end
