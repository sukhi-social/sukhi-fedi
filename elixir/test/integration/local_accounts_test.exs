# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.LocalAccountsTest do
  @moduledoc """
  Admin bootstrap + password change. Requires the test Postgres:

      docker compose -f docker-compose.test.yml up -d
      MIX_ENV=test mix ecto.migrate
      mix test --only integration
  """

  use SukhiFedi.IntegrationCase, async: false

  import Ecto.Query, only: [from: 2]

  @moduletag :integration

  alias SukhiFedi.{Accounts, LocalAccounts}

  describe "create_admin/3" do
    test "mints a local admin account that can authenticate" do
      name = "admin_#{System.unique_integer([:positive])}"

      assert {:ok, account} = LocalAccounts.create_admin(name, "long-enough-pass")
      assert account.is_admin
      assert is_nil(account.domain)
      assert is_binary(account.password_hash)

      assert {:ok, signed_in} = LocalAccounts.authenticate(name, "long-enough-pass")
      assert signed_in.id == account.id
    end

    test "rejects a password under the 8-byte floor" do
      name = "admin_#{System.unique_integer([:positive])}"
      assert {:error, :password_too_short} = LocalAccounts.create_admin(name, "short")
    end

    test "rejects a duplicate username" do
      name = "admin_#{System.unique_integer([:positive])}"
      assert {:ok, _} = LocalAccounts.create_admin(name, "long-enough-pass")
      assert {:error, {:validation, errors}} = LocalAccounts.create_admin(name, "long-enough-pass")
      assert Map.has_key?(errors, :username)
    end
  end

  describe "create_bot/2 + rotate_bot_token/2" do
    setup do
      {:ok, admin} =
        LocalAccounts.create_admin(
          "adm_#{System.unique_integer([:positive])}",
          "long-enough-pass"
        )

      %{admin: admin}
    end

    test "鍵一本だけの垢 ── パスワードもメールも無く、鍵でその垢に届く", %{admin: admin} do
      name = "bot_#{System.unique_integer([:positive])}"

      assert {:ok, %{account: bot, token: token}} =
               LocalAccounts.create_bot(admin.id, %{"username" => name, "display_name" => "しろの帳"})

      assert bot.is_bot
      refute bot.is_admin
      assert is_nil(bot.domain)
      assert is_nil(bot.password_hash)
      assert is_nil(bot.email)
      assert bot.display_name == "しろの帳"

      assert {:ok, %{account: %{id: id}, scopes: scopes}} = SukhiFedi.OAuth.verify_bearer(token)
      assert id == bot.id
      assert "write" in scopes

      # 画面の入り口は閉じている
      assert {:error, :invalid} = LocalAccounts.authenticate(name, "anything-at-all")

      # 誰が作ったか残る
      assert SukhiFedi.AccountRepo.exists?(
               from(a in SukhiFedi.Schema.AdminAudit,
                 where:
                   a.action == "bot_created" and a.admin_account_id == ^admin.id and
                     a.target_account_id == ^bot.id
               )
             )
    end

    test "取り替えると、古い鍵はその場で閉じ、新しい鍵だけが通る", %{admin: admin} do
      name = "bot_#{System.unique_integer([:positive])}"

      {:ok, %{account: bot, token: old}} =
        LocalAccounts.create_bot(admin.id, %{"username" => name})

      assert {:ok, %{token: new}} = LocalAccounts.rotate_bot_token(admin.id, bot.id)
      refute new == old

      assert {:error, :revoked} = SukhiFedi.OAuth.verify_bearer(old)
      assert {:ok, %{account: %{id: id}}} = SukhiFedi.OAuth.verify_bearer(new)
      assert id == bot.id
    end

    test "人の垢の鍵は、この口では取り替えられない", %{admin: admin} do
      assert {:error, :not_found} = LocalAccounts.rotate_bot_token(admin.id, admin.id)
    end

    test "同じ名前は断る", %{admin: admin} do
      name = "bot_#{System.unique_integer([:positive])}"
      assert {:ok, _} = LocalAccounts.create_bot(admin.id, %{"username" => name})

      assert {:error, {:validation, errors}} =
               LocalAccounts.create_bot(admin.id, %{"username" => name})

      assert Map.has_key?(errors, :username)
    end
  end

  describe "issue_bot_matrix_token/3" do
    setup do
      prev = Application.get_env(:sukhi_fedi, :matrix_configured)
      Application.put_env(:sukhi_fedi, :matrix_configured, true)

      on_exit(fn ->
        if is_nil(prev),
          do: Application.delete_env(:sukhi_fedi, :matrix_configured),
          else: Application.put_env(:sukhi_fedi, :matrix_configured, prev)
      end)

      {:ok, admin} =
        LocalAccounts.create_admin(
          "adm_#{System.unique_integer([:positive])}",
          "long-enough-pass"
        )

      name = "bot_#{System.unique_integer([:positive])}"
      {:ok, %{account: bot, token: mastodon}} =
        LocalAccounts.create_bot(admin.id, %{"username" => name})
      %{admin: admin, bot: bot, mastodon: mastodon}
    end

    test "端末を一つ名乗った Matrix の鍵が出て、Matrix の入口の形をしている", %{admin: admin, bot: bot} do
      assert {:ok, %{token: token, device_id: "LOKAWORLD01", user_id: user_id}} =
               LocalAccounts.issue_bot_matrix_token(admin.id, bot.id, %{"device_id" => "LOKAWORLD01"})

      assert user_id == SukhiFedi.Matrix.user_id(bot.username)

      assert {:ok, %{account: %{id: id}, scopes: scopes}} = SukhiFedi.OAuth.verify_bearer(token)
      assert id == bot.id
      assert "urn:matrix:client:api:*" in scopes
      assert "urn:matrix:client:device:LOKAWORLD01" in scopes
      refute "write" in scopes

      # 端末の一覧に、そのまま一つの端末として見える
      assert [%{app_name: app_name}] =
               SukhiFedi.OAuth.scoped_sessions(bot.id, "urn:matrix:client:device:")

      assert app_name == "bot-matrix:" <> bot.username

      assert SukhiFedi.AccountRepo.exists?(
               from(a in SukhiFedi.Schema.AdminAudit,
                 where:
                   a.action == "bot_matrix_token_issued" and a.admin_account_id == ^admin.id and
                     a.target_account_id == ^bot.id
               )
             )
    end

    test "同じ端末でもう一度頼むと、その端末の古い鍵だけ閉じる", %{admin: admin, bot: bot, mastodon: mastodon} do
      {:ok, %{token: old}} =
        LocalAccounts.issue_bot_matrix_token(admin.id, bot.id, %{"device_id" => "LOKAWORLD01"})

      {:ok, %{token: other}} =
        LocalAccounts.issue_bot_matrix_token(admin.id, bot.id, %{"device_id" => "LOKAWORLD02"})

      {:ok, %{token: new}} =
        LocalAccounts.issue_bot_matrix_token(admin.id, bot.id, %{"device_id" => "LOKAWORLD01"})

      assert {:error, :revoked} = SukhiFedi.OAuth.verify_bearer(old)
      assert {:ok, _} = SukhiFedi.OAuth.verify_bearer(new)
      assert {:ok, _} = SukhiFedi.OAuth.verify_bearer(other)
      assert {:ok, _} = SukhiFedi.OAuth.verify_bearer(mastodon)
    end

    test "同じ垢へ同時に頼んでも、Matrix のアプリは一つで、端末の生きた鍵も一つ", %{admin: admin, bot: bot} do
      tokens =
        1..4
        |> Enum.map(fn _ ->
          Task.async(fn ->
            LocalAccounts.issue_bot_matrix_token(admin.id, bot.id, %{"device_id" => "LOKAWORLD01"})
          end)
        end)
        |> Task.await_many(30_000)
        |> Enum.map(fn {:ok, %{token: token}} -> token end)

      assert 1 == Enum.count(tokens, &match?({:ok, _}, SukhiFedi.OAuth.verify_bearer(&1)))

      name = "bot-matrix:" <> bot.username

      assert [_] =
               SukhiFedi.AccountRepo.all(
                 from(a in SukhiFedi.Schema.OauthApp, where: a.name == ^name)
               )
    end

    test "端末を省くと sukhi が名前を決める", %{admin: admin, bot: bot} do
      assert {:ok, %{device_id: device_id}} = LocalAccounts.issue_bot_matrix_token(admin.id, bot.id, %{})
      assert Regex.match?(~r/\A[A-Za-z0-9\-._~]{10,}\z/, device_id)
    end

    test "Matrix の鍵が増えても、手だけの垢の鍵は取り替えられ、取り替えは全部閉じる",
         %{admin: admin, bot: bot} do
      {:ok, %{token: matrix}} = LocalAccounts.issue_bot_matrix_token(admin.id, bot.id, %{})
      assert {:ok, %{token: _}} = LocalAccounts.rotate_bot_token(admin.id, bot.id)
      assert {:error, :revoked} = SukhiFedi.OAuth.verify_bearer(matrix)
    end

    test "悪い端末名・人の垢・matrix が切れているときは断る", %{admin: admin, bot: bot} do
      assert {:error, {:validation, %{device_id: _}}} =
               LocalAccounts.issue_bot_matrix_token(admin.id, bot.id, %{"device_id" => "short"})

      assert {:error, {:validation, %{device_id: _}}} =
               LocalAccounts.issue_bot_matrix_token(admin.id, bot.id, %{"device_id" => "a b c d e f g h"})

      assert {:error, :not_found} = LocalAccounts.issue_bot_matrix_token(admin.id, admin.id, %{})

      Application.put_env(:sukhi_fedi, :matrix_configured, false)
      assert {:error, :matrix_disabled} = LocalAccounts.issue_bot_matrix_token(admin.id, bot.id, %{})
    end
  end

  describe "create/1 (signup)" do
    setup do
      SukhiFedi.Mailer.Capture.clear()
      issuer = "inv_#{System.unique_integer([:positive])}"
      {:ok, issuer} = LocalAccounts.create_admin(issuer, "long-enough-pass")
      {:ok, invite} = SukhiFedi.InviteCodes.issue(issuer.id)
      %{invite: invite.code, issuer: issuer}
    end

    defp proof_for(email) do
      :ok = SukhiFedi.Auth.EmailAuth.request_signup_code(email)
      %{body: body} = SukhiFedi.Mailer.Capture.last_to(email |> String.trim() |> String.downcase())
      [_, code] = Regex.run(~r/\n\s+(\d{6})\n/, body)
      {:ok, proof} = SukhiFedi.Auth.EmailAuth.confirm_signup_code(email, code)
      proof
    end

    defp signup_attrs(invite, overrides) do
      n = System.unique_integer([:positive])

      Map.merge(
        %{
          "username" => "signup_#{n}",
          "email_proof" => proof_for("signup_#{n}@example.test"),
          "invite_code" => invite
        },
        overrides
      )
    end


    # ── 招待してくれた人を、ひとつだけフォローする ────────────────────
    #
    # 繋がりのためでもあるけれど、本体は**招待した側への知らせ**。
    # コードを渡したあと、その人が来たのかどうか分かる道がこれまで無かった。
    # follow 通知なら、よその実装のアプリでもそのまま読める。

    defp follows?(follower, target_id) do
      uri = "https://#{SukhiFedi.Config.domain!()}/users/#{follower.username}"

      SukhiFedi.Repo.exists?(
        from f in SukhiFedi.Views.Follow,
          where: f.follower_uri == ^uri and f.followee_id == ^target_id
      )
    end

    test "入った人は、招待してくれた人をフォローしている", %{invite: invite, issuer: issuer} do
      {:ok, newcomer} = LocalAccounts.create(signup_attrs(invite, %{}))
      assert follows?(newcomer, issuer.id)
    end

    test "**片方向だけ** — 招待した側は、勝手にフォローバックしない", %{invite: invite, issuer: issuer} do
      # 繋がるかどうかは、招待した人が選ぶこと。
      {:ok, newcomer} = LocalAccounts.create(signup_attrs(invite, %{}))
      refute follows?(issuer, newcomer.id)
    end

    test "代理で出された招待は、その「誰か」を向く", %{issuer: issuer} do
      on_behalf = "onbehalf_#{System.unique_integer([:positive])}"
      {:ok, friend} = LocalAccounts.create_admin(on_behalf, "long-enough-pass")
      {:ok, inv} = SukhiFedi.InviteCodes.issue(issuer.id, on_behalf_of_id: friend.id)

      {:ok, newcomer} = LocalAccounts.create(signup_attrs(inv.code, %{}))

      # 発行したのは管理者でも、繋がるべき相手は名前を貸した人のほう。
      assert follows?(newcomer, friend.id)
      refute follows?(newcomer, issuer.id)
    end

    test "born passwordless with the proven address verified", %{invite: invite} do
      attrs = signup_attrs(invite, %{})

      assert {:ok, account} = LocalAccounts.create(attrs)
      assert account.email =~ "@example.test"
      assert %DateTime{} = account.email_verified_at
      assert is_nil(account.password_hash)

      # no password door…
      assert {:error, :invalid} = LocalAccounts.authenticate(account.username, "anything-here")
      # …but the email door is open from minute one
      assert %{id: id} = SukhiFedi.Auth.EmailAuth.login_account_by_email(account.email)
      assert id == account.id
    end

    test "the proof carries the normalized address", %{invite: invite} do
      email = "  Mixed.Case#{System.unique_integer([:positive])}@Example.TEST "
      attrs = signup_attrs(invite, %{"email_proof" => proof_for(email)})

      assert {:ok, account} = LocalAccounts.create(attrs)
      assert account.email == email |> String.trim() |> String.downcase()
    end

    test "a password may still be set at signup (legacy, optional)", %{invite: invite} do
      attrs = signup_attrs(invite, %{"password" => "long-enough-pass"})
      assert {:ok, account} = LocalAccounts.create(attrs)
      assert is_binary(account.password_hash)
      assert {:ok, _} = LocalAccounts.authenticate(account.username, "long-enough-pass")
    end

    test "a blank password means none, a short one is refused", %{invite: invite} do
      attrs = signup_attrs(invite, %{"password" => ""})
      assert {:ok, account} = LocalAccounts.create(attrs)
      assert is_nil(account.password_hash)

      issuer = "inv3_#{System.unique_integer([:positive])}"
      {:ok, issuer} = LocalAccounts.create_admin(issuer, "long-enough-pass")
      {:ok, invite2} = SukhiFedi.InviteCodes.issue(issuer.id)

      attrs = signup_attrs(invite2.code, %{"password" => "short"})
      assert {:error, :password_too_short} = LocalAccounts.create(attrs)
    end

    test "a missing or garbled proof is refused", %{invite: invite} do
      attrs = %{
        "username" => "noproof_#{System.unique_integer([:positive])}",
        "invite_code" => invite
      }

      assert {:error, :email_proof_invalid} = LocalAccounts.create(attrs)

      assert {:error, :email_proof_invalid} =
               LocalAccounts.create(Map.put(attrs, "email_proof", "garbage"))
    end

    # ── 招待コードを、必須ではなくする ────────────────────────────────
    #
    # natadeco のように、誰でも入れる場所のため。メールは残す ── アカウ
    # ントをなくしたとき、そこから帰ってこられるから。

    defp without_invite(fun) do
      Application.put_env(:sukhi_fedi, :invite_required, false)
      try do
        fun.()
      after
        Application.delete_env(:sukhi_fedi, :invite_required)
      end
    end

    test "門が開いているなら、コード無しで入れる" do
      without_invite(fn ->
        n = System.unique_integer([:positive])

        attrs = %{
          "username" => "open_#{n}",
          "email_proof" => proof_for("open_#{n}@example.test")
        }

        assert {:ok, account} = LocalAccounts.create(attrs)
        assert is_nil(account.domain)
        assert %DateTime{} = account.email_verified_at
      end)
    end

    test "門が開いていても、メールは要る" do
      without_invite(fn ->
        n = System.unique_integer([:positive])
        assert {:error, :email_proof_invalid} = LocalAccounts.create(%{"username" => "noml_#{n}"})
      end)
    end

    test "門が開いていても、渡されたコードはちゃんと使われる", %{invite: invite, issuer: issuer} do
      without_invite(fn ->
        {:ok, newcomer} = LocalAccounts.create(signup_attrs(invite, %{}))
        # 招待した人には、来たことが伝わってほしい。
        assert follows?(newcomer, issuer.id)
        # 一度きりのコードは、開いていても一度きり。
        assert {:error, :invite_used} = LocalAccounts.create(signup_attrs(invite, %{}))
      end)
    end

    test "門が閉じているなら、コード無しは断る" do
      n = System.unique_integer([:positive])

      assert {:error, :invite_missing} =
               LocalAccounts.create(%{
                 "username" => "closed_#{n}",
                 "email_proof" => proof_for("closed_#{n}@example.test")
               })
    end

    test "a verified address cannot be claimed twice", %{invite: invite} do
      email = "claimed_#{System.unique_integer([:positive])}@example.test"
      # two proofs up front — the second simulates a stale-but-valid one
      proof1 = proof_for(email)
      proof2 = proof_for(email)

      assert {:ok, _} = LocalAccounts.create(signup_attrs(invite, %{"email_proof" => proof1}))

      # a fresh code request now says taken…
      assert {:error, :email_taken} = SukhiFedi.Auth.EmailAuth.request_signup_code(email)

      # …and replaying the stale proof trips the unique index
      issuer = "inv2_#{System.unique_integer([:positive])}"
      {:ok, issuer} = LocalAccounts.create_admin(issuer, "long-enough-pass")
      {:ok, invite2} = SukhiFedi.InviteCodes.issue(issuer.id)

      assert {:error, {:validation, %{email: _}}} =
               LocalAccounts.create(signup_attrs(invite2.code, %{"email_proof" => proof2}))
    end
  end

  describe "set_initial_password/2 and remove_password/1" do
    setup do
      SukhiFedi.Mailer.Capture.clear()
      issuer = "inv_#{System.unique_integer([:positive])}"
      {:ok, issuer} = LocalAccounts.create_admin(issuer, "long-enough-pass")
      {:ok, invite} = SukhiFedi.InviteCodes.issue(issuer.id)
      {:ok, account} = LocalAccounts.create(signup_attrs(invite.code, %{}))
      %{account: account}
    end

    test "a passwordless account can gain a password, once", %{account: account} do
      assert {:error, :password_too_short} = LocalAccounts.set_initial_password(account, "short")
      assert {:ok, with_pw} = LocalAccounts.set_initial_password(account, "first-password")
      assert {:ok, _} = LocalAccounts.authenticate(account.username, "first-password")

      # with a hash in place, the no-questions-asked door closes
      assert {:error, :has_password} =
               LocalAccounts.set_initial_password(with_pw, "other-password")
    end

    test "removing the password keeps the email door open", %{account: account} do
      {:ok, with_pw} = LocalAccounts.set_initial_password(account, "first-password")

      assert {:ok, without} = LocalAccounts.remove_password(with_pw)
      assert is_nil(without.password_hash)
      assert {:error, :invalid} = LocalAccounts.authenticate(account.username, "first-password")
      assert %{} = SukhiFedi.Auth.EmailAuth.login_account_by_email(account.email)
    end

    test "an account without a verified email cannot drop its password" do
      name = "noemail_#{System.unique_integer([:positive])}"
      {:ok, admin} = LocalAccounts.create_admin(name, "long-enough-pass")
      assert {:error, :no_verified_email} = LocalAccounts.remove_password(admin)
    end
  end

  describe "change_password/3" do
    setup do
      name = "user_#{System.unique_integer([:positive])}"
      {:ok, account} = LocalAccounts.create_admin(name, "original-pass")
      %{account: account, name: name}
    end

    test "swaps the password when the current one matches", %{account: account, name: name} do
      assert {:ok, _} = LocalAccounts.change_password(account, "original-pass", "brand-new-pass")

      assert {:error, :invalid} = LocalAccounts.authenticate(name, "original-pass")
      assert {:ok, _} = LocalAccounts.authenticate(name, "brand-new-pass")
    end

    test "revokes the account's OAuth tokens too (C5)", %{account: account} do
      # Insert the app row directly (no register_app side effects) — we only
      # need a valid app_id FK for the token.
      app =
        SukhiFedi.AccountRepo.insert!(%SukhiFedi.Schema.OauthApp{
          client_id: "c_#{System.unique_integer([:positive])}",
          client_secret_hash: "x",
          name: "pwchg",
          redirect_uri: "urn:ietf:wg:oauth:2.0:oob",
          scopes: "read"
        })

      {:ok, tok} =
        %SukhiFedi.Schema.OauthAccessToken{}
        |> SukhiFedi.Schema.OauthAccessToken.changeset(%{
          token_hash: "th_#{System.unique_integer([:positive])}",
          scopes: "read",
          app_id: app.id,
          account_id: account.id
        })
        |> SukhiFedi.AccountRepo.insert()

      assert is_nil(tok.revoked_at)

      assert {:ok, _} = LocalAccounts.change_password(account, "original-pass", "brand-new-pass")

      assert SukhiFedi.AccountRepo.get(SukhiFedi.Schema.OauthAccessToken, tok.id).revoked_at != nil
    end

    test "rejects a wrong current password", %{account: account, name: name} do
      assert {:error, :invalid_current} =
               LocalAccounts.change_password(account, "wrong-pass", "brand-new-pass")

      # unchanged — the original still works
      assert {:ok, _} = LocalAccounts.authenticate(name, "original-pass")
    end

    test "enforces the 8-byte floor on the new password", %{account: account} do
      assert {:error, :password_too_short} =
               LocalAccounts.change_password(account, "original-pass", "short")
    end

    test "revokes every session on success", %{account: account} do
      {:ok, token} = LocalAccounts.create_session(account)
      assert %{id: id} = Accounts.get_account_by_session_token(token)
      assert id == account.id

      assert {:ok, _} = LocalAccounts.change_password(account, "original-pass", "brand-new-pass")

      # the old session no longer resolves to an account
      assert is_nil(Accounts.get_account_by_session_token(token))
    end

    test "leaves sessions intact when the current password is wrong", %{account: account} do
      {:ok, token} = LocalAccounts.create_session(account)

      assert {:error, :invalid_current} =
               LocalAccounts.change_password(account, "wrong-pass", "brand-new-pass")

      assert %{id: id} = Accounts.get_account_by_session_token(token)
      assert id == account.id
    end
  end

  # ── 入場の鍵(docs/JOIN.md): 迎えのメールのリンク ────────────────────
  #
  # 門が閉じていても、鍵があれば入れる。鍵は一度きりで、登録が転んだら
  # 使い切らない(アカウントを作るのと同じ transaction で使うから)。

  describe "create/1 with an entry key" do
    setup do
      SukhiFedi.Mailer.Capture.clear()
      n = System.unique_integer([:positive])
      email = "applicant_#{n}@example.test"

      {:ok, %{claim: claim, application: app}} =
        SukhiFedi.JoinApplications.submit(%{"email" => email, "lang" => "ja"})

      {:ok, _} = SukhiFedi.JoinApplications.received(claim)
      {:ok, _} = SukhiFedi.JoinApplications.welcome(app.receipt, nil, "019a0000-0000-7000-8000-0000ffffffff")

      %{body: body} = SukhiFedi.Mailer.Capture.last_to(email)
      [_, key] = Regex.run(~r{/welcome/([A-Za-z0-9_-]+)}, body)
      %{key: key}
    end

    defp entry_attrs(key, overrides \\ %{}) do
      n = System.unique_integer([:positive])

      Map.merge(
        %{
          "username" => "entry_#{n}",
          "email_proof" => proof_for("entry_#{n}@example.test"),
          "entry_key" => key
        },
        overrides
      )
    end

    test "門が閉じていても、鍵があれば入れる", %{key: key} do
      assert SukhiFedi.Config.invite_required?()
      assert {:ok, account} = LocalAccounts.create(entry_attrs(key))
      assert is_nil(account.domain)
    end

    test "鍵は一度きり", %{key: key} do
      assert {:ok, _} = LocalAccounts.create(entry_attrs(key))
      assert {:error, :entry_used} = LocalAccounts.create(entry_attrs(key))
    end

    test "登録が転んだら、鍵は使い切らない", %{key: key} do
      # the mailbox proof is missing: no account, and the key is still good
      assert {:error, :email_proof_invalid} =
               LocalAccounts.create(%{"username" => "nokey_proof", "entry_key" => key})

      assert :ok = SukhiFedi.JoinApplications.entry_status(key)
      assert {:ok, _} = LocalAccounts.create(entry_attrs(key))
    end

    test "でたらめな鍵は、門が閉じていても開けない" do
      assert {:error, :entry_invalid} = LocalAccounts.create(entry_attrs("nope"))
    end

    test "期限を過ぎた鍵は使えない", %{key: key} do
      late = DateTime.add(DateTime.utc_now(), 15 * 24 * 3600, :second)
      assert {:error, :expired} = SukhiFedi.JoinApplications.consume_entry(key, late)
    end
  end
end
