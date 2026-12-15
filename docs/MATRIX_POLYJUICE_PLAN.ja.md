<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
# Polyjuice を sukhi に入れる順番(案)

> **意図:** [`MATRIX_TACCHAKA_PLAN.ja.md`](MATRIX_TACCHAKA_PLAN.ja.md) で決めた「Matrix をアドオン `:matrix` として持つ」を、
> Polyjuice のどの部品を、どの形で、どの順に入れるかまで下ろす。sara で書いた状態解決([`sara/matrix/`](../sara/matrix/README.md))と、
> どこで手をつなぐかも決める。
> **読む人の困りごと(仮説):** 「最初の PR に何を入れればいいのか。Polyjuice と sara と sukhi の決まりごと(CODE_STYLE)が、どこでぶつかるのか。」
>
> 状態: **案。コードはまだない。** 調べた日: 2026-12-14(Polyjuice は git の中身を読んで確かめた。動かしてはいない)。

## 0. 先に答え

- **`polyjuice_util` は、git の固定コミットで依存にする。** hex の 0.2.2 は 2021 年のもので、room version 12 がない。
  git の `2029730`(2026-10-15)には v1〜v12 の認可規則、canonical JSON、ed25519、content hash と reference hash、redaction、ID の読み取りがある。
- **`polyjuice_server` は依存にしない。** Plug の組み方と protocol の形だけを写し、HTTP の部分(サーバー探しと連合クライアント)は sukhi の道具で書き直す。
  hackney の版がぶつかる(1.12 と 4.9)だけでなく、サーバー探しが**リダイレクトを追う**ので、sukhi の外向きの決まり(CODE_STYLE §6)に合わない。
- **「このイベントはルームに入ってよいか」を決める場所は一つにする。** `SukhiFedi.Matrix.Rules` という入口を作り、
  その後ろに **polyjuice_util の認可** と **sara の認可と状態解決** を、[`native-seams.md`](native-seams.md) と同じ「主と影」の形で並べる。
  - 第 2 段(連合なし)は polyjuice_util が主、sara が影。
  - 第 3 段(連合)で sara を主にする(状態解決は sara にしかないので、認可も同じ場所に寄せる)。polyjuice_util が影に回る。
- **sara は、sara2c で作った実行ファイルを Port で動かす。** 1 行の JSON で頼み、1 行で答える形は、もうできている(`sara/matrix/runtime/`)。

## 1. Polyjuice の中身(読んで確かめたこと)

### 1.1 `polyjuice_util`(使う)

| 部品 | 何をするか | sukhi での使い道 |
| --- | --- | --- |
| `Polyjuice.Util.JSON` | `canonical_json/1`、`sign/3`、`verify/3` | PDU とサーバー鍵の署名の確かめ。送り出す PDU への署名 |
| `Polyjuice.Util.Ed25519` | 鍵の読み書き。中は OTP の `:crypto` | サーバー鍵。NIF は増えない |
| `RoomVersion.compute_content_hash/2`、`compute_reference_hash/2`、`redact/2` | ハッシュと redaction(room version ごと) | 入口で content hash を確かめ、event_id を作る。redaction した形で署名を確かめる |
| `RoomVersion.parse_event_id/2`、`parse_room_id/2`、`Identifiers.*` | ID の形の確かめ(v12 のルーム ID も) | 入口で、形の悪い ID を落とす |
| `RoomVersion.authorized?/5` | 1 つのイベントを、状態に照らして認可する(v1〜v12、knock・restricted・第三者の招き・v12 の creators を含む) | 第 2 段の主。第 3 段からは影 |
| `Api.ClientServer.*`(約 70)、`Api.Types.*` | クライアント API の型 | `polyjuice_server` を写すときに、そのまま使う |

`authorized?/5` は、中で何が起きても `false` を返す(例外を全部つかまえる)。認可で落ちる側に倒れるので、主にしても危なくない。

依存として付いてくるもの: `drops`(作者のフォーク、git 固定)、`uniq`、`jason`(sukhi にもう入っている)。
**状態解決は入っていない**(V2 モジュールのコメントに「このモジュールの範囲外」とある)。

### 1.2 `polyjuice_server`(写す)

| 部品 | 中身 | どうするか |
| --- | --- | --- |
| `Plug.Matrix` と、その下の `Plug.Client`・`Plug.Federation`・`Plug.Key`・`Plug.WellKnown` | `server:` に渡したものが実装している protocol だけを答え、残りは Matrix のエラーで返す | **写す。** gateway の router から `/_matrix` と `/.well-known/matrix` を渡す |
| `Protocols.*`(Room、BaseFederation、User、DeviceKey、SendToDevice、…) | サーバーが実装する約束(protocol) | **写す。** `SukhiFedi.Matrix.Server` が、要るものだけ実装する |
| `Federation.Authentication` | X-Matrix の署名と確かめ | **確かめの部分を写す。** 鍵が手元にないとき、自分で取りに行く道は外す |
| `Federation.Discover` | well-known と SRV でサーバーを探す。hackney で `follow_redirect: true` | **書き直す** |
| `Federation.Client` | 連合への汎用の `call/3`。hackney と TLS | **書き直す** |
| `SyncHelper`、`SyncToken`、`Room.strip_state/1` | `/sync` の組み立ての手伝い | 写して、第 2 段で使うかを決める |

上流は「不安定、API はいつでも変わる」と書いている。最後のコミットは 2026-07-04(`a6b2b88`)。写したものは `elixir/lib/sukhi_fedi/matrix/polyjuice/` に置き、
もとのライセンス(Apache-2.0)の見出しと、どのコミットから写したかを残す。直したところは、できれば上流に返す。

