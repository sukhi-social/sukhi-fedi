<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
# 管理ページを gov.sukhi.social にまとめるプラン

**意図:** 管理する人の入口を、gov.sukhi.social(web-gov)ひとつにする。いま三か所に分かれている画面と認証を、ひとつの道と、ひとつの確かめにそろえる。
**読む人の困りごと(仮説):** 申し込みは gov、通報やブロックは sukhi.social/admin、フィードバックは画面が無い。どこで何をするのか、人に説明できない。そして、入口ごとに「管理する人か」を別々に確かめているので、片方だけ緩むことがある。

> 状態: **プランのみ。** コードはまだ変えていない。決めたいことは §6 に、選択肢と推しをつけて並べた。

## 1. いま、どこに何があるか

管理の入口は三つ。中で呼んでいる文脈モジュール(`Addons.Moderation`、`Accounts`、`Announcements` …)は同じで、**表面と認証だけが分かれている**。

### 1a. gateway の `/admin`(EEx、サーバーで描く)

- 場所: `elixir/lib/sukhi_fedi/web/admin/*`、`elixir/priv/admin_templates/*`。`Web.Router` が `forward "/admin"`。
- 認証: `/admin/login` にベアラートークンを貼る → 署名つき cookie(`_sukhi_admin_session`)に入れる → 毎回 `OAuth.verify_bearer/1` と `is_admin` を確かめる(`Admin.Auth`)。
- 入り方: 段 4 からは、web-next の「設定 → 管理」は gov へのリンク。段 4 までは、この欄(`web-next/server/routes/settings.ts` の `POST /settings/admin`)が、**その人のふだんのトークン**(`read write push`)を `/admin/login` に代わりに貼り、返ってきた cookie をブラウザに渡していた。
- 画面:

| 画面 | パス | できること |
| --- | --- | --- |
| ダッシュボード | `/admin`、`/admin/activity` | 人数・停止中・未処理の通報・ブロック数、pull 連合の 24 時間、メンテナンスの進み具合(htmx で数秒ごと) |
| 利用者 | `/admin/users` | 一覧、停止・解除、バッジ(roles) |
| 通報 | `/admin/reports` | 一覧、解決 |
| 招待コード | `/admin/invite_codes` | 一覧、発行 |
| お知らせ | `/admin/announcements` | 作る・直す・出す・引っ込める・消す |
| インスタンスのブロック | `/admin/instance_blocks` | 一覧、ブロック、解除 |
| bubble | `/admin/bubble_instances` | 一覧、足す、外す |
| リレー | `/admin/relays` | 一覧、購読、解除 |
| 地図のピア | `/admin/map_peers` | 一覧、足す、外す |
| pull 連合 | `/admin/pull_federation`(`.json` も) | 数字を読む |
| システム | `/admin/system`、`/admin/system/sample` | 更新の状態、メトリクス、WT リレー |
| backfill | `/admin/backfill` | 進み具合を読む |

### 1b. api ノードの `/api/admin/*` と `/api/v1/admin/*`(JSON)

- 場所: `api/lib/sukhi_api/capabilities/admin*.ex`、`feedback.ex`。gateway が `match "/api/admin/*_"` で api ノードへ流す。
- 認証: ルーターが `admin:read` / `admin:write` の scope を確かめ、各ハンドラの先頭で `AdminAuth.require_admin/1` が `is_admin` を確かめる。
- `admin:*` の scope は `OAuth.check_admin_scope/3` が「admin のアカウント、かつ admin が持つアプリ」にだけ出す。web-next の cookie セッションは `read write push` しか持たない(`SukhiApi.Router` の `@cookie_scopes`)ので、cookie からは乗れない。
- 口: accounts(一覧・詳細・停止・解除・promote/demote・roles)、reports、domain_blocks、announcements、stats、emojis(取り込み)、delivery_suspensions、join_applications、`/api/v1/admin/feedback`。

### 1c. web-gov(gov.sukhi.social)

