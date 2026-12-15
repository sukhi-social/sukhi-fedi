<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
# tacchaka の目標を、Polyjuice で sukhi のアドオンにする(案)

> **意図:** tacchaka-matrix が目指す「軽い Matrix サーバー」を、別のサーバーとして動かすのではなく、
> sukhi の中のアドオン(`:matrix`)として持てるかを見立て、持つならどの順で作るかを決める。
> **読む人の困りごと(仮説):** 「Polyjuice でどこまで楽になって、どこから自分たちで書くのか。やる価値はあるのか。」
>
> 状態: **案。コードはまだない。** 調べた日: 2026-12-14。

## 0. 先に答え: 部分的にできる。ただし一番重い部分は自分たちで書く

- **できる:** tacchaka の 3 つの原則のうち、「うるさい通信を切る」と「クライアントに軽く使ってもらう」は、
  Polyjuice の作り(必要な部分だけ実装する)とよく合い、小さく作れる。
  sukhi のアカウントがそのまま `@name:sukhi.social` になり、sukhi の OAuth でログインする形も、今の sukhi に素直に乗る。
- **重い:** 他のサーバーとルームを共有する**連合(federation)の芯**、特に**状態解決(state resolution v2)**と、
  ルームの DAG の保存・受け取り(`/send`、参加、backfill)は、Polyjuice に**ない**。ここが Matrix サーバーの大半の難しさで、
  間違えると権限の抜け穴になる(バンされた人が戻れる、など)。
- **tacchaka の芯「Pull-federation」自体は、連合の芯の上にしか乗らない。** だから順番は
  「連合の芯 → 古い歴史を捨てて、必要なときに取りに行く」になる。
- つまり **Polyjuice は「部品箱」で、「骨組み」は自分たちで組む。** 部品(署名、認可規則、ハッシュ、redaction、
  ID、リクエストの署名と検証、サーバー探し)はかなり揃っていて、そこは書かずに済む。

推し: **やる価値はある。ただし「連合なしのルーム」から始めて、連合は第 3 段に置く。**
第 2 段までで「sukhi の人どうしが Element などの Matrix アプリで話せる」ところまで小さく届き、
第 3 段に進むかを、その時点で決め直せる。

## 1. 調べたこと

### 1.1 tacchaka-matrix

- `sukhi-social/tacchaka-matrix` は Dendrite(Go)のフォーク。独自のコミットは改名と README の 2 つだけで、**実装はまだない**。
- 目標は README の 3 原則:
  1. **Pull-federation:** 古い歴史(メッセージとメディア)を手元に持たず、ユーザーが求めたときだけ、他のサーバーから取ってくる。
  2. **強い間引き:** typing や presence のような「うるさい」通信を入口で捨て、CPU と DB を守る。
  3. **クライアントとの協力:** lazy loading、バックグラウンドでの sync 停止、楽観的な UI を前提にして、サーバーの負担を減らす。
- 想定: 「全部の歴史を手元に持つより、サーバーを長く続けられることを大事にするコミュニティ」向け。

### 1.2 Polyjuice(gitlab.com/polyjuice、作者 Hubert Chathi)

| 部品 | 配布 | 動き | 中身 |
| --- | --- | --- | --- |
| `polyjuice_util` | hex 0.2.2(2021-12)、git は 2026-10 まで更新 | 動いている | canonical JSON、ed25519 署名と検証、各種 ID、**room version 1〜12 の認可規則(auth rules)**、content hash と reference hash、redaction、クライアント API の定義(約 70)。連合 API の定義は publicRooms のみ |
| `polyjuice_server` | **git のみ**、README に「不安定、API は変わる」 | 最後のコミット 2026-07 | Plug ベースの骨組み。「実装したい protocol だけ実装する」作り(実装しない機能には適切なエラーを返す)。X-Matrix 署名の検証、サーバー探し(well-known/SRV)、連合クライアントの汎用 `call/3`、サーバー鍵、well-known |
| `polyjuice_client` | hex 0.4.4(2021)、git は 2026-10 まで | 動いている | クライアント側。今回は不要 |
| `polyjuice_newt` | git | 2022 で止まっている | vodozemac(Olm/Megolm)の binding。サーバーには不要 |

**Polyjuice に無いもの(自分たちで書く):**

- **状態解決 v2**(room v12 の変更を含む)。`polyjuice_util` のコメントにも「範囲外」とある。
  sara で書いた試作(v2 と v2.1)が [sara/matrix/](../sara/matrix/README.md) にある。どうつなぐかは [`MATRIX_POLYJUICE_PLAN.ja.md`](MATRIX_POLYJUICE_PLAN.ja.md)。