## 2. CODE_STYLE の層に置くと

外から来たイベントが通る順に並べる。どの確かめも、ここに書いた一か所でしかしない。

| 層 | Matrix で何をするか | 置き場所 | 使う部品 |
| --- | --- | --- | --- |
| Transport | `/_matrix/*` を受ける。体の大きさの上限 | `Matrix.Plug`(写した `Plug.Matrix`) | polyjuice_server(写し) |
| Verify(誰が話しているか) | X-Matrix の署名。クライアントは sukhi の OAuth トークン | `Matrix.Auth.verify_request/2` | `Polyjuice.Util.JSON.verify/3` |
| Verify(イベントそのもの) | 送り手のサーバーの署名、content hash、event_id(reference hash)、第三者の招きの `signed` | `Matrix.Pdu.verify/2` | `compute_content_hash`、`compute_reference_hash`、`redact`、`JSON.verify` |
| Normalize | PDU を一度だけ読んで、型のある `%Matrix.Pdu{}` にする。v10 からの「power_levels の値は整数だけ」もここで見る(状態によらない規則なので) | `Matrix.Pdu.parse/2` | `parse_event_id`、`Identifiers` |
| Context(入ってよいか) | 認可と状態解決 | **`Matrix.Rules`(一か所)** | 主と影(§3) |
| Context(保存) | DAG と現在の状態をルームのプロセスに持ち、store に書く | `Matrix.Room` | — |
| Egress | サーバー探し、`/send` の送り出し、鍵の取りに行き、`/backfill` | `Matrix.Federation.Client`。delivery の Oban キュー | `UrlGuard.safe?/1`、`Fedi.HttpFetch` と同じ形 |
| Render | クライアントイベント、`/sync` の形 | `Matrix.View` | `Room.strip_state/1`、`to_client_event`(写し) |

- **sara に来るのは、Verify と Normalize を通ったイベントだけ。** これは、もう `sara/matrix/wire.sara` が決めている約束
  (呼ぶ側が `event_id` と `verified_keys` を足す。署名とハッシュは呼ぶ側で確かめておく)と同じ。
- 鍵を取りに行く道は、Polyjuice のものではなく、Egress の一か所(`UrlGuard` を通る)を使う。Polyjuice の `Authentication.verify` が自分で取りに行くところは外す。
- 送り出しは、ActivityPub と同じく delivery の Oban に乗せる。送り出す PDU への署名は、送る直前に一か所で(`Matrix.Pdu.sign/2`)。

## 3. 「入ってよいか」の一か所: `Matrix.Rules`

```
Matrix.Room ──► Matrix.Rules.check/3, resolve/3 ──► 主 (答えを返す)
                                              └──► 影 (同じ入力で走らせ、食い違いを記録するだけ)
```

| 実装 | できること | 第 2 段 | 第 3 段から |
| --- | --- | --- | --- |
| `Rules.Polyjuice` | `check`(1 つのイベントの認可)だけ | 主 | 影(`check` だけ比べる) |
| `Rules.Sara` | `check` と `resolve`(状態解決 v2・v2.1) | 影 | 主 |

- [`native-seams.md`](native-seams.md) の `SukhiFedi.Backend` の形をそのまま使う(`:backends` で主、`:shadow_backends` で影)。
  食い違いは、ルーム ID とイベントの種類と、どちらが何と答えたかだけを記録する(本文は残さない)。
- **影は答えを変えない。** 第 2 段で sara が何を言っても、主の polyjuice_util の答えが使われる。
- 第 3 段で主を替えるのは、**第 2 段の影で食い違いが出なくなってから**。食い違いが出たら、どちらが仕様に合っているかを確かめて直す。
  ただし `resolve` は sara にしかないので、比べる相手は他の実装のテスト(§5)になる。
- 一か所に寄せる理由: 状態解決は、中で何度も認可を回す(反復の認可)。認可を polyjuice_util、状態解決を sara に分けると、
  「入ってよいか」が二か所で決まり、いつか食い違う。CODE_STYLE §0 の「一つの性質は一か所に」を守るため、第 3 段からは sara に寄せる。

### 3.1 sara の側に足すもの

- **`check` の頼み。** いまの `wire.sara` は `resolve` だけ。1 つのイベントを、渡した状態に照らして認可する頼みを足す。
  `/send` の 3 つの確かめ(auth_events に照らして、イベントの前の状態に照らして、いまの状態に照らして = soft-fail)は、これを 3 回呼ぶ。
- **状態でないイベントの認可。** いまは「入口の仕事」として外してある。`check` を足すなら、メッセージの送り手が join しているか、種類ごとの権限の値、も sara に入れる。
- **状態解決 v1**(room version 1)は書かない(§6 Q4)。v1 のルームには「対応していない room version」と答える。
- **power_levels の「書いていない」と「既定の値」の区別。** polyjuice_util は区別している。第 2 段の影で食い違いが出るはずなので、そこで直す。

### 3.2 Port のつなぎ方

- sara2c の実行ファイルを、`Matrix.Rules.Sara` の下で、いくつかの常駐の Port として持つ。ルーム ID のハッシュで振り分け、**同じルームはいつも同じ Port**に行くようにする(順番が入れ替わらない)。
- 1 行の JSON で頼み、1 行で受ける(`{:line, …}`)。2000 人の部屋の大きな頼み(930KB)で 0.31 秒。
- 時間の上限を決め、超えたら Port を止めて起動しなおす。その頼みは**落ちる側**(イベントは入れない、状態は変えない)に倒す。
- sara の側の実行時エラーは、標準エラーに書いて終了コード 1 で止まる。Port の終わりを見て起動しなおし、同じく落ちる側に倒す。
- 頼みの大きさは、入口(Transport)の上限で抑える。JSON の深さは pn_io が 512 で止める。数は整数だけ(Matrix の canonical JSON も整数だけなので合う)。