- 場所: `web-gov/`(静的な Svelte 5)、`infra/nginx/sukhi-gov.conf`、手順は `docs/JOIN.md` の web-gov の節。
- 認証: OAuth 認可コード + PKCE、公開クライアント。scope は `admin:read admin:write`。トークンはタブの `sessionStorage` だけ。リフレッシュなし。
- 画面: 窓口(だれでも読める)、申し込み(迎える・見送る)、配送のお休み(無視する・やめる)。
- 置き方: 手で `pnpm build`(`VITE_CLIENT_ID` を焼き込む)→ `/srv/sukhi-gov` にコピー。CI は無い。

### 1d. 管理の画面が無いもの

- `/api/v1/admin/feedback`: 口はあるが、どの画面からも呼ばれていない。
- `/api/admin/emojis`: 口だけ。ふだんは mix タスク(`sukhi.emoji.add`)で、これはリリースに無い。
- 板(natadeco の deco)とボット(`/api/v1/sukhi/bots`)は「write scope + admin」。板は natadeco の頁の中で操作している。これは**その場の操作**なので、gov には移さない(§3)。
- サーバーの運用(更新、戻す、メンテナンス・スクリプトの実行)は `docs/SERVER_SHELL.md` の `sukhi` シェルの担当(設計のみ)。そこでは `/admin` を「表示専用として残す」と書いてある。

## 2. 気になったこと(統合の理由)

1. **「管理する人か」の確かめが二か所にある。** `Admin.Auth.current_admin/1` と、ルーターの scope + `AdminAuth`。CODE_STYLE の「一か所で確かめる」に合わない。
2. **`/admin` は `admin:*` の scope を見ていない。** admin のアカウントのトークンなら、scope が `read write` でも通る。web-next の橋渡しは、まさにそのトークンを使っている。`check_admin_scope` で `admin:*` を絞っている意味が、`/admin` では消えている。
3. **管理用の cookie が sukhi.social の origin にある。** ふだんの頁と同じ origin なので、そちらで何かあったとき、管理の力まで届きうる。gov は origin が別で、トークンはタブの中だけ。
4. **口と画面がずれている。** `/admin` にしか無い機能(招待コード、リレー、bubble、地図のピア、数字の画面)と、口にしか無い機能(フィードバック、絵文字、promote/demote)がある。
5. **お知らせの変更に、だれがやったかが残らない。** `Announcements.create/update/delete` は admin の id を受け取らず、`admin_audits` に書かない(ほかの管理操作は書く)。

## 3. 統合後の形

```
 管理する人 ──▶ gov.sukhi.social(静的な web-gov、origin は別)
                    │  OAuth + PKCE、scope は admin:read / admin:write
                    ▼
             sukhi.social の /api/admin/*(api ノード)
                    │  「admin:* なら is_admin」を、ルーターで一回だけ
                    ▼
             文脈モジュール(Moderation, Accounts, Announcements, Relays …)
                    │  変更は admin_audits に

 運用する人 ──▶ sukhi シェル(SERVER_SHELL.md、別の線。gov からは呼ばない)
```

- **入口は gov だけ。** gateway の `/admin` は最後に閉じる(§4 の段 5)。
- **口は `/api/admin/*` だけ。** 新しい口もここに足す。`/api/v1/admin/feedback` は `/api/admin/feedback` に寄せる(古い道はしばらく残す)。
- **確かめは一か所。** `admin:*` の scope を要る口では、ルーターが scope と一緒に `is_admin` を確かめる。ハンドラごとの `AdminAuth.require_admin/1` は消す。
- **その場の操作はその場に。** natadeco の板の操作、ボットの発行は、いまのまま(write scope + admin)。管理画面に集めると、文脈から離れて使いにくくなる。
- **サーバーの運用は gov に入れない。** gov は人と連合のことを決める所。更新・戻す・スクリプトの実行は `sukhi` シェル。gov は進み具合を**読むだけ**。

