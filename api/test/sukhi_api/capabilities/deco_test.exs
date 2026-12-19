# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.DecoTest do
  @moduledoc """
  natadeco の板の口。gateway は差し替えて、ここで見るのは
  「どの道が、どの呼び出しに落ちるか」と「返る形」だけ。
  """

  use ExUnit.Case, async: false

  alias SukhiApi.Router

  defmodule FakeRpc do
    def call(mod, fun, args), do: call(mod, fun, args, 5_000)

    def call(SukhiFedi.Addons.Deco, fun, args, _t) do
      table = Application.get_env(:sukhi_api, :fake_deco, %{})

      case Map.get(table, {fun, args}, :not_configured) do
        :not_configured ->
          # どの呼び出しが来たのか、落ちたときに分かるように残す。
          Application.put_env(:sukhi_api, :deco_last_call, {fun, args})
          {:error, :not_connected}

        v ->
          {:ok, v}
      end
    end

    def call(SukhiFedi.OAuth, fun, _args, _t) do
      table = Application.get_env(:sukhi_api, :fake_oauth, %{})

      case Map.get(table, fun, :not_configured) do
        :not_configured -> {:error, :not_connected}
        v -> {:ok, v}
      end
    end

    def call(_, _, _, _), do: {:error, :not_connected}
  end

  @viewer %{id: 7, username: "alice", display_name: "A", summary: "", is_admin: false}
  @admin %{id: 9, username: "shiro", display_name: "shiro", summary: "", is_admin: true}

  @deco %{id: 1, slug: "hinata", name: "ひなた板", description: nil, post_count: 2}
  @post %{
    id: 42,
    deco_id: 1,
    title: "はじめまして",
    content_html: "<p>こんにちは</p>",
    author: %{
      username: "alice",
      acct: "alice",
      display_name: "アリス",
      avatar_url: nil
    },
    reply_count: 0
  }

  setup do
    prev = %{
      rpc: Application.get_env(:sukhi_api, :gateway_rpc_impl),
      addons: Application.get_env(:sukhi_api, :enabled_addons),
      deco: Application.get_env(:sukhi_api, :fake_deco),
      oauth: Application.get_env(:sukhi_api, :fake_oauth)
    }

    Application.put_env(:sukhi_api, :gateway_rpc_impl, FakeRpc)
    Application.put_env(:sukhi_api, :enabled_addons, :all)
    Application.put_env(:sukhi_api, :fake_deco, %{})

    Application.put_env(:sukhi_api, :fake_oauth, %{
      verify_bearer:
        {:ok,
         %{
           account: @viewer,
           app: %{id: 1, name: "x"},
           # web-natadeco が実際に取るのは `read write push`。umbrella が
           # `read:*` / `write:*` を包む（router の check_scope/2）。
           scopes: ["read", "write"]
         }}
    })

    on_exit(fn ->
      restore(:gateway_rpc_impl, prev.rpc)
      restore(:enabled_addons, prev.addons)
      restore(:fake_deco, prev.deco)
      restore(:fake_oauth, prev.oauth)
      Application.delete_env(:sukhi_api, :deco_last_call)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:sukhi_api, key)
  defp restore(key, v), do: Application.put_env(:sukhi_api, key, v)

  defp get(path) do
    [p, q] =
      case String.split(path, "?", parts: 2) do
        [p] -> [p, nil]
        [p, q] -> [p, q]
      end

    Router.handle(%{method: "GET", path: p, query: q, headers: []})
  end

  defp get_as_viewer(path) do
    Router.handle(%{
      method: "GET",
      path: path,
      query: nil,
      headers: [{"authorization", "Bearer t"}]
    })
  end

  defp post(path, body) do
    Router.handle(%{
      method: "POST",
      path: path,
      headers: [{"authorization", "Bearer t"}, {"content-type", "application/json"}],
      body: JSON.encode!(body)
    })
  end

  defp delete(path) do
    Router.handle(%{method: "DELETE", path: path, headers: [{"authorization", "Bearer t"}]})
  end

  defp put(path, body) do
    Router.handle(%{
      method: "PUT",
      path: path,
      headers: [{"authorization", "Bearer t"}, {"content-type", "application/json"}],
      body: JSON.encode!(body)
    })
  end

  defp patch(path, body) do
    Router.handle(%{
      method: "PATCH",
      path: path,
      headers: [{"authorization", "Bearer t"}, {"content-type", "application/json"}],
      body: JSON.encode!(body)
    })
  end

  defp stub(pairs), do: Application.put_env(:sukhi_api, :fake_deco, Map.new(pairs))

  describe "見た・知らせかた" do
    test "一覧は viewer を渡す ── 印が付くのはそのため" do
      stub([{{:list_decos, [7]}, {:ok, [@deco]}}])

      {:ok, resp} = get_as_viewer("/api/v1/deco")
      assert resp.status == 200
    end

    test "読む人が居なければ nil のまま（並びは変わらない）" do
      stub([{{:list_decos, [nil]}, {:ok, [@deco]}}])

      {:ok, resp} = get("/api/v1/deco")
      assert resp.status == 200
    end

    test "見た・知らせかた は、それぞれの口に落ちる" do
      stub([
        {{:seen, [@viewer, "hinata"]}, {:ok, %{seen: true}}},
        {{:set_notify, [@viewer, "hinata", "all"]}, {:ok, %{notify: "all"}}}
      ])

      {:ok, seen} = post("/api/v1/deco/hinata/seen", %{})
      assert seen.status == 200

      {:ok, notify} = put("/api/v1/deco/hinata/notify", %{notify: "all"})
      assert notify.status == 200
    end
  end

  describe "話す板の流れ" do
    test "/flow は自分の口に落ちる" do
      stub([{{:list_flow, ["hinata", []]}, {:ok, [@post]}}])

      {:ok, resp} = get("/api/v1/deco/hinata/flow")
      assert resp.status == 200
      assert [%{"id" => 42}] = JSON.decode!(resp.body)
    end

    test "before_id / since_id / limit が opts に乗る(id は UUID の文字列のまま)" do
      stub([
        {{:list_flow, ["hinata", [since_id: "01939e80-0000-7000-8000-000000000005", before_id: "01939e80-0000-7000-8000-000000000009", limit: 20]]}, {:ok, []}}
      ])

      {:ok, resp} = get("/api/v1/deco/hinata/flow?limit=20&before_id=01939e80-0000-7000-8000-000000000009&since_id=01939e80-0000-7000-8000-000000000005")
      assert resp.status == 200
    end
  end

  describe "隠れた板は作れない" do
    # 読む口には scope を付けない。付けた瞬間、板は「入っている人だけの
    # 場所」になる ── natadeco の板はそうではない。gateway 側の同じ
    # 約束は test/integration/deco_test.exs の同名の describe に。
    test "板の中は、トークン無しで読める" do
      stub([{{:list_posts, ["hinata", []]}, {:ok, [@post]}}])

      {:ok, resp} = get("/api/v1/deco/hinata/posts")
      assert resp.status == 200
    end

    test "一件も、トークン無しで読める" do
      stub([{{:get_post, ["42", nil]}, {:ok, @post}}])

      {:ok, resp} = get("/api/v1/deco/posts/42")
      assert resp.status == 200
    end
  end

  describe "読む（入っている人）" do
    # リアクションの `me`(自分が押したか)は viewer が要る。読むのは誰でも
    # なので居ないこともあるが、居るときは gateway まで届いていないと、
    # 押したはずのものが押していない顔で返ってくる。
    test "一件読むと、viewer の id が gateway に渡る" do
      stub([{{:get_post, ["42", 7]}, {:ok, @post}}])

      {:ok, resp} = get_as_viewer("/api/v1/deco/posts/42")
      assert resp.status == 200
    end

    test "板を読むと、viewer の id が opts に乗る" do
      stub([{{:list_posts, ["hinata", [viewer_id: 7]]}, {:ok, [@post]}}])

      {:ok, resp} = get_as_viewer("/api/v1/deco/hinata/posts")
      assert resp.status == 200
    end
  end

  describe "読む（誰でも）" do
    test "板の一覧はトークン無しで読める" do
      stub([{{:list_decos, [nil]}, [@deco]}])

      {:ok, resp} = get("/api/v1/deco")
      assert resp.status == 200
      assert [%{"slug" => "hinata"}] = JSON.decode!(resp.body)
    end

    test "板一枚" do
      stub([{{:get_deco, ["hinata"]}, {:ok, @deco}}])

      {:ok, resp} = get("/api/v1/deco/hinata")
      assert resp.status == 200
      assert %{"name" => "ひなた板"} = JSON.decode!(resp.body)
    end

    test "無い板は 404" do
      stub([{{:get_deco, ["nowhere"]}, {:error, :not_found}}])

      {:ok, resp} = get("/api/v1/deco/nowhere")
      assert resp.status == 404
    end

    test "板の投稿一覧" do
      stub([{{:list_posts, ["hinata", []]}, {:ok, [@post]}}])

      {:ok, resp} = get("/api/v1/deco/hinata/posts")
      assert resp.status == 200
      assert [%{"id" => 42}] = JSON.decode!(resp.body)
    end

    test "before_id は文字列のまま、limit は数として渡る（ゴミは落とす）" do
      stub([{{:list_posts, ["hinata", [before_id: "01939e80-0000-7000-8000-000000000099", limit: 10]]}, {:ok, []}}])
      {:ok, resp} = get("/api/v1/deco/hinata/posts?limit=10&before_id=01939e80-0000-7000-8000-000000000099")
      assert resp.status == 200

      stub([{{:list_posts, ["hinata", []]}, {:ok, []}}])
      {:ok, resp} = get("/api/v1/deco/hinata/posts?limit=あ&before_id=")
      assert resp.status == 200
    end

    test "before_activity_at は日時として渡る（動きのあった順の続き）" do
      stub([
        {{:list_posts,
          ["hinata", [before_activity_at: ~U[2026-08-20 12:00:00Z], before_id: "01939e80-0000-7000-8000-000000000099"]]},
         {:ok, []}}
      ])

      {:ok, resp} =
        get("/api/v1/deco/hinata/posts?before_id=01939e80-0000-7000-8000-000000000099&before_activity_at=2026-08-20T12:00:00Z")

      assert resp.status == 200

      # 壊れた日時は落とす
      stub([{{:list_posts, ["hinata", [before_id: "01939e80-0000-7000-8000-000000000099"]]}, {:ok, []}}])
      {:ok, resp} = get("/api/v1/deco/hinata/posts?before_id=01939e80-0000-7000-8000-000000000099&before_activity_at=not-a-date")
      assert resp.status == 200
    end

    # ここが取り違えやすいところ。`posts` を板の名前と読んでしまうと、
    # 一件を開く道が板の道に吸われる。
    test "/deco/posts/:id は、slug が posts の板とは読まれない" do
      stub([{{:get_post, ["42", nil]}, {:ok, @post}}])

      {:ok, resp} = get("/api/v1/deco/posts/42")
      assert resp.status == 200
      assert %{"author" => %{"acct" => "alice"}} = JSON.decode!(resp.body)
    end
  end

  describe "書く（ログインしている人）" do
    test "板に一件" do
      stub([{{:post, [@viewer, "hinata", %{"title" => "題", "status" => "本文"}]}, {:ok, @post}}])

      {:ok, resp} = post("/api/v1/deco/hinata/posts", %{title: "題", status: "本文"})
      assert resp.status == 201
    end

    test "ぶら下げる" do
      stub([{{:reply, [@viewer, "42", %{"status" => "うんうん"}]}, {:ok, @post}}])

      {:ok, resp} = post("/api/v1/deco/posts/42/replies", %{status: "うんうん"})
      assert resp.status == 201
    end

    test "自分の投稿を直す" do
      stub([{{:update_post, [@viewer, "42", %{"status" => "なおした"}]}, {:ok, @post}}])

      {:ok, resp} = patch("/api/v1/deco/posts/42", %{status: "なおした"})
      assert resp.status == 200
    end

    test "他人の投稿は 403" do
      stub([{{:update_post, [@viewer, "42", %{"status" => "のっとった"}]}, {:error, :forbidden}}])

      {:ok, resp} = patch("/api/v1/deco/posts/42", %{status: "のっとった"})
      assert resp.status == 403
      assert %{"error" => "forbidden"} = JSON.decode!(resp.body)
    end

    test "無い投稿を直そうとすると 404" do
      stub([{{:update_post, [@viewer, "999", %{"status" => "…"}]}, {:error, :not_found}}])

      {:ok, resp} = patch("/api/v1/deco/posts/999", %{status: "…"})
      assert resp.status == 404
    end

    test "自分の投稿を消す" do
      stub([{{:delete_post, [@viewer, "42"]}, :ok}])

      {:ok, resp} = delete("/api/v1/deco/posts/42")
      assert resp.status == 204
    end

    test "他人の投稿は消せない ── 403" do
      stub([{{:delete_post, [@viewer, "42"]}, {:error, :forbidden}}])

      {:ok, resp} = delete("/api/v1/deco/posts/42")
      assert resp.status == 403
      assert %{"error" => "forbidden"} = JSON.decode!(resp.body)
    end

    test "無い投稿を消そうとすると 404" do
      stub([{{:delete_post, [@viewer, "999"]}, {:error, :not_found}}])

      {:ok, resp} = delete("/api/v1/deco/posts/999")
      assert resp.status == 404
    end

    test "板を立てるのは admin だけ" do
      Application.put_env(:sukhi_api, :fake_oauth, %{
        verify_bearer:
          {:ok, %{account: @admin, app: %{id: 1, name: "x"}, scopes: ["write:statuses"]}}
      })

      stub([
        {{:create_deco, [@admin, %{"slug" => "hinata", "name" => "ひなた板"}]}, {:ok, @deco}}
      ])

      {:ok, resp} = post("/api/v1/deco", %{slug: "hinata", name: "ひなた板"})
      assert resp.status == 201
    end

    test "admin でなければ 403(トークンは有効でも)" do
      {:ok, resp} = post("/api/v1/deco", %{slug: "hinata", name: "ひなた板"})
      assert resp.status == 403
      assert %{"error" => "admin_required"} = JSON.decode!(resp.body)
    end

    test "板の名前を変えるのは admin だけ" do
      Application.put_env(:sukhi_api, :fake_oauth, %{
        verify_bearer:
          {:ok, %{account: @admin, app: %{id: 1, name: "x"}, scopes: ["write:statuses"]}}
      })

      stub([
        {{:rename_deco, ["hinata", %{"name" => "ひなたの板", "name_i18n" => %{"ko" => "히나타"}}]},
         {:ok, %{@deco | name: "ひなたの板"}}}
      ])

      # slug を混ぜても gateway には渡らない(名前だけの口)
      {:ok, resp} =
        patch("/api/v1/deco/hinata", %{name: "ひなたの板", name_i18n: %{ko: "히나타"}, slug: "x"})

      assert resp.status == 200
      assert %{"name" => "ひなたの板"} = JSON.decode!(resp.body)
    end

    test "名前を変えるのも admin でなければ 403" do
      {:ok, resp} = patch("/api/v1/deco/hinata", %{name: "x"})
      assert resp.status == 403
    end

    test "板の #タグ は、トークン無しで読める" do
      stub([{{:list_tags, ["hinata"]}, {:ok, [%{name: "散歩", count: 2}]}}])

      {:ok, resp} = get("/api/v1/deco/hinata/tags")
      assert resp.status == 200
      assert [%{"name" => "散歩", "count" => 2}] = JSON.decode!(resp.body)
    end

    test "?tag= は opts に乗る(投稿一覧も流れも)" do
      stub([
        {{:list_posts, ["hinata", [tag: "散歩"]]}, {:ok, [@post]}},
        {{:list_flow, ["hinata", [tag: "散歩"]]}, {:ok, [@post]}}
      ])

      {:ok, a} = get("/api/v1/deco/hinata/posts?tag=%E6%95%A3%E6%AD%A9")
      {:ok, b} = get("/api/v1/deco/hinata/flow?tag=%E6%95%A3%E6%AD%A9")
      assert a.status == 200
      assert b.status == 200
    end

    test "板を畳むのも admin だけ" do
      Application.put_env(:sukhi_api, :fake_oauth, %{
        verify_bearer:
          {:ok, %{account: @admin, app: %{id: 1, name: "x"}, scopes: ["write:statuses"]}}
      })

      stub([{{:delete_deco, ["hinata"]}, :ok}])

      {:ok, resp} = delete("/api/v1/deco/hinata")
      assert resp.status == 204
    end

    test "畳むのも admin でなければ 403" do
      {:ok, resp} = delete("/api/v1/deco/hinata")
      assert resp.status == 403
      assert %{"error" => "admin_required"} = JSON.decode!(resp.body)
    end

    test "無い板を畳もうとすると 404" do
      Application.put_env(:sukhi_api, :fake_oauth, %{
        verify_bearer:
          {:ok, %{account: @admin, app: %{id: 1, name: "x"}, scopes: ["write:statuses"]}}
      })

      stub([{{:delete_deco, ["no-such-slug"]}, {:error, :not_found}}])

      {:ok, resp} = delete("/api/v1/deco/no-such-slug")
      assert resp.status == 404
    end

    test "名前が使えなければ 422（どこが駄目かも返す）" do
      Application.put_env(:sukhi_api, :fake_oauth, %{
        verify_bearer:
          {:ok, %{account: @admin, app: %{id: 1, name: "x"}, scopes: ["write:statuses"]}}
      })

      stub([
        {{:create_deco, [@admin, %{"slug" => "posts", "name" => "板"}]},
         {:error, {:validation, %{slug: ["は予約されています"]}}}}
      ])

      {:ok, resp} = post("/api/v1/deco", %{slug: "posts", name: "板"})
      assert resp.status == 422
      assert %{"error" => "validation", "detail" => %{"slug" => _}} = JSON.decode!(resp.body)
    end

    test "トークン無しでは書けない" do
      {:ok, resp} =
        Router.handle(%{
          method: "POST",
          path: "/api/v1/deco/hinata/posts",
          headers: [{"content-type", "application/json"}],
          body: JSON.encode!(%{status: "本文"})
        })

      assert resp.status == 401
    end
  end

  describe "板の上に、書いた人が出る" do
    test "表示名と acct が、そのまま返る" do
      stub([{{:get_post, ["42", nil]}, {:ok, @post}}])

      {:ok, resp} = get("/api/v1/deco/posts/42")
      body = JSON.decode!(resp.body)

      assert %{"display_name" => "アリス", "acct" => "alice"} = body["author"]
    end
  end

  describe "知らせる" do
    test "一言を添えて知らせる ── たたまれたかが返る" do
      stub([{{:report_post, [@viewer, "42", "気になって"]}, {:ok, %{folded: true}}}])

      {:ok, resp} = post("/api/v1/deco/posts/42/report", %{comment: "気になって"})
      assert resp.status == 200
      assert %{"folded" => true} = JSON.decode!(resp.body)
    end

    test "一言が無ければ nil で渡す" do
      stub([{{:report_post, [@viewer, "42", nil]}, {:ok, %{folded: false}}}])

      {:ok, resp} = post("/api/v1/deco/posts/42/report", %{})
      assert resp.status == 200
    end

    test "自分の投稿には 403" do
      stub([{{:report_post, [@viewer, "42", nil]}, {:error, :forbidden}}])

      {:ok, resp} = post("/api/v1/deco/posts/42/report", %{})
      assert resp.status == 403
    end
  end
end