### 3.3 sara の実行ファイルを、どう作るか

- sara2c は OCaml(cotta)。gateway の image は `elixir:1.20-alpine` で、OCaml はない。
- 推し: **sara2c が出した C を、リポジトリに置く**(`sara/matrix/runtime/gen/serve.c`、生成物と書いておく)。image の build では C だけを cc でコンパイルする。
  CI で sara2c をもう一度走らせ、置いてある C と同じかを確かめる(違えば落とす)。
- もう一つの道: Dockerfile に OCaml の build 段を足して、そこで sara2c を走らせる。image の build が重くなり、cotta と saralib-std の版を image の側でも固定する手間が増える。
- **した(2026-12-15):** `elixir/Dockerfile` と `combined/Dockerfile` に `sara-matrix` 段を足した。Alpine(musl)で `gen/serve.c` をコンパイルし、`runtime/test.sh` が通ってから実行ファイルを残す。
  image では `/opt/sukhi/bin/matrix-stateres` に置き、`MATRIX_SARA_BIN` を既定でそこに向ける。動くのは matrix アドオンが有効なときだけ(影として)。`MATRIX_SARA_BIN=`(空)で止まる。
  musl の `<stddef.h>` には C23 の `unreachable()` がないので、`cc.sh` が先に `runtime/c23.h` を読ませる(生成物の C は触らない。sara2c の側で足せば要らなくなる)。
  CI(`sara.yml`)はこの段だけを docker で作って確かめる。生成物と sara の元が合っているかの確かめ(`check-gen.sh`)は、まだ CI にない。

## 4. 段階

[`MATRIX_TACCHAKA_PLAN.ja.md`](MATRIX_TACCHAKA_PLAN.ja.md) §4 の段に、Polyjuice と sara の作業を当てたもの。

| 段 | Polyjuice で入れるもの | sara で入れるもの | 終わりの目印 |
| --- | --- | --- | --- |
| **0. 下ごしらえ** | `polyjuice_util` を git 固定で依存に。Elixir 1.20 / OTP 28 で `--warnings-as-errors` が通るかを最初に確かめる。`polyjuice_server` の Plug と protocol を写す(HTTP なし) | sara2c の C を置き、image の中で cc でコンパイルする道を作る。CI で C が古くないかを見る | アドオン `:matrix` が空のまま起動し、`/_matrix/*` が全部「未実装」のエラーで答える |
| **1. 名乗る** | サーバー鍵(ed25519、`Polyjuice.Util.Ed25519`)、`/_matrix/key/v2/server`、`/_matrix/federation/v1/version`、well-known | — | 連合テスター(federationtester)で鍵と版が見える |
| **2. 連合なしのルーム** | `authorized?/5` を `Matrix.Rules` の主に。ハッシュ、redaction、`parse_*`。クライアント API(作成、参加、送信、`/sync`、`/messages`、redaction) | `check` の頼みを足し、`Rules.Sara` を**影**で動かす | sukhi の人どうしが Element で話せる。影の食い違いが、一定の期間ゼロ |
| **3. 連合** | X-Matrix の確かめ(写し)、サーバー探しと連合クライアント(書き直し)、`Matrix.Pdu.verify/2` | `Rules.Sara` を**主**に、polyjuice_util を影に。`/send` の 3 つの確かめと soft-fail、`make_join`/`send_join` の後の状態解決 | 他のサーバーのルームに入れる。Complement の連合のテストのうち、決めた一組が通る |
| **4. Pull-federation** | — | — | 保持窓の外を捨て、`/backfill` で取りに行く(Polyjuice には部品がない。`Matrix.Pdu.verify/2` を同じく通す) |
| **5. 仕上げ** | `DeviceKey`・`SendToDevice`・`KeyBackup` の protocol(写し) | — | E2EE のルームで話せる |

- 第 0 段は、**一つの PR に収まる大きさ**にする。中身は「依存を足す」「写したものを置く」「空のアドオン」「C のコンパイル」だけで、動くものは何も変わらない。
- 第 2 段の終わりで、TACCHAKA_PLAN の Q5 のとおり一度止まり、第 3 段に進むかを決め直す。

### 4.1 第 0 段でしたこと(2026-12-14)

- アドオン `:matrix`(`SukhiFedi.Addons.Matrix`)。**instance.json の `"addons": {"matrix": true}` がないと動かない**(`ENABLED_ADDONS=all` でも)。
  ID にサーバー名が入って後から変えられないので、運営者が選んだときだけにした。`SukhiFedi.Addon.Registry` の `@opt_in` に、nodeinfo_monitor と並べた。
- 入口: router の `match "/_matrix/*_"` → `SukhiFedi.Matrix.Plug`。いまは全部 404 `M_UNRECOGNIZED`。アドオンが止まっているときは、ほかの道と同じ 404。
- `polyjuice_util` を git の `2029730` で依存に(mix.lock に drops とともに書いた)。仕様の付録の答え(canonical JSON、署名)と合うかの試しを置いた。
- sara の C: `sara/matrix/runtime/gen/serve.c`(生成物)。`gen.sh` が sara2c で作り、`cc.sh` が C だけでコンパイルし、`check-gen.sh` が古くないかを見る。
  作った sara2c の版は `runtime/TOOLCHAIN`。CI(`.github/workflows/sara.yml`)は C から作って答えを確かめる。