### gov の棚(案)

いまの「迎える」「守る」の言い回しに合わせて:

| 棚 | 画面 | 口 |
| --- | --- | --- |
| 迎える | 申し込み(あり)、招待コード | join_applications(あり)、invite_codes(新) |
| 見守る | 通報、利用者、フィードバック | reports、accounts(あり)、feedback(移す) |
| 告げる | お知らせ、絵文字 | announcements(あり)、emojis(一覧を新しく) |
| つながる | インスタンスのブロック、bubble、リレー、地図のピア、配送のお休み(あり) | domain_blocks(あり)、bubble_instances・relays・map_peers(新) |
| 様子 | きょうのこと(入口の頁)、つながりの具合、続いている作業 | §3b の形にまとめた口(新、読むだけ)。生の数字は gov に出さない |

ダッシュボードの数秒ごとの更新は、htmx の代わりに gov 側の `setInterval` で `GET` を読み直す。サーバーからの push は要らない。

### 3b. 何を見せるか: 数字ではなく、することと、決めるための文脈

`/admin` のダッシュボードとシステムの頁は、CPU・メモリ・ディスク・Oban のキュー・pull 連合の件数を、そのまま並べている。それ自体は正しい数字だが、**見た人が次に何をすればよいかは書いていない**。gov には、これをそのまま移さない。調べて分かったことと、そこから決めた形を書く。

**調べて分かったこと**

- **ほとんどの場所は小さく、見る人は少ない。** IFTAS の 2025 年の調査(184 のサービス、700 万アカウント)では、76% が 1 万アカウント以下、47% が 100 未満。モデレーター 1 人あたり約 3,500 アクティブアカウント。24 時間見ている所は 16.8%。そして道具は大きな所向けに作られていき、小さな所では効きにくくなっている。 
- **見る人の 5 人に 1 人が、つらさや燃え尽きを抱えている**(同じ調査、2023 年から変わらない)。
- **欲しい道具の上位は、スパムの検出、CSAM の検出、悪い IP・メールドメインの情報**。数字の画面は上位に入っていない。
- **ブロックを決めるとき、Mastodon の管理者が欲しがったもの**(12 人への聞き取り): だれが・いつ・なぜ決めたかの記録(後で見直せる理由)、こちらの人のうち何人がその相手とつながっているか、相手のルールと対応の様子、その相手についての通報の数。ほかのサーバーもブロックしているかは、それだけで決めてしまう怖さがあるので、文脈と一緒に出すべきとされている。
- **通報の列の作りについて**(シミュレーションの研究): 古い順に並べられること(違反がどれだけ長く出ていたかが分かる)、ほかの人がいま見ている通報に印をつけること(二人で同じものを見る無駄が、溜まりの一番の原因だった)、つらい内容が続かないようにすること。
- **人が見る画面には、症状を出し、原因はしまっておく**(Google の SRE の本): 「何が壊れているか」(使う人に見える症状)と「なぜか」(原因)を分け、人を呼ぶのは、判断が要って、急いで、使う人に響くものだけ。急がないものはダッシュボードに置く。

**ここから決めた形**

1. **gov の入口の頁は「きょうのこと」。** 数字の表ではなく、待っていることの短い列にする。それぞれに「いちばん古いのは何日前か」と、開く先をつける。
   - 申し込み n 件(いちばん古いのは 3 日前)
   - 未処理の通報 n 件(いちばん古いのは 2 日前、だれかが見ているものは印つき)
   - 読んでいないフィードバック n 件
   - ほかのサーバーへ届いていない相手(下の 3)
   - 新しい版が出ている(更新の状態が読めるときだけ)
   何も無いときは「いま、することはありません」と一行だけ出す。小さな場所では、これがいちばん多い状態のはず。
