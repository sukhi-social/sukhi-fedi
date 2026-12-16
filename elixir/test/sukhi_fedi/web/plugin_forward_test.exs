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
end
