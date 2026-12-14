<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
# sara/matrix/: Matrix の状態解決 v2 を sara で書いたもの

[MATRIX_TACCHAKA_PLAN.ja.md](../../docs/MATRIX_TACCHAKA_PLAN.ja.md) で「自分で書くしかない」とした部分のうち、いちばん重い
**状態解決 v2**(State Resolution v2、room version 2〜11)を、[sara](https://github.com/sara-panna/sara-lang) で書いた試作です。
Polyjuice には状態解決がないので、Elixir で書く前に、手順を読める形で動かしておくのがねらいです。本番のコードは何も変えていません。

| ファイル | 中身 |
|---|---|
| `event.sara` | イベント `Ev`、状態の表 `StateMap`、認可に使う状態 `AuthState`。表と集合と並べ替えの小道具 |
| `auth.sara` | 認可の規則の、状態にかかわる部分の小さな版 `tryAuthorize` |
| `stateres.sara` | 状態解決 v2 の本体 `resolve` |
| `build.sara` | 例と試しのための、イベントを作る道具と、始まりの部屋 |
| `tests/*.sara` | 1 行目に期待する出力。Synapse の `test_v2.py` と同じ筋書きの 4 つと、mainline の例 |

## 走らせ方

[cotta](https://github.com/sara-panna/cotta)(stage0 の isara)と [saralib-std](https://github.com/sara-panna/saralib-std) を横に置き、cotta を `dune build` してから:

```sh
COTTA=../cotta SARALIB_STD=../saralib-std sh sara/matrix/run.sh
```

## 形

```
states -> resolve store tryAuthorize   (* 解いた状態の表と、落ちたイベント (ID | 理由) の組 *)
```

`resolve` の中は、仕様の手順をそのまま 1 行ずつに並べてあります(`stateres.sara` のいちばん下)。

1. どの状態でも同じ場所は、そのまま(`splitFrom`)。食い違う場所のイベントが conflicted
2. 認可の鎖の差を足して full conflicted set にする(`authDiff`)
3. 力にかかわるイベントとその鎖を、力の順に並べて(`topo`、Kahn の並べ方)、1 から順に規則に照らす(`iterate`)
4. 解いた power_levels から mainline を作り(`mainlineOf`)、残りを mainline の順に並べて続けて照らす
5. 最後に 1 をかぶせて、場所の順に並べる

落ちたイベントは理由つきで返します(「力が足りない」「招かれていない」など)。なぜその状態になったかを、あとから説明できるようにするためです。

### 規則は差しかえられる

`resolve` は規則 `Rule`(`AuthState => Ev => u'Ev +| d'Str`)を引数で受けます。
ここにある `tryAuthorize` は例を動かすための小さな版で、本番では polyjuice_util の規則(room version 1〜12 の auth rules)に差しかえる想定です。
状態解決の手順は、規則の中身を知りません。

## 入っていないもの

- **v2.1**(room version 12、MSC4297)の変更。v12 で作られた部屋には、このままでは使えません
- 認可の規則のうち: knock、restricted な join_rules、third_party_invite、create 直後の最初の join の厳密な形、
  room version ごとの違い(v11 の `creator`、v12 の創設者の力)、イベントの形と署名とハッシュの確かめ
- 状態でないイベントの認可、`prev_events` のたどり方(入口の仕事として、ここには来ない前提)
- 速さ。リストを選んで並べるだけなので、大きな部屋(数千の conflicted)には向きません。本番では Elixir 側で表を持つ想定です

## stage0 で書くときに当たったこと

- 束の名前(`e.sender`)では取り出せないので、位置(`e.4`)で取り出します。名前は型の別名にメモとして書いてあります
- 型の別名を構成子の中身に書くときは、括弧でくるみます(`Power (Pl)`)。そうしないと開かれません
- 型の決まらない `fn [ ... ]` の中で束を開くと止まるので、シグネチャのある小さな関数に分けています(`entryOf`、`putEntry` など)
- 定義は使う場所より前に置きます