2. **決める画面に、決めるための文脈を置く。**
   - ブロックの前に、その相手と**こちらの人がいくつつながっているか**(フォロー・フォロワーの数と、何人ぶんか)、その相手についての通報の数、相手の最近の様子を出す。理由は必須にし、だれがいつ決めたかと一緒に残す(`admin_audits`)。「見直す日」を任意でつけられるように。
   - 通報には、その人への過去の通報と処置、同じ人への他の通報をまとめて出す。古い順に並べられるように。だれかが開いている通報には印。画像は最初はぼかし、本文を先に出す。
3. **サーバーの具合は、症状で言う。** 原因の数字は「くわしく」にたたむか、`sukhi` シェルに任せる。

| いまの `/admin` の数字 | gov で見せる形 |
| --- | --- |
| Oban の失敗(gave up)の一覧と最後のエラー | 「◯◯.example に、きのうから届いていません(n 件)」。相手ごとにまとめ、相手がお休み中(FEP-f799)なら、そう書く。エラーの文は「くわしく」に |
| キューの長さ(状態ごと) | 「配送が遅れています(いつもは数秒、いまは数分)」。いつもとの違いが大きいときだけ |
| ディスクの使用率 | 「この調子だと、空きは◯週間くらいで無くなります」。`docs/METRICS_REPORT.md` の予測(段 ②)を使う。予測が無いうちは、残りが少ないときだけ出す |
| CPU・メモリ | 出さない。ふだんと違うとき(同じ予測の「外れ」)だけ、「サーバーが、いつもより忙しそうです」と一行 |
| pull 連合の件数(避けた POST の数) | 出さない(良い知らせで、することが無い)。読みたい人には「くわしく」 |
| メンテナンスの進み具合 | 走っているものがあるときだけ「◯◯を直しています(6 割)」。終わったら一度だけ「終わりました」 |
| 人数・停止中・ブロック数 | 「きょうのこと」には出さない。それぞれの棚の頭に、小さく |

生の数字が要る人(運用する人)には、`GET /api/metrics` がある。ただし `/api/metrics` には WT リレーの数字(`WtRelayTelemetry.snapshot/0`)も pull 連合の統計(`PullFederation.Stats`)も入っておらず、`sukhi` シェルの `status` はまだ無い(`SERVER_SHELL.md`)。いまこの二つを読めるのは `/admin` の頁だけなので、段 2 で `/api/admin/*` に取り出し口を足し、それがそろうまで段 5(`/admin` を閉じる)には進まない。gov はそれを言い直す所で、並べる所ではない。

## 4. 段階と順番

どの段も、その段だけで役に立つように切る。`/admin` は段 4 まで並んで動くので、途中で止めても困らない。

### 段 0. 下ごしらえ(小さい)

- web-gov のテストを CI に足す(`pnpm test`)。いまは無い。
- `VITE_CLIENT_ID` の焼き込みをやめ、gov が起動時に `/config.json`(同じ dist に置く)から `api_base` と `client_id` を読む形に。ビルドを一つにして、どのサーバーでも置けるように(§6 Q3)。
- 「管理の口」の作法を一枚にまとめる: 一覧は `OffsetPagination`、エラーは `{error: code}`、変更は admin の id を文脈モジュールへ渡して `admin_audits` に書く。

### 段 1. 確かめを一か所に(gov を増やす前に)

- `SukhiApi.Router` で、`admin:*` の scope を要る口は、scope と一緒に `is_admin` を確かめる。`current_account` の `is_admin` は `verify_bearer` がもう読んでいる。
- ただし api ノードは検証の結果を 60 秒キャッシュする(`SukhiApi.TokenCache`)。管理者専用の口ではキャッシュを使わず、毎回 gateway に問い合わせ直す(管理の口は数が少ないので、一往復ぶんの重さは問題にならない)。古い `/admin` も毎回確かめ直している。テストは、管理者として温めたトークンと cookie が、降格の後の次の管理の口で 403 になること。
- 各ハンドラの `AdminAuth.require_admin/1` を外す。`403 admin_required` の形は同じに保つ(gov の `sayError` がそのまま使える)。
- 先にテストを書く: admin でない人の `admin:*` トークン(作れないはずだが、DB で is_admin を落とした後に残っているもの)で、すべての `/api/admin/*` が 403 になること。口を一覧から機械的に回す(一つ足し忘れても落ちるように)。
- 板とボット(write scope + admin)は、この段では触らない。

