<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
# 古い前提の上に継ぎ足されたところ(洗い出し)

**意図:** いまの目標を最初から知っていたら選ばなかった形を、コードの中から拾い出す。それぞれについて、何が新しく実現したいことで、どの前提が役目を終えたか、何は守り続けるか、素直な形へ近づける最小の一歩は何かを、一か所ずつ書く。
**読む人の困りごと(仮説):** 新しい機能を足すたびに「ここはなぜこう回りくどいのか」で止まる。回りくどさの多くは、もう成り立っていない前提を守るためのものだが、どれがそうなのかが書かれていない。

> 状態: **調べた結果のみ。** コードは変えていない。2026-12-15 の main(9e1ce72)を読んだ。並びは、継ぎ足しが毎日払わせている代価の大きい順。
> 「推測」と書いたところは、コードを読んで考えたことで、動かして確かめてはいない。

## 一覧

| # | ところ | 役目を終えた前提 | 代価 |
| --- | --- | --- | --- |
| 1 | 配達ノード(`delivery/`)と、案内人との境 | 配達は別の BEAM で、PostgreSQL 越しにだけ話す | 写しが 6 つ、外向き HTTP の守りが二か所、文字列で名指す Oban ジョブ |
| 2 | REST の口(`api/`)と `:rpc` | REST は別の BEAM で横に増やす | 216 か所の呼び出しが「届かない」場合を扱う、本文の詰め直し |
| 3 | transactional outbox | 業務の行と outbox は同じ PostgreSQL の一つの transaction | 「一つの Multi」が原子的でない、outbox が監査の代わりも兼ねる |
| 4 | Follow / Boost の記録 | 関係の行と、それを述べた活動は一対一 | 消して書き直す窓、16 件の上限 |
| 5 | addon と core の向き | 制限(block・mute・インスタンス方針)や板は付け外しできる | core が addon を呼ぶ、ADDONS.md と逆向き |
| 6 | `accounts` の一行 | Mastodon 型の、何でも載る accounts 表 | 68 欄、秘密が増えるたびに複数の場所を直す |

管理画面の入口が三つある件は、[`GOV_PLAN.ja.md`](GOV_PLAN.ja.md) の段階 4・5 で進めているので、ここでは扱わない。

---

## 1. 配達ノードと案内人の境

### 今の目標と、役目を終えた前提

- **今の目標:** 業務データを hosigraph に置く(`docs/STORE.md`)。hosigraph は書き手が一つで、同じ BEAM の中にある。
- **役目を終えた前提:** 「配達ノードは別の BEAM で、案内人とは PostgreSQL と NATS だけで話す」(`ARCHITECTURE.md` §2 の規則 2〜4)。いまは配達ノードは一人では起動しない。`SukhiDelivery.Store.check!/0` が「combined release の中でだけ動く」と言って止まる。

前提が残っているせいで起きていること:

- **写しが増えている。** 案内人の型や処理を、配達側が「見えないので」写している。
  - `SukhiDelivery.Schema.Account`(accounts の読み取り専用の写し)
  - `SukhiDelivery.Schema.PullPeer`(「`SukhiFedi.Schema.PullPeer` と同じ欄。この app からは見えない」)
  - `SukhiDelivery.Federation.ActorFetcher`(「`SukhiFedi.Federation.ActorFetcher` の配達側の写し」)
  - `SukhiDelivery.Keys`、`SukhiDelivery.Queue.Migrate`、`SukhiDelivery.AP.ActorJson`
