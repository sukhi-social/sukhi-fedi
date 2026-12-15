# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Web.Admin.GovTest do
  @moduledoc """
  `/admin` の各頁の上の一行(「gov に移りました」)。行き先の対応と、
  layout を描いたときに一行が出ること(EEx はリクエスト時に評価されるので、ここで一度描く)。
  """

  use ExUnit.Case, async: false

  alias SukhiFedi.Web.Admin.{Gov, Render}

  setup do
    old_gov = Application.get_env(:sukhi_fedi, :gov_url)
    old_domain = Application.get_env(:sukhi_fedi, :domain)

    on_exit(fn ->
      restore(:gov_url, old_gov)
      restore(:domain, old_domain)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:sukhi_fedi, key)
  defp restore(key, v), do: Application.put_env(:sukhi_fedi, key, v)

  test "GOV_URL が無ければ、DOMAIN の名前の頭に gov. を付ける(ポートは落とす)" do
    Application.delete_env(:sukhi_fedi, :gov_url)
    Application.put_env(:sukhi_fedi, :domain, "sukhi.social")
    assert Gov.url() == "https://gov.sukhi.social"

    Application.put_env(:sukhi_fedi, :domain, "localhost:4000")
    assert Gov.url() == "https://gov.localhost"
  end

  test "GOV_URL があれば、それ(終わりの / は落とす)" do
    Application.put_env(:sukhi_fedi, :gov_url, "https://admin.example.org/")
    assert Gov.url() == "https://admin.example.org"
  end

  test "頁ごとに、gov の同じ画面へ" do
    Application.put_env(:sukhi_fedi, :gov_url, "https://gov.example")

    assert Gov.moved("/admin") == {:screen, "https://gov.example/#/today"}
    assert Gov.moved("/admin/login") == {:screen, "https://gov.example/#/today"}
    assert Gov.moved("/admin/users") == {:screen, "https://gov.example/#/accounts"}
    assert Gov.moved("/admin/reports") == {:screen, "https://gov.example/#/reports"}
    assert Gov.moved("/admin/invite_codes") == {:screen, "https://gov.example/#/invites"}
    assert Gov.moved("/admin/announcements") == {:screen, "https://gov.example/#/announcements"}
    assert Gov.moved("/admin/instance_blocks") == {:screen, "https://gov.example/#/connect/blocks"}
    assert Gov.moved("/admin/bubble_instances") == {:screen, "https://gov.example/#/connect/bubble"}
    assert Gov.moved("/admin/relays") == {:screen, "https://gov.example/#/connect/relays"}
    assert Gov.moved("/admin/map_peers") == {:screen, "https://gov.example/#/connect/map"}
    assert Gov.moved("/admin/backfill") == {:not_yet, "https://gov.example/"}
  end

  test "数字の頁は gov に画面が無い。行き先は gov の入口" do
    Application.put_env(:sukhi_fedi, :gov_url, "https://gov.example")

    assert Gov.moved("/admin/pull_federation") == {:numbers, "https://gov.example/"}
    assert Gov.moved("/admin/system") == {:numbers, "https://gov.example/"}
    # 名前の頭が同じだけの頁は巻き込まない
    assert Gov.moved("/admin/usersx") == {:screen, "https://gov.example/#/today"}
  end

  defp layout(gov) do
    Render.render_template("_layout.html.eex",
      inner: "<p>本文</p>",
      page_title: "Users",
      admin: nil,
      current_path: "/admin/users",
      gov: gov,
      flash: %{}
    )
  end

  test "layout: 同じ画面への一行" do
    html = layout({:screen, "https://gov.example/#/accounts"})
    assert html =~ "gov に移りました"
    assert html =~ ~s(href="https://gov.example/#/accounts")
    assert html =~ "<p>本文</p>"
  end

  test "layout: 数字の頁は、読み先を書く" do
    html = layout({:numbers, "https://gov.example/"})
    assert html =~ ~s(href="https://gov.example/")
    assert html =~ "/api/admin/pull_federation"
  end

  test "layout: gov にまだ無い頁は、ここで見るように言う" do
    html = layout({:not_yet, "https://gov.example/"})
    assert html =~ "まだありません"
    refute html =~ "次のリリースで閉じます"
  end
end