**後に回したもの:**

- `polyjuice_server` の写し。8600 行あり、使わないうちに写しても確かめようがない。**使う段で、使う分だけ写す**(第 1 段で Key・WellKnown・version、第 2 段で Client と Room)。
- image の中での sara のコンパイル。使うのは第 2 段(影)からなので、そのときに Dockerfile(gateway と combined)に足す。
- CI での `check-gen.sh`。cotta(OCaml)を CI で取ってこられるかが、まだ分からない。

### 4.2 第 1 段でしたこと(2026-12-14)

- **サーバー名は `sukhi.social`**(ひなたが決めた。TACCHAKA_PLAN の Q3)。コードでは、インスタンスの `DOMAIN` をそのままサーバー名にする(`SukhiFedi.Matrix.server_name/0`)。
  別の設定は作らない。Matrix の ID が fediverse の名前と同じ形になる。
- **サーバー鍵**: 表 `matrix_server_keys`(AccountRepo)。最初に使ったときに作り、`slot = "current"` の一つで署名する。`slot` は一意なので、二つのノードが同時に作っても一つになる。
  鍵は消さない(古い鍵は `slot` を外し、`expired_at` を付けて old_verify_keys に残す。入れ替えの手順は、まだ作っていない)。
  読み書きは `SukhiFedi.Matrix.ServerKeys` だけ。秘密の半分 `signing_seed` は `redact: true` で、`RpcGate` の秘密の一覧にも入れた。
- **入口**(`SukhiFedi.Matrix.Plug`。どれも呼ぶ側の署名は要らない):
  - `GET /_matrix/key/v2/server`(古い形 `/{keyId}` も同じ答え): 鍵の文書。今の鍵で署名、有効は 1 日(Synapse と同じ)。
  - `GET /_matrix/federation/v1/version`: `sukhi-fedi` と版(nodeinfo と同じ VERSION)。
  - `GET /.well-known/matrix/server`: `{"m.server": "sukhi.social:443"}`。8448 ではなく、サイトと同じ 443 で受ける。
  - `GET /.well-known/matrix/client`: `{"m.homeserver": {"base_url": "https://sukhi.social"}}`。CORS を付ける。
  - 知っている道に別のメソッドは 405 `M_UNRECOGNIZED`、知らない道は 404 `M_UNRECOGNIZED`。
- router の戸は二つ(`/_matrix/*` と `/.well-known/matrix/*`)。アドオンが入っているかの確かめは router の一か所(`matrix/1`)。
- nginx の休み中の振り分けで、`/_matrix` を「機械」の側に入れた(HTML の頁を返さない)。
- `polyjuice_server` から写したものは、ない。鍵の文書は `Polyjuice.Server.Plug.Key` の形にならって書き直した(30 行ほどで、こちらの表に合わせるほうが短い)。
  well-known と version も、Plug.Router ごと写すより短いので書いた。写すのは、第 3 段の X-Matrix の確かめから。

**まだのもの:** 鍵の入れ替え。連合テスター(federationtester)で見るのは、sukhi.social で addon を入れてから。

### 4.3 第 2 段で進めていること(2026-12-14 から)

区切りごとに積む。2a(判断の入口)、2b(イベントの組み立て: ハッシュ、event_id、署名)、2c(ルームとイベントの保存)、2d(ルームごとのプロセス)、2e(クライアント API とログイン)。

**2a 判断の入口(済み):**

- `SukhiFedi.Matrix.Rules.check(event, state)` が「入ってよいか」の一か所。`SukhiFedi.Backend` の seam `:matrix_rules` を通す。
  主は `Rules.Polyjuice`(`authorized?/5`)。room version は create イベントから読み、1 と知らない版は規則の前に断る(§6 Q4)。
- `auth_events` は両方とも渡さない(`nil`)。イベントが正しい auth_events を挙げているかは入口の仕事で、sara の `wire.sara` と同じ分け方にした。
- sara に `check` の頼みを足した(`{"check": PDU, "auth": [PDU…]}` → `{"allowed":true,"event_id":…}` か `{"rejected":理由}`)。
- `Rules.Sara` は sara の実行ファイルを Port で持つ GenServer。頼みは一つずつで、答えを待ってから次を読む。2 秒を超えたら Port を止め、次の頼みで起動しなおす。どちらも「入れない」側。
  `MATRIX_SARA_BIN` があるときだけ動き、そのときは影になる(食い違いをログに書き、答えは使わない)。
- §3.2 の「ルームで振り分ける、いくつかの Port」は、まだ一つ。第 2 段の送り手はこのサーバーの人だけなので足りる。影は主と同じ流れで呼ばれるので、遅いと最大 2 秒イベントが遅れる。
- 試し: room version 11 と 12 で、create、参加者のメッセージ、参加していない人のメッセージ、公開と招待制への参加、力の足りない状態イベント、作った人の状態イベント。polyjuice_util と sara が同じ答えになるかを、C コンパイラがあるところで(CI も)確かめる。

**2b イベントの組み立て(済み):** `SukhiFedi.Matrix.Pdu.seal/4`。中身のハッシュ → redaction した形に署名 → 参照ハッシュから event_id。
仕様の付録「Signing events」の例と同じ答えになることを試しで見ている。room version 12 のルーム ID は create イベントの ID から作る(`Pdu.room_id/2`)。