- **外向き HTTP の守りが二か所ある。** 案内人の文書取得は `Fedi.HttpFetch`(確かめた住所に繋ぐ、1 MiB 上限、入れ子の深さ上限)を通る。配達側の `ActorFetcher` は自前の Finch で取りにいき、`UrlGuard.safe?/1` だけを見る。`CODE_STYLE.md` §6 も「配達ノードは自前のクライアントで、まだ pin していない」と書いている。「守りは一か所」という CODE_STYLE の一番の規則に、構造の都合で反している。
- **同じ BEAM への呼び出しが、永続ジョブになっている。** 配達のたびに、送った本文を `"SukhiFedi.Federation.OutboundArchive"` という文字列で名指しした Oban ジョブとして積み、案内人に保管させている(`delivery/worker.ex`)。FEP-f799 の hint も同じ形。相手のモジュールが見えないから、ジョブ表を伝言板にしている。
- **知っていることを推測し直している。** 返信の配達先は、親の投稿の URI から「`<actor>/notes/<id>` の親のパス」を切り出して `/inbox` を足している(`recipients.ex` の `note_author_inbox/1`)。案内人は親の投稿を既に持っていて、書いた人の inbox も知っているが、`sns.outbox.note.created` の中身には `in_reply_to_ap_id` しか入れていない。
  - **推測:** Misskey(`/notes/<id>`)や Pleroma(`/objects/<uuid>`)の投稿への返信は、この切り出しが空になるので、本文で @ を付けていなければ書いた人に届かない。Mastodon 型の URI では当たる。
- **使われていない道がある。** `SukhiDelivery.Repo` は起動しているが、配達側のコードからは一度も呼ばれていない(実際の読み書きは `SukhiShared.Store` の 12 個の callback と `QueueRepo` を通る)。`SukhiShared.Store` の説明は「配達ノードはこの店の repo を持たない」と言っていて、食い違っている。`FedifyClient` には NATS へ出る道が残っているが、combined では通らない。
- **文書と compose が古い形を言っている。** `docker-compose.yml` は単独の `delivery` を立てる(combined の重ね書きで無効にしている)。`ARCHITECTURE.md` §5 と §12 は LISTEN/NOTIFY、`FOR UPDATE SKIP LOCKED`、複数の relay を書いているが、`Outbox.Relay` 自身は「一つのノード、一人の書き手、poll する」と言っている。

### 守り続ける約束

- `oban_jobs` に既に入っているジョブ: worker の文字列(`SukhiDelivery.Delivery.Worker`、`SukhiFedi.Federation.OutboundArchive` など)と queue の名前。更新の時点で積まれているものが、新しい版でも走ること。
- `outbox` の行の subject と payload の形(既に pending の行も配る)。
- `delivery_receipts` による二度配り防止。
- 運用者の compose の重ね方(`OPS_DEPLOY.ja.md` の `-f docker-compose.yml -f docker-compose.combined.yml -f …`)、image の名前、環境変数、metrics の port。
- 相手サーバーから見た振る舞い(署名、inbox の選び方、FEP-f799)。

### 最初から知っていたら

一つの OTP app の中に「配達」という context がある形。配達は `SukhiFedi.Store`、`Fedi.HttpFetch`、accounts の本物の schema を直接使う。保管や hint は関数呼び出し(遅らせたいなら同じ app の中のジョブ)。案内人は、配達に要ることを outbox の中身に入れて渡す(返信先の inbox など)。プロセスを分けたくなったら、そのとき release の中の supervision tree で分ける。

### 最小の一歩

