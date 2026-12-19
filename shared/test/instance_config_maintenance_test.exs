# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiShared.InstanceConfigMaintenanceTest do
  use ExUnit.Case, async: false

  alias SukhiShared.InstanceConfig

  @base %{"frontends" => %{}, "routes" => []}

  test "hollowing remote notes is off unless the operator turns it on" do
    assert %{"enabled" => false, "after_days" => 90} = InstanceConfig.hollow_remote_notes(%{})

    assert %{"enabled" => true, "after_days" => 30, "per_night" => 5000, "minutes" => 10} =
             InstanceConfig.hollow_remote_notes(%{
               "maintenance" => %{
                 "hollow_remote_notes" => %{"enabled" => true, "after_days" => 30}
               }
             })
  end

  test "a whole maintenance block loads" do
    hollow = %{"enabled" => true, "after_days" => 14, "per_night" => 200, "minutes" => 12}
    config = load(Map.put(@base, "maintenance", %{"hollow_remote_notes" => hollow}))
    assert InstanceConfig.hollow_remote_notes(config) == hollow
  end

  test "fewer than 14 days is refused" do
    assert_raise ArgumentError, ~r/after_days/, fn ->
      load(Map.put(@base, "maintenance", %{"hollow_remote_notes" => %{"after_days" => 3}}))
    end
  end

  test "an unknown key is refused, so a typo does not pass as the default" do
    assert_raise ArgumentError, ~r/unknown maintenance.hollow_remote_notes.afterdays/, fn ->
      load(Map.put(@base, "maintenance", %{"hollow_remote_notes" => %{"afterdays" => 30}}))
    end

    assert_raise ArgumentError, ~r/unknown maintenance.drop_everything/, fn ->
      load(Map.put(@base, "maintenance", %{"drop_everything" => %{}}))
    end
  end

  test "minutes outside 1..12 is refused" do
    assert_raise ArgumentError, ~r/minutes/, fn ->
      load(Map.put(@base, "maintenance", %{"hollow_remote_notes" => %{"minutes" => 0}}))
    end

    # past Oban's Lifeline (15 minutes) the single-attempt job would be discarded mid-run
    assert_raise ArgumentError, ~r/minutes/, fn ->
      load(Map.put(@base, "maintenance", %{"hollow_remote_notes" => %{"minutes" => 13}}))
    end
  end

  defp load(config) do
    path =
      Path.join(System.tmp_dir!(), "instance-maint-#{System.unique_integer([:positive])}.json")

    File.write!(path, JSON.encode!(config))
    System.put_env("SUKHI_INSTANCE_CONFIG", path)

    try do
      InstanceConfig.load()
    after
      System.delete_env("SUKHI_INSTANCE_CONFIG")
      File.rm(path)
    end
  end
end