**2c 保存(済み):** store(hosigraph)に 3 つの view。`matrix_rooms`(ルーム ID と版)、`matrix_events`(イベントを丸ごと `pdu` に、引く欄を外に)、
`matrix_state`(`{type, state_key}` ごとに、いまの状態を持つイベント。`m.room.member` の membership を写して、参加しているルームを一度で引く)。
どれも持ち主はいない(ルームは作った人より長く残る)。読み書きは `SukhiFedi.Matrix.Store` だけ。イベントの束と状態の変化は一度の書き込み。
並び(`/sync`、`/messages`)は記録の id(保存した時刻の順)。

**2d ルームのプロセス(済み):** `SukhiFedi.Matrix.Room`(ルームごとの GenServer、Registry と DynamicSupervisor はアドオンが持つ)。
いまの状態と最新のイベントを持ち、次のイベントを一つずつ作る: auth_events を仕様のとおり選ぶ → 封をする → `Matrix.Rules` に聞く → store に書く。
10 分なにもなければ止まり、次に頼まれたとき store から読みなおす。純粋な部分は `Matrix.Room.Events`。
- 新しいルームの版は、頼まれなければ **12**(10 と 11 も作れる)。最初の状態: 作った人の参加、power_levels、join_rules(private_chat は招待制、public_chat は公開)、history_visibility は shared、名前・トピック・招待。
- redaction は、送り手本人か redact の力がある人なら中身を消す(store と、いまの状態の両方)。規則は redaction 自体を通す(v3 から)ので、消すかどうかはここで決める。
- 署名の鍵はメッセージに乗せない(関数で渡し、封をするところで取り出す)。プロセスが落ちたときの記録に、最後のメッセージが出るため。

**2e クライアント API とログイン(書いた、CI で確かめ中):** ログインは Matrix 1.15 の OAuth 2.0 に合わせる(§6 で決めた)。新しいしくみは作らず、sukhi の OAuth に足す。
- sukhi の OAuth: 秘密を持たない公開クライアント(`oauth_apps.public_client`)。公開クライアントは PKCE が必ず要り、refresh と revoke は client_id だけ。秘密を送ってきたら断る。この判断は `OAuth.authenticate_client/2` の一か所。
  スコープ `urn:matrix:client:device:<id>`(id は 10 文字以上の unreserved 文字)は、`urn:matrix:client:api:*` を持つアプリだけが名乗れる。同意画面は `response_mode`(query か fragment)を通し、Matrix のスコープを読める言葉で出す。
- 動的登録(RFC 7591): `POST /_matrix/client/unstable/social.sukhi/oauth/register`。`SukhiFedi.Matrix.ClientRegistration` が決める。client_uri は https で、このサーバーの host は不可(同意なしで通る自分の web と見分けがつかなくなるため)。
  redirect は、web なら client_uri の host 以下の https、native なら host を逆に書いた独自スキーム(`io.element.app:/callback`)か loopback の http。公開クライアントだけ、上限は `urn:matrix:client:api:*`。アドオンが有効なときだけ開く。
- 入口の確かめ: `SukhiFedi.Matrix.Client.Auth` の一か所。Bearer → token が生きている → 人のアカウント(client credentials は不可) → ローカルで止められていない → api のスコープと、ちょうど一つの device。期限切れは `M_UNKNOWN_TOKEN` に `soft_logout`。
- `SukhiFedi.Matrix.Plug` が道案内(誰でもよい口と、人が要る口。人が要る口は先に Auth)。`SukhiFedi.Matrix.Client` が中身: versions、auth_metadata、whoami、capabilities、filter(受け取るだけ)、createRoom、join(ルーム ID だけ)、leave、invite、send、state、redact、members、joined_members、messages、sync。
- 読めるのは、いま参加しているルームだけ。招待できるのはこのサーバーの人だけ(連合まで)。
- 送信の transaction ID は `device/txnId` としてイベントの記録に残し、同じものが来たら同じ event_id を返す。ルームのプロセスの中で確かめるので、二重に作られない。送った端末には `unsigned.transaction_id` で返す。
- `/sync`: 最初は参加しているルームの状態と新しい 20 件、それと招待。次からは `since` の後だけ。何もなければ `timeout`(最大 30 秒)まで待ち、ルームが鳴らしたら(`SukhiFedi.Matrix.Wake`)もう一度見る。トークンは記録の id。
- まだ返さないもの: filter の中身、account data と push rules(§4.4 で足した)、presence、typing、receipts、to-device、鍵と E2EE、ルームの別名、プロフィール。
- 知っている弱いところ: 記録の id は UUIDv7 なので、同じ瞬間に別のルームで書かれたものが、まれに sync の境目で抜ける。Wake はノードの中だけ(ルームのプロセスと同じ)。

**まだのもの:** なし(image の中での sara のコンパイルは §3.3)。

### 4.4 連合の前に足すもの(2026-12-15 から)

第 2 段のあと、第 3 段(連合)には進まずに止めた(2026-12-15)。連合がなくても Element で普通に使うのに要るものを、PR を一つずつ重ねて足す。順番は、account data と push rules、プロフィール、メディア、E2EE の鍵。そのあと、あると気持ちいいもの(入力中、既読、端末の一覧、ルームの別名と公開一覧)。状態解決 v1、署名の確かめ、ACL は連合のときに。