### 段 2. 足りない口を足す(読むもの → 変えるもの)

すべて api ノードの capability として、`GatewayRpc` で既存の文脈モジュールを呼ぶだけ。新しい業務ロジックは書かない。

1. 読むだけ: `GET /api/admin/invite_codes`、`relays`、`bubble_instances`、`map_peers`(と、足す候補の `known_hosts` / `known_domains`)、`emojis`。
   様子の口は、`/admin` の数字をそのまま出さず、§3b の形にまとめたものを返す: `GET /api/admin/today`(待っていることの列。件数といちばん古い日時)、`GET /api/admin/reach`(届いていない相手ごとのまとめ)、`GET /api/admin/work`(走っている作業)、`GET /api/admin/backfill`(フォロー先の過去の投稿の進み具合。取り終えた人は数だけ)、`GET /api/admin/pull_peers`(Pull Federation の相手ごとの、続いている失敗)。言い直し(「いつもと違う」の判定)はサーバー側の一か所に置き、gov は描くだけにする。
   決める画面の文脈: `GET /api/admin/domain_blocks/:domain/impact`(こちらとのつながりの数、その相手についての通報の数)、通報の詳細に過去の通報と処置。
   生の数字の取り出し口(§3b の最後): `GET /api/admin/pull_federation`(`/admin/pull_federation.json` と同じ `PullFederation.Stats` の JSON。スクリプトの移り先)と、`GET /api/admin/wt_relay`(`WtRelayTelemetry.snapshot/0`)。gov の画面には出さず、運用する人とスクリプトのために置く。
2. 変える: invite_codes の発行、relays の購読・解除、bubble と map_peers の追加・削除。
3. `/api/v1/admin/feedback` を `/api/admin/feedback` にも出す(古い道は段 5 で消す)。
4. お知らせに admin の id を渡し、`admin_audits` に書く(§2 の 5)。`/admin` 側も同じ関数を通るので、両方が一度に直る。

### 段 3. gov に画面を足す(棚ごと)

順番は使う頻度と、`/admin` に残すと困る度合いで:

1. 見守る: 通報 → 利用者 → フィードバック(フィードバックは今どこにも画面が無い)。
2. つながる: インスタンスのブロック → bubble → リレー → 地図のピア。
3. 迎える: 招待コード。
4. 告げる: お知らせ → 絵文字(一覧と取り込み)。
5. 様子: きょうのこと → 届いていない相手 → 走っている作業 → フォロー先の過去の投稿 → Pull Federation で困っている相手。

ただし「きょうのこと」は、棚が一つでもそろった時点で、入口の頁として先に置く(申し込みと通報から)。

各画面に vitest を一つずつ。いまの `List.svelte` / `Read.svelte` の作り(読む → 選ぶ → 一行で結果)に合わせる。

### 段 4. 入口を切り替える

- web-next の「設定 → 管理」を、gov.sukhi.social へのリンクに替える。`POST /settings/admin`(トークンの橋渡し)は消す。
- `/admin` の各ページの上に「gov に移りました」の一行と、gov の同じ画面へのリンク。
- 文書を直す: `ARCHITECTURE.md`、`web-surface.md`、`OPS_DEPLOY.ja.md`、`OPERATING_OVER_SSH.ja.md`、`PULL_FEDERATION.md`、`data-correction.ja.md`、`ENV.md`(`GITOPS_STATUS_PATH` の画面)、`SERVER_SHELL.md`(「`/admin` は表示専用」→「表示は gov」)、`TODO.md`、`JOIN.md`。