1. **配達側は actor の文書を取りに行かない。** 受け手の inbox は、案内人が `Fedi.HttpFetch` で取って `accounts` に置いたものを読むだけにする。これで `ActorFetcher` の写しが消え、外向き HTTP の守りが一か所に戻る(#261)。path 依存にする案もあったが、配達のビルドに libhosi が入り、別の配達イメージと lock ファイルも動く。配達が欲しいのは inbox だけなので、読むだけのほうが小さい。
2. `note.created` の中身に **親の投稿の書き手の id を足し**、`note_author_inbox/2`(id があれば accounts から inbox を引く)を使う。古い中身の行のために、id が無いときの今の推測は残す(#261)。
3. 残る配達側の文書取得は、FEP-8fcf のフォロワー集合の読み取り(`FollowerSyncWorker`)。URL は送り手のヘッダから来るのに、`UrlGuard.safe?/1` も通っていない。これを案内人の取得に寄せるのが次の一歩。

ここまでで、残りの写し(Account の写し、PullPeer、Keys、ActorJson、`SukhiShared.Store`、使われていない `SukhiDelivery.Repo`)は、急がず一つずつ消せる形になる。

---

## 2. REST の口と `:rpc`

### 今の目標と、役目を終えた前提

- **今の目標:** 動く形は combined の一つの BEAM だけ。`plugin_nodes` は `[node()]`、`gateway_node` も `node()`。
- **役目を終えた前提:** 「Mastodon/Misskey の REST は別の BEAM(plugin node)で動き、`:rpc` で案内人を呼ぶ。別に増やせる」(`ARCHITECTURE.md` §2 規則 6、§8)。

前提が残っているせいで起きていること:

- `SukhiApi.GatewayRpc.run/4` の呼び出しが **216 か所**あり、それぞれが `{:unavailable, why}`(届かなかった)を扱う。一つの BEAM の中では起きない場合のために、capability がどれも一段ずつ分岐を持っている。
- 案内人は Plug.Parsers で読んだ本文を JSON に詰め直して送り、multipart は読まずに raw のまま渡して、api 側でもう一度 parse する(`PluginPlug.build_request/1`、router の「二重コピーになるので parse しない」の注)。
- streaming は通知を描くたびに自分自身へ `:rpc.call` している(`streaming.ex`)。
- 秘密の欄を消す `RpcGate.scrub` が「api ノードへ渡る境」に置かれている。これは良い守りだが、境が「ノードの間」という前提に結びついている。

### 守り続ける約束

- 外から見える HTTP API(Mastodon / Misskey の形、`/api/admin/*`)。
- capability の登録の仕組みと `addon:` の印(どの道が出るか)。
- **秘密の欄が描画側に渡らないこと**(`RpcGate` が今守っている性質)。
- 込みすぎたら 503 を返すこと(`RpcGate` の in-flight 上限、`AdmissionQueue`)。
- テストの差し替え口(`:gateway_rpc_impl`)。

### 最初から知っていたら

capability は context を直接呼ぶ。秘密の欄は「描画に渡す前に一度だけ落とす」場所が一つあればよく、それは境が同じ BEAM の中にあっても同じように置ける。本文は一度だけ読む。

### 最小の一歩

`GatewayRpc.call/4` の中で、相手が自分のノードなら `:rpc.call` ではなく **`SukhiFedi.RpcGate.call(mod, fun, args)` を直接呼ぶ**。216 か所の呼び出しは一つも変えない。秘密を落とす場所と込みすぎの上限は `RpcGate` に残るので、守りは減らない。`{:unavailable, _}` の分岐は、そのあと別の機会に減らせる(残っていても害はない)。

---

## 3. 二つの店にまたがる transactional outbox

### 今の目標と、役目を終えた前提

- **今の目標:** 業務の行は hosigraph、accounts・監査・outbox は PostgreSQL。
- **役目を終えた前提:** 「業務の書き込みと outbox の行は、同じ PostgreSQL の一つの transaction」。`CODE_STYLE.md` §4 は今も「Domain write + event = one `Ecto.Multi`」と書いている。

前提が残っているせいで起きていること:

- `Outbox.enqueue_multi/6` は `Multi.run` で PostgreSQL に書く。hosigraph 側の Multi の一部に見えるが、一つの書き込みではない。`SukhiFedi.Outbox` の説明も、一段落目で「書けなければ transaction ごと失敗する」と言い、二段落目で「一つの原子的な書き込みではない」と言っている。止まる位置によって、配られない投稿か、取り消したのに配られる event が残る。
- outbox が **監査の代わり**も兼ねていた名残がある。管理の操作(通報の解決、インスタンスのブロック、bubble、絵文字の取り込み、役割の変更)は、`admin_audits` の行と一緒に `sns.outbox.admin.*` の行も書く。配達側の `Outbox.Consumer` にはその subject の受け手が無く、`:no_handler` を log するだけ。それでも行ごとに dispatch ジョブが一つ積まれる。`Moderation` の説明は「`admin_audits` ができるまで event の列が監査を兼ねる」のままになっている。

### 守り続ける約束

- 既に pending の outbox の行が、更新のあとも配られること。
- subject の名前と payload の形(`Outbox.Consumer` が読む)。
- ジョブが二度走っても害がないこと(`delivery_receipts`)。

### 最初から知っていたら

hosigraph は追記だけの event の列で、「既知の changeset の Multi」と `Repo.write_batch/2` は一つの原子的な書き込みになる(`STORE.md`)。だから「配るべき event」も hosigraph の記録にして、投稿と同じ一回の書き込みに入れる。読み手は「どこまで読んだか」の印を持って列を追う。この形は、pull 連合の記録(`pull_append` / `pull_after`、`pull_peers.notified_through`)で既に使っている。

### 最小の一歩

二つに分ける。

1. **すぐできる小さい方:** 管理の操作から `sns.outbox.admin.*` を書く段を外す。監査は `admin_audits` が持っている。受け手がいないので、外から見える振る舞いは変わらない。既に積まれている行は今まで通り `:no_handler` で終わる。
2. **本筋:** store に outbox の記録(`views/outbox_entry.ex` のようなもの)を足し、**一つの書き込み口(`Notes.Create.create_status/2`)だけ**を、投稿と同じ write_batch に入れる形に替える。relay は PostgreSQL の outbox と store の outbox の両方を読む(古い行を出し切るまで)。一か所で確かめてから、ほかの書き込み口を一つずつ移す。

---

## 4. Follow / Boost の記録

### 今の目標と、役目を終えた前提

- **今の目標:** 同じ follow を相手が同じ follow や boost を新しい activity id で送り直すことがあっても、関係は一つ、Undo はどの id でも効く。
- **役目を終えた前提:** 「関係の行が、それを述べた activity そのもの」。SQL のころは行の `ap_id` を書き換えればよかった。hosigraph では AP の id は記録に対して変えられない(ecto_hosi の制約)。

前提が残っているせいで起きていること:

- 新しい id が来るたびに、記録を**消して書き直す**(`Views.Upsert` の `take_over/3`)。間で止まると、次に同じ activity が来るまで関係が消える(#228 で残した危うさ)。
- 置き換えた古い id を `superseded_ap_ids` に持つが、書き直すたびに列ごと書くので **16 件で切っている**。それより古い再送は関係を取り戻せてしまう。
- 二つの書き手がぶつかったときの `:raced` と二回の再試行。

### 守り続ける約束

- 相手の `Undo` が、どの時点の id を名指ししても効くこと。
- こちらから送る `Undo` が、こちらの Follow の id を名指しすること。
- `(follower_uri, followee_id)` と `(account_id, note_id)` の一意。
- 既にある記録と、その `superseded_ap_ids`。
- followers のコレクション、Mastodon API の relationship。

### 最初から知っていたら

「関係」と「それを述べた activity」を分ける。関係は組で一意、id は変わらない。activity は一つずつ小さな記録で、関係を指す(id は記録が生まれたときに決まり、変える必要がない)。新しい Follow が来たら activity の記録を一つ足すだけ。消す段が無いので、止まっても失うものがない。上限も要らない。

### 最小の一歩

`follow_statements`(`ap_id` 一意、`follow_id`)の view を一つ足す。

- 新しい id の Follow は、関係を消さずに statement を一つ書く。
- Undo の引き当ては、関係の `ap_id`、`superseded_ap_ids`(古い記録のため)、statement の三つを見る。
- `take_over/3` を Follow から外す。Boost は同じ形で、あとから。

hosigraph が多値の属性を一つの事実として足せるなら、別の view を作らずに `follow/stated-by` のような多値の属性でもよい。どちらが素直かは ecto_hosi の側の都合で決まるので、ここは確かめてから選ぶ。

---

## 5. addon と core の向き

### 今の目標と、役目を終えた前提

- **今の目標:** block・mute・インスタンス方針・沈黙は、安全のための core の規則。`RelationGate`(CODE_STYLE §3 の「一か所の述語」の一つ)、タイムライン、受信(ingest)、きょうのことが使う。板(deco)の group actor は、actor・WebFinger・コレクションの応答に出てくる。
- **役目を終えた前提:** 「Moderation と Deco は付け外しできる addon」。`ADDONS.md` は「addon は core を参照してよいが、その逆と addon どうしは禁止」と書いている。

前提が残っているせいで起きていること:

- core のファイル 15 個(管理画面の controller を含む)が `SukhiFedi.Addons.Moderation` を直接呼ぶ(`relation_gate.ex`、`timelines.ex`、`ap/ingest.ex`、`social.ex`、`notifications.ex` など)。moderation を外しても、これらは同じように動く。外れるのは API の道だけ。「付け外しできる」は名前だけになっている。
- 受信した投稿を板に結ぶ処理(`bind_to_deco/2`)が、core の `AP.Instructions.Mirror` の中にある。actor・WebFinger・コレクションの controller も `Deco` を呼ぶ。
- `Today` だけが `Addon.Registry.enabled?(:moderation)` を見ていて、同じ addon について扱いが揃っていない。

### 守り続ける約束

- 運用者の `.env` の `ENABLED_ADDONS` / `ADDON_PRESETS`。
- capability の `addon:` の印(どの API が出るか)。
- store の属性(データの移しかえは要らない)。
- ADDON ABI v1。

### 最初から知っていたら

block・mute・インスタンス方針・沈黙・bubble の**読む側の述語**は core の一つのモジュールにある。addon は、通報の扱いや管理の API のような「足すもの」だけを持つ。板は、core が出す「外から投稿が届いた」「この actor は何か」の差し込み口に addon が登録する形。

### 最小の一歩

core が呼んでいる読む側の関数(`blocked?/2`、`domain_blocked_by?/2`、`instance_policy/1`、`hidden_author_ids/1`、`silenced_author_ids/0`、`bubble_domains/0`、`open_reports_query/0`)を **`SukhiFedi.Policy` のような core のモジュールへ移し、`Moderation` は同じ名前で委ねる**。呼び出し側は alias を替えるだけ。データも ABI も変わらない。板の差し込み口は、その次の段にする。

---

## 6. `accounts` の一行

### 今の目標と、役目を終えた前提

- **今の目標:** PostgreSQL に残す理由は「サインインと、確かな transaction が要るもの」(`STORE.md`)。
- **役目を終えた前提:** 「Mastodon 型の accounts 表に、人に関わることは何でも載せる」。

前提が残っているせいで起きていること:

- `Schema.Account` は 68 欄。ここの人(サインイン、2FA)、外の actor の写し(inbox、取得時刻、backfill の状態)、group actor、bot、本人の好み(通知の間、ホームの絞り込み、翻訳の設定と DeepL の鍵)が一つの行にある。
- 秘密の欄が増えるたびに、`redact: true`、`RpcGate` の `@secret_fields`、配達側の写し(1 番)を揃えて直すことになる。`translate_deepl_key` はその一例。
- 外の actor を取り直すたびに、ここの人にしか意味のない欄を抱えた行を書く。

### 守り続ける約束

- `accounts.id`(UUIDv7。store の記録が文字列で指している)。
- API の account の JSON、`actor_uri` の一意。
- バックアップは二つ一組(`STORE.md`)。
- 閉じたアカウントの行は消さないこと。

### 最初から知っていたら

身元(id、username/domain、actor_uri、公開鍵)、サインイン(資格と秘密)、本人の好み、外の actor の写しを分ける。サインインに要るものだけが PostgreSQL にあればよく、外の actor の写しは store にあってよい。

### 最小の一歩

本人の好み(`notification_*`、`home_filter`、`boost_hide_name`、`translate_*`)を、同じ id の **`account_settings`** に移す。DeepL の鍵もそこへ行くので、`Account` が描画側へ運ぶ秘密が一つ減る。`verify_credentials` の形は capability の側で合わせる。他の欄はそのまま。

---

## 進める順の案

- **1 の一歩目と二歩目**(配達は accounts の inbox を読む、返信先の id)を最初に。守りが二か所あるのが一番危ないので(#261)。フォロワー集合の読み取りがすぐ次。
- **3 の小さい方**(admin.* を outbox に書かない)は、どれとも独立で軽い。
- **2**(`RpcGate` を直接呼ぶ)は一つのファイルで済む。
- **4** と **3 の本筋** は store の扱いに触るので、ecto_hosi の側を見ながら。
- **5**、**6** は急がない。新しい機能がそこに触るときに一緒に。

## 調べなかったところ

web-next・web-natadeco・web-gov の中、`prototypes/`、`translate/`、Matrix の計画(#238・#239)は、今回は読んでいない。