**account data と push rules:**
- account data は `SukhiFedi.Views.MatrixAccountData` に、`{user_id, room_id, type}` で一つ(アカウント全体は room_id が "")。中身はクライアントの JSON。書くたびに `stream` に新しい UUIDv7 を入れ、`/sync` はそれがトークンより後のものを返す。記録の id は中身が変わっても同じなので、トークンには使えない。
- 読み書きできるのは本人だけ。この確かめは `SukhiFedi.Matrix.Client.AccountData` の一か所。書いたら本人の `/sync` を鳴らすので、別の端末にすぐ届く。`m.push_rules` と `m.fully_read` はサーバーが書くもの(仕様)なので、ここからは書けない(405 `M_BAD_JSON`)。
- push rules は `SukhiFedi.Matrix.PushRules`。仕様の既定の規則を人ごとに埋めて作り、残すのは本人が変えたところだけ(自分の規則と、既定の on/off・actions)。仕様の既定が変わっても、全員に届く。クライアントには、いつも全体の形で見せる(`/pushrules/`、account data の `m.push_rules`、`/sync`)。
- 規則は返すだけで、サーバーでは走らせない(通知の数え上げと push gateway は、まだ)。
- 知っている弱いところ: 同じ人が二つの端末で同時に規則を変えると、後のほうだけが残る。

**プロフィール:**
- `SukhiFedi.Matrix.Client.Profile`。Matrix の名前は sukhi のアカウントの表示名そのもの。プロフィールは sukhi の一つだけなので、変えるのは sukhi の設定から。Matrix からの `PUT` は断る(capabilities も `m.set_displayname` は off)。
- 見えるのはこのサーバーの人だけ(連合まで)。止められた、消されたアカウントは見つからない扱い。
- アバターは、ここにアップロードされたものなら `mxc://` にして返す(下のメディア)。ほかから取ってきたものは、まだ出さない。参加のときのメンバーイベントにも、表示名とアバターを乗せる。

**メディア:**
- `SukhiFedi.Matrix.Client.Media`。置き場所は sukhi のアップロードと同じ(`SukhiFedi.Addons.Media.create_from_upload/3`: オブジェクトストア、8 MB まで、画像の Exif は消す)。新しい置き場所は作らない。
- `mxc://` の media ID は、アップロードの key を base64url にしたもの。key はでたらめで、ファイルはもう `/uploads/<key>` で読めるので、URI から新しく漏れるものはない。これで、ここにある画像はどれも(アバターも)`mxc://` を持てる。
- 出すところは `SukhiFedi.Web.Uploads` の一か所にまとめた(router の `/uploads` と Matrix の download が両方ここを通る)。中身はデータとして出す: CSP の sandbox、nosniff、画像・動画・音でなければダウンロード。ストアが型を持たないときは、名前の拡張子から型を決める。
- 道: `POST /_matrix/media/v3/upload`、サインインした人向けの `/_matrix/client/v1/media/config`・`download`・`thumbnail`。サムネイルは、いまは元のファイルをそのまま返す(縮めない)。古い認証なしの `/_matrix/media/v3/download` は出さない(仕様が v1.11 で凍らせた)。
- router の body の parser は `/_matrix/media/*` を読まずに通す(本文がファイルそのものなので)。`Media` が上限つきで読む。

**E2EE の鍵:**
- サーバーは公開鍵を預かって渡すだけで、中身は読まない。`SukhiFedi.Matrix.Client.Keys` が入口(だれが何をしてよいか)、`SukhiFedi.Matrix.Keys` が鍵の形と署名の確かめ(純粋な関数、署名は polyjuice_util の canonical JSON)、`SukhiFedi.Matrix.Store.Keys` が store の読み書き。
- view は 6 つ: 端末の鍵 `MatrixDeviceKeys`、使い捨ての鍵 `MatrixOneTimeKey`(渡したら消す)、予備の鍵 `MatrixFallbackKey`(渡しても残し、`used` を付ける)、cross-signing の鍵 `MatrixCrossSigningKey`、ほかの人の master 鍵への署名 `MatrixKeySignature`、端末あての便り `MatrixToDevice`。
- 道: `keys/upload`、`keys/query`、`keys/claim`、`keys/changes`、`keys/device_signing/upload`、`keys/signatures/upload`、`sendToDevice`。
- 上げられるのは自分の端末の鍵だけで、その端末の鍵で署名されていること。使い捨ての鍵の同じ ID に別の鍵が来たら断る。使い捨ての鍵を渡すときは端末ごとに `:global` の鍵をかけるので、同時に頼まれても同じ鍵は二度出ない。
- 署名が数えられるのは、署名してよい鍵のものだけ: 自分の端末には自分の self-signing 鍵、自分の master には自分の端末、ほかの人の master には自分の user-signing 鍵。ほかの人の master への署名は、署名した本人にだけ見せる。ここにある鍵と違う形のものへの署名は断る。
- **cross-signing の鍵は一度だけ置ける。** 置き換えには、もう一度本人だと確かめることが要る(OAuth ならアカウントの頁での承認)。sukhi では、設定の「Matrix の端末と鍵」(`/settings/matrix`)で、本人確認をして認める。認めてから 10 分のあいだに、一度だけ置き換えられる。認めていなければ、アプリには 401 で、その頁の場所を返す(UIA の `m.oauth` の段)。新しい master にすると、それが署名していない古い self-signing・user-signing の鍵は消す。同じ鍵をもう一度送るのはよい。→ §6 の Q6。
- 端末は、鍵を上げたときに「知っている端末」になる。端末あての便りは知っている端末にだけ届け、`*` はその全部。同じ transaction ID の送りなおしは、便りが残っているあいだは二度送らない。
- `/sync` に足したもの: `to_device`(渡したら、そのとき作ったトークンを付けておき、そのトークン以降からの sync が来たら消す。答えが届かなかったときは、もう一度渡す。一度に 100 まで)、`device_lists`(同じルームにいる人と自分の、鍵が変わった人、新しく同じルームに来た人。もう同じルームにいない人は `left`)、`device_one_time_keys_count`、`device_unused_fallback_key_types`。便りや鍵の変化は、待っている sync を鳴らす。
- 知っている弱いところ: 便りを受けた端末が sync したあとで、同じ transaction ID が送りなおされると二度届く。`device_lists` は sync のたびに、参加しているルームの人数ぶんの鍵を読む(大きなルームが増えたら、変わったものだけを引けるようにする)。ほかのサーバーの人の鍵は `failures` に入れる(連合まで)。端末の表示名は、端末の一覧と一緒に足す。