### 段 5. `/admin` を閉じる

- 前提: 段 2 の生の数字の取り出し口(`/api/admin/pull_federation`、`/api/admin/wt_relay`)がそろっていること。そろうまで、この段には進まない。
- 一つのリリースのあいだ、`/admin/*` は gov の同じ画面への 302 にする。ただし `/admin/pull_federation.json` はスクリプトが読む JSON なので、gov への 302 にはしない。このリリースでは今までどおり JSON を返し続け、`/api/admin/pull_federation` へ移るように `docs/PULL_FEDERATION.md` とリリースノートで知らせる(返す JSON は同じ形)。
- 次のリリースで、`Web.Admin.*`、`priv/admin_templates/`、`forward "/admin"` を消す。`_layout.html.eex` が unpkg から読んでいる htmx も、これで要らなくなる(管理の頁が外のスクリプトを読まなくなる)。
- `SECRET_KEY_BASE` は消さない(メール認証、二段階認証、翻訳の鍵でも使っている)。`:admin_session_secure` は `Web.Auth.SessionCookie` も読んでいるので、名前だけ `:session_secure` に替える。
- `/api/v1/admin/feedback` の古い道を消す。
- `/admin/pull_federation.json` は、次のリリースで `/admin` と一緒に消す(移り先は一つ前のリリースから知らせてある)。

## 5. 危ないところ

- **gov が開かないと、管理ができない。** `/admin` は gateway と一緒に生きていたが、gov は nginx の別の server と静的ファイル。対策: 段 5 まで `/admin` を残す。gov の頁は静的なので、落ちる理由は少ない(nginx の設定と証明書くらい)。非常口は `sukhi` シェルと `rpc`。
- **トークンが切れると作業が途切れる。** 公開クライアントはリフレッシュできない。長い作業(お知らせを書いている途中)で切れると、書いたものが消える。対策: 下書きを `sessionStorage` に置く。それでも困るなら §6 Q4。
- **自前でサーバーを立てる人の手間が増える。** いまは `/admin` が同じ origin で、何もしなくても開く。gov はサブドメイン、nginx、アプリの登録、ビルドが要る(§6 Q3)。
- **段 1 で口が開きすぎる・閉じすぎる。** ルーターでの確かめに寄せるとき、`admin:*` を要らない口(板・ボット)まで巻き込むと、natadeco の板が立てられなくなる。テストで両方向を見る。
- **言い直しが外れる。** 「いつもと違う」の判定がうるさいと、だれも見なくなる。逆に黙りすぎると、気づくのが遅れる。最初は判定を少なくし、出した一行と、そのあとの様子をしばらく並べて見て、合わせていく。
- **数字の画面の重さ。** `/admin` はサーバーで描いていたので、集計は gateway の中で終わっていた。JSON にすると同じ集計を api ノード経由で呼ぶことになる。`GatewayRpc` は分散 Erlang の `:rpc` なので、余計なのは一往復ぶん。数秒ごとの読み直しは、`activity` だけにする。

## 6. 決めたいこと(選択肢と推し)

**Q1. gov に何を入れるか。**
- (a) 全部。サーバーの運用(更新・戻す・スクリプトの実行)も。
- (b) **人と連合のことは全部。数字は読むだけ。運用の操作は `sukhi` シェル。** ← 推し
- (c) 人のこと(申し込み・通報・利用者・お知らせ)だけ。連合と数字は `/admin` に残す。

推しの理由: SERVER_SHELL.md が、運用の操作を「名前のついた操作だけ、監査つき、dry-run が既定」の一本の線に集める設計になっている。gov に実行ボタンを置くと、その線の外にもう一本できてしまう。逆に (c) だと入口が二つ残り、§2 の 1〜3 が直らない。

**Q2. `/admin` をどうするか。**
- (a) **段 5 で閉じる(一リリースは 302)。** ← 推し
- (b) 読むだけの画面として残す(SERVER_SHELL.md のいまの書き方)。
- (c) ずっと並べて残す。