- ルームの DAG の保存、forward extremities、soft-fail。
- 連合のエンドポイント: `/send`(トランザクション)、`make_join` / `send_join`、`/backfill`、`/get_missing_events`、`/state_ids`、`/event`。
  (`polyjuice_server` の汎用 `call/3` に、エンドポイントの定義を足す形で書ける)
- `/sync` の中身(`sync_helper` はあるが、何を返すかはサーバー側の仕事)。
- メディアの置き場。

**依存の衝突:** `polyjuice_server` は `hackney ~> 1.12`、sukhi は `hackney ~> 4.9`(ex_aws のため)。
そのままでは一緒に入らない。`polyjuice_util` は hackney に依存しないので、こちらは問題ない。

ライセンス: Polyjuice は Apache-2.0。sukhi(AGPL-3.0-or-later)に入れられる。

### 1.3 sukhi のアドオン(docs/ADDONS.md)

- `use SukhiFedi.Addon, id: :matrix` で宣言。`supervision_children/0`、`nats_subscriptions/0`、`env_schema/0`、`depends_on/0`。
- REST は api ノードの `SukhiApi.Capability`(`addon: :matrix`)。
- データは store が Ecto スキーマから作る(docs/STORE.md)。**アドオンは core のテーブル(`accounts`、`objects`)だけを参照できる。**
- 止めてもデータは消えない。`ENABLED_ADDONS` で選ぶ。

## 2. 形: sukhi の中の、小さな常駐サーバー

```
 Matrix アプリ (Element X など)          他の Matrix サーバー
        │  /_matrix/client/*                  │  /_matrix/federation/*, /_matrix/key/*
        ▼                                     ▼
 ╔════════════════════ gateway (Bandit/Plug) ═══════════════════╗
 ║  Polyjuice.Server.Plug.Matrix  ← server: SukhiFedi.Matrix    ║
 ║    ├ 認証: sukhi の OAuth トークン → Matrix のユーザー         ║
 ║    ├ 入口の間引き: typing/presence EDU を捨てる (原則 2)       ║
 ║    └ protocol 実装 (Room / BaseFederation / User / …)         ║
 ║  SukhiFedi.Matrix.Room     ルームごとの GenServer (DAG と現在の状態) ║
 ║  SukhiFedi.Matrix.StateRes 状態解決 v2 (自前)                  ║
 ║  SukhiFedi.Matrix.Retention 保持窓の外を捨てる (原則 1)        ║
 ║  SukhiFedi.Matrix.Pull     /backfill で取りに行く (原則 1)     ║
 ╚══════════════╤══════════════════════════════╤════════════════╝
                ▼                              ▼
      store (events, room_state,          delivery の Oban キュー
      matrix_devices, …)                  (送り出し: /send トランザクション)
```

- **認可規則・ハッシュ・署名・redaction は `polyjuice_util` をそのまま使う。** ここは書かない。
- **`polyjuice_server` は、使う部分(Plug、X-Matrix 検証、サーバー探し、protocol の定義)を取り込み、HTTP は sukhi の `Req` に置き換える**(§5 Q2)。
- ルームは「ルームごとに一つのプロセス」が DAG の先端と現在の状態を持つ。sukhi の「確かめは境界で一度、中では信じる」(CODE_STYLE)に合わせ、
  **外から来たイベントの検証は入口の一か所**(署名 → ハッシュ → 認可規則 → 状態解決)に集める。
- 送り出しは delivery の Oban に乗せる(ActivityPub の配達と同じ道)。NATS には何も永続させない(ARCHITECTURE §4.1)。
- **入口は一つ。** 押されて来たもの(`/send`)と、取りに行ったもの(`/backfill`、`/get_missing_events`)を、同じ入口で確かめる。
  これは [`FEDERATION_REDUCER.md`](FEDERATION_REDUCER.md) が ActivityPub で考えている「push と pull を一つの入口にまとめ、束ごとに一度 reducer を回す」と同じ形で、
  状態解決も「今の状態 + 束のイベント → 次の状態」の reducer として書ける。

## 3. 3 原則を、どう作るか

### 原則 1: Pull-federation(古い歴史を持たない)

名前が近いが、sukhi の [`PULL_FEDERATION.md`](PULL_FEDERATION.md)(ActivityPub で「知らせてから、取りに来てもらう」)とは別物。
tacchaka の Pull-federation は「**古いものを捨てて、要るときに取りに行く**」。混ざらないよう、コードでは `Matrix.Retention` と `Matrix.Pull` と呼ぶ。