**入力中と既読:**
- `SukhiFedi.Matrix.Client.Ephemeral` が入口。どれも「自分の、参加しているルームでのこと」だけで、その確かめはここの一か所。
- 入力中は `SukhiFedi.Matrix.Typing`。store には入れず、メモリ(ETS の表)だけに持つ。一分たてば意味のないものなので。知らせは頼まれた長さ(既定 30 秒、最長 2 分)で切れる。ルームごとに「流れの中の場所」(UUIDv7)を持ち、だれかが打ち始めた・やめた・時間切れになったときに進める。`/sync` は、それがトークンより後のルームにだけ `m.typing` を出すので、時間切れでやめたことも届く。
- 既読は `SukhiFedi.Views.MatrixReceipt` に、`{room_id, user_id, 種類, thread_id}` で一つ(ルーム全体は thread_id が "")。種類は `m.read`(みんなに見える)と `m.read.private`(本人だけ)。既読は前にしか進まない: 前の出来事への既読が来ても、いまのを残す。
- 読んだ印 `m.fully_read` は、仕様どおり本人のルームの account data に置く(`/rooms/{roomId}/read_markers` と、receipt の道から)。`read_markers` は、全部を確かめてから一つも欠けずに置く。
- 道: `PUT /rooms/{roomId}/typing/{userId}`、`POST /rooms/{roomId}/receipt/{receiptType}/{eventId}`、`POST /rooms/{roomId}/read_markers`。
- `/sync` の参加しているルームの `ephemeral` に、`m.typing` と `m.receipt` を入れる。何も話されていなくても、入力中や既読が変わったルームは来る。新しく入ったルームには、それまでの既読を全部つける。置いたら、見える人の待っている sync を鳴らす(ルームの人、private と読んだ印は本人だけ)。
- 知っている弱いところ: 入力中の時間切れは、待っている sync を鳴らさない(待ちの時間が切れたときに拾う)。入力中はノードごとのメモリなので、ノードが二つ以上になったら、ほかのノードの人には見えない(ルームのプロセスと同じく、いまは一つのノード)。

**端末の一覧:**
- `SukhiFedi.Matrix.Client.Devices`。端末とは、サインインのこと: そのアカウントの OAuth トークンで、端末の scope(`urn:matrix:client:device:<id>`)をもち、取り消されておらず、生きているか、まだ refresh できるもの(`SukhiFedi.OAuth.scoped_sessions/2`)。だから一覧はいつも「まだ呼んでこられるもの」で、それを別に持つ表はない。同じ端末の二度のサインインは一つにまとめる。
- 名前は、本人がつけるまではアプリの名前(Element など)。つけた名前だけを `SukhiFedi.Views.MatrixDevice` に置く(`SukhiFedi.Matrix.Store.Devices`)。最後に見えた時は、トークンが最後に使われた時。つけた名前は `keys/query` の `unsigned.device_display_name` にも出る。
- 道: `GET /devices`、`GET`・`PUT /devices/{deviceId}`。見えるのも名前を変えられるのも自分の端末だけ。
- **端末のサインアウトは、sukhi の設定でする。** 設定の「Matrix の端末と鍵」で、本人確認をして、その端末のトークンを取り消し、名前と鍵(one-time・fallback・届いていない便り)を片づける。鍵は空にして流れの場所を進めるので、同じルームの人の `device_lists` に変わったと出る。アプリからの `DELETE /devices/{deviceId}`・`POST /delete_devices` には、401 でその頁の場所を返す。もう無い端末なら 200。→ §6 の Q6。

**ルームの別名と公開一覧:**
- `SukhiFedi.Matrix.Client.Directory`。だれが何をしてよいかは、ここの一か所: 別名をつけるのはそのルームの人で、このサーバーの空いている名前だけ。消すのは、つけた人か、ルームの `m.room.canonical_alias` を変える力のある人。公開一覧に載せる・外すのも、その力のある人(力の読み方はルームの版どおり、`SukhiFedi.Matrix.Room.Events.may_set_state?/4`。v12 の作った人は、どの数よりも上)。別名を見られるのはルームの人。
- view は 2 つ: 別名 `MatrixAlias`(名前、ルーム、つけた人)と、公開一覧に載っているルーム `MatrixPublicRoom`(あることが、載っていること)。
- `createRoom` の `room_alias_name` で名前をつけ(ルームの `m.room.canonical_alias` にもなる)、`visibility: public` で公開一覧に載せる。参加は別名からもできる。
- 道: `GET`・`PUT`・`DELETE /directory/room/{roomAlias}`、`GET /rooms/{roomId}/aliases`、`GET`・`PUT /directory/list/room/{roomId}`、`GET`・`POST /publicRooms`。公開一覧は、人の多い順に、一頁 100 まで。`POST` は名前・話題・別名で探せる。中身は、ルームが外の人に見せるもの(名前、話題、別名、アバター、参加している人数、入り方)。ほかのサーバーの一覧は連合まで出さない。読むにはサインインが要る(Synapse の既定と同じ)。
- 知っている弱いところ: 公開一覧は、頼まれるたびに載っているルームを全部読む(ルームが増えたら、人数などを控えておく)。別名を消しても、ルームの `m.room.canonical_alias` はそのまま。`createRoom` と同時に同じ名前が取られると、ルームはできて名前だけがつかない。

