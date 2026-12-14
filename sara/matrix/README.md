<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
# sara/matrix/: Matrix の状態解決 v2 と v2.1 を sara で書いたもの

[MATRIX_TACCHAKA_PLAN.ja.md](../../docs/MATRIX_TACCHAKA_PLAN.ja.md) で「自分で書くしかない」とした部分のうち、いちばん重い
**状態解決 v2**(State Resolution v2、room version 2〜11)と **v2.1**(room version 12、MSC4297)を、[sara](https://github.com/sara-panna/sara-lang) で書いた試作です。
Polyjuice には状態解決がないので、Elixir で書く前に、手順を読める形で動かしておくのがねらいです。本番のコードは何も変えていません。

| ファイル | 中身 |
|---|---|
| `table.sara` | 速さのための道具: Str を鍵にした AVL 木の表、左偏りの山(Kahn の並べ方に使う)、併合の並べ替え |
| `event.sara` | イベント `Ev`、状態の表 `StateMap`、認可に使う状態 `AuthState`、状態の木。集合と並べ替えの小道具 |
| `auth.sara` | 認可の規則 `tryAuthorize`(room version 2〜12 の、状態のイベントにかかわる部分) |
| `stateres.sara` | 状態解決 v2 / v2.1 の本体 `resolve` |
| `build.sara` | 例と試しのための、イベントを作る道具と、始まりの部屋 |
| `json.sara` | JSON の値 `Json` と、読む・作る小道具 |
| `wire.sara` | Matrix の JSON(PDU と状態)と、状態解決の値のあいだ。`respond : Json => Json` |
| `runtime/` | sara2c の出力に標準入出力をつなぐ runtime(`pn_io.h`)と、sara2c で C を作る `gen.sh`・生成物 `gen/serve.c`・C からコンパイルする `cc.sh`・試す `test.sh` |
| `tests/*.sara` | 1 行目に期待する出力。下の表 |

| 試し | 確かめること |
|---|---|
| `ban_vs_pl`、`join_rule_evasion`、`offtopic_pl`、`topic` | Synapse の `test_v2.py` と同じ筋書き |
| `mainline` | mainline の順 |
| `auth`、`event`、`table` | 規則の基本、イベントの形、木と山と並べ替え |
| `knock` | knock(v7 から)。叩けるのは join_rules が knock のときだけで、招かれるまでは入れない |
| `restricted` | restricted(v8 から)と knock_restricted(v10 から)の、`join_authorised_via_users_server` |
| `third_party_invite` | token と公開鍵、出した人、締め出し、招く力 |
| `leave_ban` | 締め出しを解く力、`@` で始まる state_key、`m.federate: false` |
| `v12_auth` | v12 の創設者(作った人と `additional_creators`)は力が無限で、power_levels に書けない |
| `v21` | v2 と v2.1 で答えが変わる例と、conflicted state subgraph |
| `big_room` | 2000 人の部屋で 1000 人ぶん食い違うときの速さ |
| `wire` | PDU の JSON を読む(v1・v2 の auth_events、文字列の power_levels、第三者の招き、restricted の join) |

## 走らせ方

[cotta](https://github.com/sara-panna/cotta)(stage0 の isara)と [saralib-std](https://github.com/sara-panna/saralib-std) を横に置き、cotta を `dune build` してから
(OCaml 4.14 と dune が要ります。Debian・Ubuntu なら `apt install ocaml-nox ocaml-dune`):

```sh
COTTA=../cotta SARALIB_STD=../saralib-std sh sara/matrix/run.sh
```

## 形

```
states -> resolve store tryAuthorize   (* 解いた状態の表と、落ちたイベント (ID | 理由) の組 *)
```

`resolve` は create の room_version を見て、11 までは v2、12 からは v2.1 で解きます。
手順を選んで解くときは `resolveAs (() -> Algo.V21) store rule states` です。
中は、仕様の手順をそのまま 1 行ずつに並べてあります(`stateres.sara` のいちばん下の `resolveIn`)。

1. どの状態でも同じ場所は、そのまま(`splitStep`)。食い違う場所のイベントが conflicted
2. 認可の鎖の差を足して full conflicted set にする(`authDiff`)。v2.1 では、食い違うイベントどうしを auth_events でつなぐ道の上のイベント(conflicted state subgraph、`subgraph`)も足す
3. 力にかかわるイベントとその鎖を、力の順に並べて(`powerOrder`、山を使った Kahn の並べ方)、1 から順に規則に照らす(`iterate`)。v2 は食い違わない状態から、v2.1 は空の状態から照らしはじめる
4. 解いた power_levels から mainline を作り(`mainlineOf`)、残りを mainline の順に並べて続けて照らす
5. 最後に 1 をかぶせて、場所の順に並べる

v12 では create が auth_events に入らない(room_id が create を指す)ので、認可の鎖をたどるときは create を足しています(`authIds`)。

落ちたイベントは理由つきで返します(「力が足りない」「招かれていない」など)。なぜその状態になったかを、あとから説明できるようにするためです。

### 規則は差しかえられる

`resolve` は規則 `Rule`(`AuthState => Ev => u'Ev +| d'Str`)を引数で受けます。
ここにある `tryAuthorize` は、仕様の auth rules のうち状態のイベントにかかわるところを、仕様の順に書いたものです
(create、m.federate、v1〜v5 の aliases、membership の join・invite・第三者の招き・leave・ban・knock、power_levels の変え方、
v12 の創設者、`@` で始まる state_key)。本番で polyjuice_util の規則に差しかえることもできます。状態解決の手順は、規則の中身を知りません。

## 標準入出力で使う(sara2c と runtime)

`runtime/gen.sh` は、`runtime/serve.sara`(`main := respond;`)を sara2c で C にし、`pn_io.h` をつないで `gen/serve.c` に書きます。`gen/serve.c` はリポジトリに置くので、実行ファイルは `cc.sh` で C だけから作れます(OCaml は要りません)。
1 行に 1 つの JSON を読み、1 行で答えます。Elixir からは Port で起動して、行ごとにやりとりする想定です。

```sh
sh sara/matrix/runtime/cc.sh     # gen/serve.c(リポジトリにある生成物)から → runtime/_build/matrix-stateres。C のコンパイラだけで足りる
sh sara/matrix/runtime/test.sh   # 試し(これも C だけ)
COTTA=../cotta SARALIB_STD=../saralib-std sh sara/matrix/runtime/gen.sh         # sara を直したら、gen/serve.c を作りなおす
COTTA=../cotta SARALIB_STD=../saralib-std sh sara/matrix/runtime/check-gen.sh   # gen/serve.c が古くないか(TOOLCHAIN の版で)
```

頼みと答え:

```
→ {"events": [PDU, …], "states": [[["m.room.member", "@bob", "$ev"], …], …]}
← {"state": [[type, state_key, event_id], …], "rejected": [[event_id, 理由], …]}
← {"error": "理由"}   (JSON として読めない、PDU に event_id・type・sender がない、など)

→ {"check": PDU, "auth": [PDU, …]}      一つのイベントを、auth に並べた状態に照らして確かめる
← {"allowed": true, "event_id": "$ev"}  か  {"rejected": "理由"}
```

- `check` は、状態解決と同じ規則(`matrix.auth` の `tryAuthorize`)を通します。`auth` には、照らす状態のイベント
  (create、power_levels、join_rules、送り手の membership など)を並べます。room version 12 でも create を入れます。
  Elixir の側では、`polyjuice_util` の答えと突き合わせる「影」に使います(docs/MATRIX_POLYJUICE_PLAN.ja.md §3)

- PDU には、呼ぶ側が `event_id` を足します(room version 3 からは参照ハッシュから作る)。第三者の招きの membership には、
  `signed` の署名を確かめられた公開鍵を `verified_keys` として足します。署名とハッシュは、呼ぶ側で確かめておきます
- 数は整数だけです。room version は create の `content.room_version` で、11 までは v2、12 からは v2.1 で解きます
- 読めない行には `{"error": …}` を返して、次の行に進みます。sara の側の実行時エラーでは、標準エラーに書いて終了コード 1 で止まるので、呼ぶ側は起動しなおします
- `pn_io.h` は sara2c の出力の `main` で、値を表示する 3 行を `pn_io_serve(main の値)` に差しかえてつなぎます(`gen.sh` の awk)。
  Json の和は、構成子の名前(`JNull JFalse JTrue JNum JStr JArr JObj`)で探します。`main` は `Json => Json` なら何でもよく、Matrix のことは知りません

2000 人の部屋で 1000 人ぶん食い違う頼み(930KB の JSON)に、読むところから書くところまで 0.31 秒で答えます。

## 速さ

表と集合を木(`table.sara`)にし、Kahn の並べ方を山に、並べ替えを併合にしました。`big_room` と同じ筋書きを、食い違う人数を変えて測ると:

| 食い違う人数(部屋の人数) | PR 239 のはじめの形 | いま |
|---|---|---|
| 50(100) | 0.73 秒 | 0.11 秒 |
| 200(400) | 28.7 秒 | 0.35 秒 |
| 1000(2000) | (測れないほど長い) | 2.0 秒 |
| 2000(4000) | | 4.4 秒 |

stage0(isara、木をたどる解釈系)での値です。人数にほぼ比例して伸びます。sara2c で C にすると、1000 人ぶんが 0.24 秒です。

## 入っていないもの

- 状態解決 v1(room version 1)
- イベントの形と署名とハッシュの確かめ、third_party_invite の署名そのものの検証(ここでは、signed に書かれた鍵が m.room.third_party_invite の鍵と合うかだけを見ます)
- room version ごとの、power_levels の値の型(v10 からの「整数だけ」)と、redaction の規則
- 状態でないイベントの認可、`prev_events` のたどり方(入口の仕事として、ここには来ない前提)。create のあとの最初の join は、`prev_events` が create だけかで見ます
- power_levels の「書いていない」と「既定の値」の区別。ここでは、書いていない値を既定の値として比べます

## stage0 で書くときに当たったこと

- 束の名前(`e.sender`)では取り出せないので、位置(`e.4`)で取り出します。名前は型の別名にメモとして書いてあります
- 型の別名を構成子の中身に書くときは、括弧でくるみます(`Power (Pl)`)。そうしないと開かれません
- 型の決まらない `fn [ ... ]` の中で束を開くと止まるので、シグネチャのある小さな関数に分けています(`entryOf`、`putEntry` など)
- 定義は使う場所より前に置きます。たがいに呼びあう関数は `rec a : T and b : T;` と宣言してから書きます
- ガード `{ (条件)? -> … ; … }` の腕は並列で、順番がありません。2 つ成り立つと止まるので、重なる条件は `else -> { … }` で入れ子にします
- 型の別名に、型を当てたもの(`type Set := Tree ()`)を書くと、もとの型と合いません。そのまま `Tree ()` と書いています。
  `Tree (Tree Str)*` は `Tree ((Tree Str)*)` と読まれるので、`(Tree (Tree Str))*` と書きます
- 入れ子の取り出しは `(p.2).2` と括弧が要ります