**捨ててよいもの・いけないもの:**

- 捨ててよい: 保持窓(例: 30 日)より古い、**他サーバー発**のメッセージイベントの本文、他サーバーのメディアのキャッシュ。
- 捨ててはいけない: ルームの**現在の状態**と、それを支える**auth chain**、保持窓の境目での状態の写し。
  (これを捨てると、新しいイベントの認可ができなくなる)
- **推し: sukhi の人が書いたイベント(自サーバー発)は捨てない。** Matrix では、イベントの「原本」は書いた人のサーバーにある、と考えると、
  他サーバー発のものは「原本のあるところへ取りに行けばよい」。自サーバー発を捨てると、原本がこの世から消えることがある。
  これは ActivityPub の「`id` の先に原本がある」と同じ考え方で、sukhi の他の部分とも話が合う。

**取りに行く流れ:**

1. クライアントが `/messages`(さかのぼり)で保持窓の外に来る。
2. そのルームに今いるサーバーへ `/backfill` を投げる(原本のサーバーを優先、だめなら他)。
3. 受け取ったイベントは**署名とハッシュを確かめてから**返す。保存はしない(短い間だけキャッシュ)。
4. 取れなかったら、「この先は、いまは取れません」と正直に返す(穴を黙って埋めない)。

**注意:** sukhi だけがいるルーム(相手が全員 sukhi の人)では、他サーバー発のイベントはない。
相手のサーバーが消えたルームでは、捨てた分は取り戻せない。これは tacchaka の割り切りそのもので、利用者に先に書いておく。

### 原則 2: 強い間引き

- presence は**実装しない**(Polyjuice は実装しない protocol に適切に応える)。
- 外から来た `/send` の EDU のうち、`m.typing` と `m.presence` を入口で捨てる。自分の typing も外へ出さない(設定で選べるようにはする)。
- 入口でのレート制限は、sukhi の既存の仕組み(gateway の一か所)に乗せる。

### 原則 3: クライアントとの協力

- `/sync` はフィルタ必須寄りにし、`lazy_load_members` を既定にする。
- `/sync` の `timeline` の上限を小さくし、続きは `/messages` で取らせる。
- Simplified Sliding Sync(Element X が使う)を入れるかは、第 5 段で決める。

## 4. 段階

| 段 | 届くもの | 主に書くもの | Polyjuice から使うもの |
| --- | --- | --- | --- |
| **0. 下ごしらえ** | `polyjuice_server` の取り込みと HTTP の置き換え。アドオン `:matrix` の空の骨組み | 依存の整理 | 全部 |
| **1. 名乗る** | `/.well-known/matrix/{server,client}`、サーバー鍵 `/_matrix/key/v2/server`、`/_matrix/federation/v1/version`。連合テスターで通る | 署名鍵の保管 | 鍵、well-known、X-Matrix |
| **2. 連合なしのルーム** | sukhi の人どうしが Matrix アプリで話せる(作成、参加、送信、`/sync`、`/messages`、redaction)。ログインは sukhi の OAuth | ルームのプロセスと保存、`/sync`。DAG は一本道なので状態解決はまだ要らない | 認可規則、ハッシュ、redaction、Plug |
| **3. 連合** | 他サーバーのルームに入れる・来てもらえる。typing/presence を捨てる(原則 2) | **状態解決 v2**、`/send` の受け取りと soft-fail、`make_join`/`send_join`、`/state_ids`、`/get_missing_events`、送り出しキュー | 連合クライアント、サーバー探し、署名検証 |
| **4. Pull-federation** | 保持窓の外を捨て、必要なときに取りに行く(原則 1) | 捨てる仕事(Oban cron)、`/backfill` で取りに行く道 | — |
| **5. 仕上げ** | E2EE のための端末鍵と to-device、メディア、lazy loading(原則 3)、必要なら Sliding Sync | 端末鍵の保管、メディアの道(sukhi の media proxy を使う) | device key / key backup / send_to_device の protocol |

- 第 2 段で一度止まって、**使ってみてから第 3 段に進むかを決め直す**のが推し。
- 第 3 段は Complement(Matrix の公式の互換テスト)で測る。状態解決は、他の実装(gomatrixserverlib、Synapse)のテストを読み、同じ入力で同じ答えになることを確かめる。

### ちょっとした思いつき