推しの理由: 読むだけでも、cookie セッションと「scope を見ない確かめ」は残る。表示を gov に移せば、残す理由が無くなる。

**Q3. 自前で立てる人に、gov をどう届けるか。**
- (a) いまのまま。サブドメインと手でのビルドを、手順書で案内する。
- (b) **ビルドを一つにして(`/config.json` を読む)、リリースの成果物に web-gov の dist を入れる。アプリの登録は、セットアップの頁か `Release` の関数で一回だけ。** ← 推し
- (c) gateway が web-gov の dist を `sukhi.social/gov/` で配る(同じ origin)。

推しの理由: (c) が一番楽だが、管理のトークンがふだんの頁と同じ origin に戻り、§2 の 3 がまた起きる。(b) なら origin は別のまま、手間は「サブドメインを一つ向ける」だけになる。

**Q4. トークンの寿命。**
- (a) **いまのまま(切れたら入り直す)。下書きは手元に残す。** ← 推し(まず使ってみる)
- (b) 公開クライアントにも、回すたびに替わるリフレッシュトークンを出す。
- (c) gov のトークンだけ寿命を短くし、入り直しを前提にする。

**Q5. 管理する人の区別。**
- (a) **いまのまま `is_admin` の一つ。** ← 推し(人数が少ないうち)
- (b) 「迎える人」「見守る人」のような役を足し、棚ごとに scope を分ける(`admin:join`、`admin:moderation` …)。

推しの理由: 段 1 で確かめを一か所にしておけば、(b) にしたくなった日も、ルーターの一か所を替えるだけで済む。

**Q6. 段の順番。**
- (a) **段 1(確かめを一か所に)を先にやる。** ← 推し
- (b) 画面を先に増やし、確かめの整理は最後。

推しの理由: 口を増やす前に整えれば、増やす口はすべて新しい確かめの上に乗る。後からだと、足した口のぶんも直すことになる。

**Q7. 「きょうのこと」を、gov の外にも知らせるか。**
- (a) **gov を開いたときだけ。** ← 推し(まず、ここで足りるかを見る)
- (b) 管理する人に、通知(Web Push かメール)も送る。急ぐものだけ(届かない相手が長く続く、空きが無くなりそう)。
- (c) 毎日まとめて一通。

推しの理由: 調べた範囲では、急がないものまで知らせると疲れて見なくなる。小さな場所では待っていることが少ないので、開いたときに一目で分かれば足りるかもしれない。足りないと分かってから (b) を、急ぐものに絞って足す。

## 7. やらないこと

- 管理画面を web-next の中に作り直すこと(origin を分けた意味が無くなる)。
- gov にサーバーを持たせること(静的な頁のまま)。
- natadeco の板の操作、ボットの発行を gov に移すこと。
- サーバーの運用の操作を gov に置くこと(Q1 で (a) を選ばない限り)。
- CPU・メモリ・キューの長さを、そのまま gov に並べること(§3b)。

## 調べた資料

- IFTAS, Social Web Trust & Safety Needs Assessment Report 2025: https://about.iftas.org/wp-content/uploads/2026/01/Social-Web-Trust-Safety-Needs-Assessment-Report-2025.pdf
- IFTAS, The 2024 IFTAS Needs Assessment Report: https://about.iftas.org/2024/12/17/the-2024-iftas-needs-assessment-report-is-here/
- Understanding Community-Level Blocklists in Decentralized Social Media(Mastodon のモデレーターへの聞き取り): https://arxiv.org/html/2506.05522v1
- Towards a Better Modqueue(通報の列の研究): https://arxiv.org/html/2409.16840v2
- Google SRE Book, Monitoring Distributed Systems: https://sre.google/sre-book/monitoring-distributed-systems/
- Hachyderm, Mastodon's UI and Features for Moderators: https://community.hachyderm.io/docs/mastodon/moderation/_print
