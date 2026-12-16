# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Web.PluginForwardTest do
  use ExUnit.Case, async: true

  import Plug.Test

  alias SukhiFedi.Web.Router

  setup do
    {:ok, _} = Application.ensure_all_started(:hammer)
    :ok
  end

  # No plugin node here, so a forwarded request answers PluginPlug's 503.
  # A path the router does not forward answers the plain 404 instead.
  test "Bonfire's group join / leave reach the plugin node" do
    for verb <- ["join", "leave"] do
      conn = Router.call(conn(:post, "/api/v1-bonfire/groups/x/#{verb}"), Router.init([]))

      assert conn.status == 503, "#{verb}: #{conn.status} #{conn.resp_body}"
      assert conn.resp_body =~ "plugin_unavailable"
    end
  end

  # The api node's capabilities name their paths; the router has to forward
  # each prefix by hand, and nothing else notices when one is left out. Read
  # from source: the gateway does not compile the api app.
  test "every path a capability names reaches the plugin node" do
    routes =
      Path.join(__DIR__, "../../../../api/lib/**/*.ex")
      |> Path.wildcard()
      |> Enum.flat_map(fn file ->
        Regex.scan(~r/\{:(get|post|put|patch|delete),\s*"([^"]+)"/, File.read!(file))
      end)

    assert routes != []

    unreached =
      for [_, method, path] <- routes,
          path = String.replace(path, ~r/:\w+/, "x"),
          method = String.to_existing_atom(method),
          conn = Router.call(conn(method, path), Router.init([])),
          # 429: feedback and join are held by their own limit first.
          conn.status not in [503, 429],
          do: "#{method} #{path} -> #{conn.status}"

    assert unreached == []
  end
end