- **sukhi のコミュニティと Matrix のルームを、同じサーバーの中でつなげる。** COMMUNITY_SUPPORT.md §7 の橋は、
  外の Matrix サーバーに application service として付けるつもりだったが、sukhi 自身が Matrix を話すなら、橋は同じプロセスの中の関数呼び出しになる。
  一方向の中継(案 A)が、bot のトークンなしで書ける。
- **保持窓の外を「遠くの記憶」として見せる。** web-next で Matrix のルームを見せるなら、取りに行った古い発言は
  少し薄い色で、「元のサーバーから借りてきたもの」とわかるようにする。捨てる設計を、隠さずに見せる。

## 5. 決めたいこと

**Q1. 形。** sukhi の中のアドオン(この案)か、tacchaka(Go)を横に置いて、アドオンはログインとアカウントのつなぎだけにするか。
- 推し: **アドオン。** 横置きは早く動くが、tacchaka 側の 3 原則は結局 Go で書くことになり、Dendrite の重さ(NATS JetStream、別 DB)も sukhi の小さなサーバー(768MB の構成)に乗る。
  アドオンなら、保存・配達・ログイン・間引きを sukhi の一か所に寄せられる。

**Q2. Polyjuice の取り込み方。** `polyjuice_server` を git の固定コミットで依存にするか、使う部分を取り込む(vendor)か。
- 推し: **`polyjuice_util` は依存、`polyjuice_server` は使う部分だけ取り込み、HTTP を `Req` に置き換える。** hackney の版が衝突するため。
  (hex の 0.2.2 は 2021 年のもので room v12 がないので、git の固定コミットにする。詳しくは [`MATRIX_POLYJUICE_PLAN.ja.md`](MATRIX_POLYJUICE_PLAN.ja.md))
  取り込んだ部分の変更は、できれば上流に返す。

**Q3. Matrix のサーバー名。** `sukhi.social` にするか、`matrix.sukhi.social` などにするか。
- **決まり(2026-12-14、ひなた): `sukhi.social`。** コードでは `DOMAIN` をそのままサーバー名にする([`MATRIX_POLYJUICE_PLAN.ja.md`](MATRIX_POLYJUICE_PLAN.ja.md) §4.2)。
- **一度決めたら変えられない**(Matrix の ID に入るため)。推し: `sukhi.social`(ユーザー ID が fediverse の名前と同じになる。配信は well-known の委任で 443 に寄せられる)。

**Q4. 保持窓と、捨てないもの。**
- 推し: 30 日。**自サーバー発のイベントは捨てない。** 他サーバーのメディアは 7 日。運営者が `.env` で変えられる。

**Q5. 第 2 段で止まって決め直すか。**
- 推し: 止まる。sukhi の人どうしで使ってみて、Matrix アプリでの体験が良ければ連合へ。

**Q6. E2EE を最初の連合(第 3 段)に含めるか。**
- 推し: 含めない(第 5 段)。ただし、E2EE のないルームしか作れないことを、作るときに伝える。

**Q7. 大きなルームへの参加をどうするか。** 何万人もいるルームに入ると、参加の時点で大量の状態が来る。
- 推し: 第 3 段では、参加できる人数の上限を運営者が決める(既定は小さめ)。部分状態参加(faster joins)は後回し。

## 6. 危ないところ

- **状態解決の間違いは、権限の抜け穴になる。** 自前で書く部分のうち、一番慎重に。テストは他の実装の答えと突き合わせる。
- **上流が一人で、`polyjuice_server` は「不安定」。** 取り込みにすることで、上流の変更に振り回されないが、保守は自分たちで持つ。
- **Matrix の仕様は進み続ける**(room version、認証、Sliding Sync)。追いかける手間が、ずっと続く。
- **store が DAG に向くか。** イベントは追記が多く、参照(prev_events、auth_events)をたどる。ecto_hosi / Datalevin で
  たどりが速いかを、第 2 段の前に小さく測る。
- **捨てた歴史は、相手が消えたら戻らない。** tacchaka の割り切りとして、利用者向けの文書に先に書く。

## 出典

- tacchaka-matrix: https://github.com/sukhi-social/tacchaka-matrix (README)
- Polyjuice: https://uhoreg.ca/programming/matrix/polyjuice 、https://gitlab.com/polyjuice
- polyjuice_util / polyjuice_client: https://hex.pm/packages/polyjuice_util 、https://hex.pm/packages/polyjuice_client
- Matrix v1.15(OAuth 2.0 のログイン): https://matrix.org/blog/2025/06/26/matrix-v1.15-release/