## 5. テスト

- **sara の試し**(`sara/matrix/tests/`、16 本)は、そのまま CI で走らせる。stage0(isara)と sara2c の実行ファイルの両方で同じ答えになることも見る。
- **同じ入力で、二つの実装を比べる試し。** sara の試しのイベント列を Elixir の試しにも流し、`Rules.Polyjuice.check` と `Rules.Sara.check` が同じ答えになるかを見る。
  食い違いの一覧を、試しの中に「知っている違い」として書き、減らしていく。
- **状態解決は、他の実装と突き合わせる。** Synapse と gomatrixserverlib の状態解決の試しの入力を、`resolve` の頼みの形に写して流す。どの試しを写したかを残す。
- **Complement** は第 3 段から。全部ではなく、通すものを決めて一覧にし、増やしていく。
- Port の試し: 起動しなおし、時間切れ、壊れた行、大きな頼み。どれも「落ちる側」に倒れることを見る。

## 6. 決めたいこと

2026-12-14 にひなたが決めたもの: **Q1 は sara、Q2 はいまのコミット、Q3 は置く、Q4 は入れない、Q5 は受け入れる。**

**Q1. 「入ってよいか」の主を、最後にどちらにするか。** → **決まり: sara**
- 推し: **第 3 段から sara。** 状態解決が sara にあり、認可を同じ場所に寄せれば一か所になる。
- もう一つの道: polyjuice_util を主のままにし、状態解決を Elixir で書きなおして、中の認可に `authorized?/5` を使う。sara はその影(答え合わせ)に回る。
  polyjuice_util の認可は長く使われてきた分、細かいところ(値の型、「書いていない」と「既定」)が合っている。その代わり、sara で書いた状態解決を Elixir にもう一度書くことになる。

**Q2. `polyjuice_util` のどのコミットに固定するか。** → **決まり: いまの `2029730`**
- 推し: いまの `2029730`。上げるときは、`authorized?/5` の影の食い違いが増えないことを確かめてから。

**Q3. sara2c の C をリポジトリに置くか(§3.3)。** → **決まり: 置く**
- 推し: 置く。image に OCaml を入れずに済み、何がコンパイルされたかが diff で見える。

**Q4. room version 1 のルームをどうするか。** → **決まり: 入れない(状態解決 v1 は書かない)**
- 推し: 第 3 段では入らない(「対応していない room version」と答える)。状態解決 v1 は、要る声が出てから。

**Q5. `drops`(作者のフォーク、git 固定)を受け入れるか。** → **決まり: 受け入れる**
- drops は、データの型と検証を書くための Elixir の小さなライブラリ(作者は solnic、hex にもある)。polyjuice_util は、その作者のフォーク(`uhoreg/drops` の `9253c06`、2026-02)を使い、
  map のキーと値の型の決め方などを足している。
- polyjuice_util の中で drops を使うのは、クライアント API の型(`Api.Types.*` など)だけ。認可規則、ハッシュ、署名、redaction、ID は drops を使わない。
  drops 自身の依存は `nimble_options` と `telemetry`(ecto は optional)。
- 推し: 受け入れる。固定のコミットを mix.lock で見張る。外すと、型の部分だけ polyjuice_util を写すことになる。

**Q6. cross-signing の鍵の置き換えと、端末のサインアウトを、どう確かめるか。**(2026-12-15、§4.4 の E2EE と端末の一覧から)
- いまは、cross-signing の鍵は一度置いたら置き換えられない(断る)。すべての端末をなくした人が、自分を確かめなおせない。
- 端末のサインアウトも、Matrix からは断っている。なくした端末を切るには、いまは sukhi 側でトークンを取り消すしかない。
- 推し: sukhi の設定に「cross-signing を作りなおす」の承認ボタンを置き、押してから 10 分だけ置き換えを通す(Matrix 1.15 の `m.oauth` の段がこの形)。
- もう一つの道: パスワードかパスキーで、その場で確かめる(UIA の `m.login.password` に近い)。
- **決まった(2026-12-15): 推しの形。** Fediverse と Matrix で確かめを分けない(sukhi のアカウントは一つ、確かめも一つ: `SecurityController.reauth_ok/2`)。設定の頁は `/settings/matrix`、`auth_metadata` の `account_management_uri` で知らせる。決まりの置き場所は `SukhiFedi.Matrix.AccountManagement`。

## 7. 危ないところ

- **二つの実装の食い違いは、権限の抜け穴になりうる。** 影の記録は、第 3 段で主を替えたあとも消さない。
- **sara の実行ファイルが落ちると、そのルームの新しいイベントは入らない。** 落ちる側に倒すのは正しいが、続けば連合が止まる。起動しなおしの回数を Prometheus で見る。
- **`polyjuice_server` の写しは、自分たちで持つことになる。** 上流が変わっても追いかけない。追いかけるなら、写したコミットと差分を見て、手で入れる。
- **Elixir 1.20 / OTP 28 で polyjuice_util がそのまま通るかは、まだ確かめていない。** 第 0 段の最初の仕事にする。

## 出典

- polyjuice_util: https://gitlab.com/polyjuice/polyjuice_util (読んだのは `2029730`、2026-10-15)
- polyjuice_server: https://gitlab.com/polyjuice/polyjuice_server (読んだのは `a6b2b88`、2026-07-04)
- sara の状態解決と runtime: [`sara/matrix/README.md`](../sara/matrix/README.md)
- 主と影の形: [`native-seams.md`](native-seams.md)
