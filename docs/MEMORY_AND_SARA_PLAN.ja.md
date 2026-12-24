<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
# メモリの行き先と、Elixir に向かない部分を sara に移すプラン

**意図:** 動いている sukhi のメモリがどこへ行くかの見当をつけ、Elixir で書くのが不自然なモジュールを sara に移す順番を決める。メモリを減らす手と、sara に移す手を分けて書く。
**読む人の困りごと(仮説):** 小さい箱(768 MB〜1 GB)で combined を動かすと、BEAM が言うメモリより実際のプロセスがずっと大きく、どこを削ればよいかが分からない。sara に移せば軽くなるのかも分からない。

> 状態: **案。段階 0 は入った(#309)。** 本文は 2026-12-17 の main(8ca0609)、hosigraph の main、cotta と saralib-std の main を読んで書き、2026-12-19 に sukhi の main の変化(受信箱の振り分け表、IP の表、#309)を反映した。
>
> `#223` の `.sara` ファイル(`sara/fedi/…`)は main にはない。#223 は閉じた試作で、ブランチ `claude/sara-core` にある。下で「#223 の」と書くのは、そこから持ってくるという意味。
> 自分で測ったのは sara の Port(`sara/matrix/runtime`)だけ。ほかの数字は、リポジトリの文書に書かれた測定(出どころを書く)か、コードを読んだうえでの**推測**で、そう書いてある。動いているサーバーでは測っていない。

## 先に結論

- **一番大きいのは、BEAM の外にあるメモリだと推測する。** combined のプロセスには、BEAM のほかに hosigraph の GHC と、khana-rkt の Racket が同じプロセスの中にいる(`HOSI_RACKET`)。`:erlang.memory/0` はこの二つを数えない。#309 で RSS と「BEAM の外」が見えるようになったので、この推測は測って確かめられる。
- **BEAM の中で大きいのは、配達の本文の写し。** 一つの投稿を N か所に配ると、本文が `oban_jobs` に N 回、保管のジョブでさらに N 回入る。
- **sara に移しても、メモリはほとんど減らない。** sara に移す理由は、全部の場合を挙げる形で規則を書けること(取りこぼしがコンパイルで止まる)と、同じ例で二つの実装を見張れること。メモリを減らすのは段階 0・1 の、sara と関係のない手。
- **sara は Port で横に置く。** 前例(`SukhiFedi.Matrix.Rules.Sara`)があり、測ると待っているときで 1.6 MB、大きな頼み(77 万字の JSON)でも 12.4 MB だった。NIF は、cotta に「C から呼べるライブラリの形」ができてからの話にする。

## 0. 三つの点

### 今の目標と、役目を終えた前提

- **今の目標:** 一つの combined を、小さい箱で、何にメモリを払っているか分かる形で動かす。規則や形の検査のような純粋な部分を、全部の場合を挙げないと通らない sara で書き、Elixir の実装を見張る(後で置き換える)。
- **役目を終えた前提:**
  1. 「BEAM のメモリが sukhi のメモリ」。hosigraph と khana-rkt が同じプロセスに入ってから、成り立たない。`docker-compose.768.yml` と `docker-compose.combined.yml` の測定(2026-06、130〜260 MiB、床 320 MiB)は、hosigraph より前のもの。
  2. 「配達は別のノードなので、ジョブの引数に本文を載せて運ぶ」。配達はもう combined の中でしか動かない([`FORCED_EXTENSIONS.ja.md`](FORCED_EXTENSIONS.ja.md) §1)。
  3. 「速くしたい純粋な処理は Rust の NIF に」([`native-seams.md`](native-seams.md))。差し込み口(`SukhiFedi.Backend`)はそのまま使えるが、今は sara を Port で入れた前例がある。

### 守り続ける約束

- 外から見える振る舞い: ActivityPub の形、HTTP 署名と LD 署名、Mastodon / Misskey の API、FEP-f799。
- `SukhiFedi.Backend` の facade と contract test。差し込む側を替えても、呼び出し側は変えない。
- 既に積まれている Oban ジョブ(`raw_json` を持つ配達ジョブ、`body` を持つ保管ジョブ)が、更新のあとも走ること。
- sara の Port の「答えられなければ、通さない側に倒す」(`Matrix.Rules.Sara`)。
- 配る形: combined の image 一つ。image の中で OCaml は要らない(sara2c が出した C をリポジトリに置き、C のコンパイラだけで作る)。
- compose の上限(768 の分け方など)を運用者が使っていること。数字を変えるなら、測ってから。

### 最小で本質的な一歩

**測る口を一つ作る**(段階 0、#309 で入った)。RSS と BEAM の数字が並んで出て、その差が「BEAM の外(GHC・Racket・NIF)と、割り当て器の余り」として見える。次は本番で測ること。どの手が効くかは、この数字を見てから決める。

---

## 1. メモリはどこへ行くか

### 1.1 一覧

大きいと思う順。「読んだ」はコードや文書を読んで分かったこと、「測った」は自分で測ったこと、「推測」はそこから考えたこと。

| # | 場所 | 何がいるか | 大きさの見当 | 上限 | 根拠 |
|---|---|---|---|---|---|
| 1 | Racket(khana-rkt、同じプロセス) | 本体と、読み手の place(既定 4 つ)。place ごとの entity などの cache | 数十〜数百 MB | 件数(10 万件で全部捨てる)。バイトの上限はない | 読んだ + 推測 |
| 2 | GHC(hosigraph、同じプロセス) | ランタイム、まだ封じていない tail(1 万件まで)、id の cache(10 万件)、chunk の reader(64 MiB)、filter(上限なし) | 50 MB 前後 + cache | 一部あり | hosigraph の文書 + 読んだ |
| 3 | 配達の本文 | 宛先ごとのジョブに本文を丸ごと。保管のジョブにもう一度 | 本文 × 宛先数 × 2(PostgreSQL と WAL にも) | なし | 読んだ |
| 4 | 読む道の写し | Racket → Haskell → EDN の文字列 → Elixir の項 → Ecto の struct | 答え 1 つに 3〜4 個の写し。すぐ捨てられる | なし | 読んだ |
| 5 | ETS の cache | 相手の actor の文書を 6 時間、actor を 1 時間、ほか | 相手の数 × 文書 × 2〜4 倍 | 時間だけ。件数の上限はない | 読んだ + 推測 |
| 6 | LD 署名の正規化 | `json_ld` + `rdf.ex` の URDNA2015 | 配るたびに一時的にふくらむ | — | compose の注(2026-06 の測定) |
| 7 | プロセスの外 | PostgreSQL、翻訳(1〜2 GB、任意)、Sudachi、Anubis | compose のとおり | compose で決める | compose の注 |
| — | sara の Port(参考) | `matrix-stateres` | 待ち 1.6 MB、77 万字の頼みで 12.4 MB。繰り返しても増えない | 頼みの大きさで決まる | **測った** |

### 1.2 一つずつ

**1. Racket(khana-rkt)。** release の image は `HOSI_RACKET` を立てるので、hosigraph の「今」(khana)は Racket の中、redb のファイルの上にある(`STORE.md`)。中身は disk にあるが、Racket は次のものを持つ。

- 本体のコードとモジュール。khana-rkt の README は「開いた側で約 60 MB、読み手 1 つで約 12 MB」(static generation に移したあと)と書き、hosigraph の `Khana/Racket.hs` は「読み手は 1 つ約 60 MB」と書いている。sukhi は読み手の数を渡していないので、既定の 4 つ(`defaultReaders`)になると読んだ。
- 読み手ごとの cache(`khana/disk.rkt` の `cache-put!`)。entity、値ごとの entity、件数を持ち、10 万件を超えると**全部**捨てる。entity 1 つは「属性 → 値 → tx」の表なので、10 万件で数十〜百 MB 台になりうる(**推測**)。読み手が 4 つあれば 4 つ分。全部捨てる形なので、Racket の heap はいちばん大きかったときの大きさに居座りやすい(**推測**)。

ここが、BEAM の数字に出ないもののうち一番大きいと考えている。ただし測っていない。

**2. GHC(hosigraph)。** hosigraph の `docs/guide.md` は「hosigraph 自身(GHC)約 50 MB」。その上に、

- 封じていない tail(`TailState`)。1 万件(`hcSealEvents`)で封じるまで、本文ごとメモリにある。
- 公開 id と内部 id の cache が 10 万件、chunk の reader が 64 MiB(既定)、chunk の filter は上限なし(id 1 つに 2.3〜2.8 バイト)。

**3. 配達の本文。** `SukhiDelivery.Outbox.Fanout.push_jobs/4` は、宛先ごとに `raw_json: body` を持つジョブを作り、`insert_all` する。一つの投稿を 300 か所に配れば、同じ本文が 300 行の `oban_jobs` に入り、WAL にも 300 回書かれる。配達の worker は行から読んだ本文を `JSON.encode!` し直す。そして配ったあと、保管(`OutboundArchive`)のジョブを宛先ごとに積み、その引数にも `body` が丸ごと入る。保管先は本文を内容で引く(同じ本文は一つ)のに、そこへ運ぶジョブは宛先の数だけ写しを持つ。

`docker-compose.768.yml` の注は「負荷が来ると最初に落ちるのは PostgreSQL(投稿 1 つに 100 行の INSERT と WAL)」と書いている。原因の一つはこれだと考える(**推測**。当時も同じ形だったかは確かめていない)。

**4. 読む道の写し。** hosigraph-ex の NIF は答えを EDN の文字列で返し、`Hosi.Edn` が Elixir で 1 字ずつ読む。Racket の値、Haskell の値、EDN の文字列、Elixir の項、Ecto の struct と、一つの答えが 4〜5 の形を通る。どれもすぐ捨てられるので居座りはしないが、タイムラインを読む人が多いと、呼んだプロセスのごみが増える。直すなら EDN をやめて二進の形にすることで、hosigraph の側の話になる。

**5. ETS の cache。** `SukhiFedi.Cache.Ets` は 60 秒ごとに期限切れを消すが、件数の上限はない。

- `:fedi_documents`: 署名の鍵を確かめるために取った相手の actor の文書を、**丸ごと 6 時間**持つ。要るのは鍵と inbox くらい。
- `:actor_remote`: 1 時間。
- ほか `:webfinger`、`:follower_list` など。

ETS は Elixir の項で持つので、JSON の大きさの 2〜4 倍になる(**推測**)。たくさんの相手から届くサーバーほど大きい。

**6. LD 署名の正規化。** `Fedi.Canon` は JSON-LD を RDF に広げて URDNA2015 で並べる。768 の注は「一時的にしか確保しない」と書いており、居座りはしない。Rust の ojak(`Fedi.Ojak`)が同じことをするが、既定では使っていない(`OJAK_LD_BACKEND`)。

### 1.3 測ってみた(2026-12-25)

combined の image(main `059405d`、arm64)を、本番と同じ上限と `ERL_FLAGS`(1 GB)で GitHub の上で動かした。CPU だけは 1 つ(本番は 0.5)。ノート 3 万件・フォロー 2 万件の store で、読む(4,000 回)、受け取る(1,500 人から)、配る(300 か所 × 15 投稿)を順にかけて、2 分おいた。

| | 起動 | 読んだあと | 配ったあと | 2 分おいて |
|---|---|---|---|---|
| RSS(MiB) | 707 | 1,014 | 1,074 | 1,065 |
| BEAM(割り当て器が持つ分) | 163 | 172 | 250 | 241 |
| GHC | 34 | 58 | 106 | 106 |
| 残り(Racket、redb、malloc) | 334 | 608 | 545 | 545 |

これに、ファイルから読んだ分(約 80)と JIT のコード(約 96、同じ頁を 2 度数えている)が足されて RSS になる。

- **一番大きいのは、推測のとおり Racket のまわり。** 起動だけで 330 MB、読むと 600 MB。上限 1 GB の container は 960 MB まで使っていた。
- **redb の頁の cache には 1 GiB の上限しかなかった。** 1.2 では見落としていた。`KHANA_CACHE_MB=32` で、RSS が 40〜80 MB 減り(2 回ずつ測った)、読む速さは変わらなかった。store のファイルが 162 MB と小さいときの差なので、大きい store ほど効く。
- **GHC の設定**(`-A1m -F1.5`)は GHC の分を 22 MB 減らしたが、RSS は変わらなかった。入れない。
- **ETS**: 1,500 人から受け取ると `:fedi_documents` が 11 MB、2,000 人ぶんの `:actor_remote` が 14.5 MB。
- **配達の本文**(3 番)は、4,500 件の配達で `oban_jobs` が 34 MB(disk)、PostgreSQL のメモリは 40 MB 増えただけだった。メモリのためには急がない。

**khana を Rust のものに替えると、半分になった。** hosigraph の `khana-rs`(同じ C の関数を持ち、同じ log から同じ「今」を作る)を入れた libhosi で、同じ測り方をした(MiB)。

| | 2 分おいた RSS | いちばん高いとき | 「残り」 | container が使う量 |
|---|---|---|---|---|
| khana-rkt(いままで) | 1,065 | 1,138 | 545 | 962 |
| khana-rkt、`KHANA_CACHE_MB=32` | 1,017 | 1,095 | | |
| khana-rs、`KHANA_CACHE_MB=32` | 567 | 596 | 40 | 462 |

本番と同じ CPU 0.5 でも、いまの main と、この章の直し(cache の上限、Rust の khana、鍵の文書は鍵だけ覚える)を全部入れたものを一回ずつ測った。

| CPU 0.5 | いまの main | 全部入れたもの |
|---|---|---|
| container が使う量、2 分おいて(MiB) | 860 | 444 |
| 同じく、読んだあと | 977 | 355 |
| RSS のいちばん高いとき | 1,138 | 576 |
| 読む(1 秒に) | 8.1 回 | 14.7 回 |
| 受け取る(1 秒に) | 17.5 件 | 50.1 件 |
| 4,500 件を配りおわるまで | 748 秒 | 400 秒 |

速さは測るたびに機械がちがうので、大きさはおおよそ。入れ替えは、最初の一回だけ khana を log から作り直す(3 万件で起動まで 11〜13 秒、もとに戻すと 16〜23 秒)。書いている最中に `kill -9` で落とすのを 26 回くり返して、受け取ったと答えた投稿は一つも無くならず、新しい 500 件の中身は Rust と Racket で同じだった。

### 1.4 測り方(段階 0 の前に、今すぐできること)

動いているノードの中で測る。**`eval` ではなく `rpc`**(`eval` は新しいノードを起こすので、動いているほうの数字にならない)。

```sh
podman exec <gateway のコンテナ> /app/bin/combined rpc '
mib = fn b -> div(b, 1_048_576) end
File.read!("/proc/self/status") |> String.split("\n") |> Enum.filter(&String.starts_with?(&1, ["VmRSS", "VmHWM"])) |> IO.inspect(label: "process")
:erlang.memory() |> Enum.map(fn {k, v} -> {k, mib.(v)} end) |> IO.inspect(label: "beam MiB")
w = :erlang.system_info(:wordsize)
:ets.all() |> Enum.flat_map(fn t -> case :ets.info(t, :memory) do n when is_integer(n) -> [{t, n * w}]; _ -> [] end end) |> Enum.sort_by(&elem(&1, 1), :desc) |> Enum.take(8) |> Enum.map(fn {t, b} -> {t, mib.(b)} end) |> IO.inspect(label: "ets MiB")
Process.list() |> Enum.map(&{&1, Process.info(&1, [:memory, :registered_name])}) |> Enum.reject(&is_nil(elem(&1, 1))) |> Enum.sort_by(&(-elem(&1, 1)[:memory])) |> Enum.take(5) |> IO.inspect(label: "top processes")
'
```

`VmRSS` から `beam MiB` の `total` を引いた残りが、GHC・Racket・NIF と、BEAM の割り当て器の余り。RSS とこの残りは、今は `/admin/system` と `/api/metrics` にも出る(ETS と大きいプロセスの内訳は、上の一行で取る)。起動直後、静かなとき、配達が続いたあとの三回を比べると、どれが居座るかが分かる。

---

## 2. Elixir で書くのが不自然なところ

### 2.1 見分け方

Elixir が得意なのは、プロセス、待つこと、落ちたら起こし直すこと、DB、HTTP。そうでないものは、次の形をしている。

- **閉じた場合分けを、関数の頭のパターンで書いている。** 場合が一つ足りなくても、何も言われずに素通りする(#223 で見つかった「Block を受け取るが誰も処理しない」がこれ。今の main では `AP.Instructions.Route` の表に空の行として書いてある)。
- **文字を 1 つずつ読む。** binary のパターンで書けるが、字句・構文の形が見えない。
- **規則の表を `cond` で書いている。** 順番に意味があるのか、重なっていないのかが、形から分からない。
- **DB も時刻も使わない。** 入れたものだけで答えが決まる。

こういうところは、sara の `{ }`(腕が重ならず、全部の場合を挙げる)と、名前の付いた和で書くと、取りこぼしがコンパイルで止まる。メモリの話ではない。

### 2.2 候補

| # | ところ | 行数 | なぜ不自然か | sara に向くか | すでにあるもの |
|---|---|---|---|---|---|
| A | 受信箱の分類と振り分け(`Fedi.Inbox`、`AP.Instructions.Extract` / `Route` / `Resolve` / `UndoMatch`) | 約 600 | 振り分けは `Route` の表になった。分類は生の JSON のままで、ハンドラーは各自の頭のパターンで中身を確かめる。活動の種類は閉じた和 | 向く | `Route` の表、#223 の `sara/fedi/inbox.sara`(13 種、22 例) |
| B | 公開範囲と見てよいか(`Visibility`、`Fedi.Audience`、`RelationGate.decide/1`) | 約 210 | 文字列の並びが範囲の代わり。`decide/1` は既に純粋 | 向く | #223 の `audience.sara` |
| C | URL・IP・origin の判定(`SukhiShared.UrlGuard`、`DeliverySuspension.Origin`) | 約 410 | IP は重ならない行の表になった。origin の側は `cond` と頭のまま。害が大きい(SSRF、人を黙らせる取り違え) | 向く | main の `UrlGuard` の表と `shared/test/fixtures/url_guard_ips.json`、#223 の `ipguard.sara`、`addr.sara` |
| D | FEP-f799 の通知の形の検査(`DeliverySuspension.Notice.parse/2`) | 約 320 | 下書きの仕様の §6.3〜6.4 を手で並べた形の検査。純粋 | 向く | なし |
| E | HTTP 署名のヘッダの読み書き(`SukhiShared.HttpSignature` のうち文字の部分) | 約 500 のうち一部 | Signature / Signature-Input(RFC 8941 の構造化フィールド)の構文解析。暗号は `:public_key` に残す | 向く(構文だけ) | なし |
| F | 本文のテキスト処理(linkify、OpenGraph、HTML の消毒、Markdown) | linkify 134、OG 70、ほかは依存 | 字句の処理。OG は正規表現を毎回コンパイルしている | linkify と OG は向く。消毒と Markdown は大きい | `SukhiFedi.Backend` の差し込み口 4 つ |
| G | Matrix の push rules(`Matrix.PushRules`) | 285 | 条件の種類ごとの規則の評価。純粋 | 向く | sara/matrix の Port に足せる |
| H | EDN の読み書きと、Ecto から Datalog への翻訳(hosigraph-ex、ecto_hosi) | 約 180 + 1,000 超 | 構文解析と翻訳器 | 向くが、**sukhi ではなく hosigraph の話** | — |
| I | LD 署名の正規化(`Fedi.Canon`) | 107 + 依存 | RDF のグラフの並べ替え。メモリを一時的に食う | **向かない**(バイト列、ハッシュ、大きな整数。sara2c は整数と文字列だけ) | Rust の ojak がある |
| J | JSON の深さの検査(`HttpFetch.depth_ok?`) | 約 30 | 1 字ずつ読む | **向かない**(取り寄せるたびに呼ぶ。Port を往復する代価のほうが大きい) | — |

I と J は、不自然でも sara に移さない。I は ojak を本番にすればよく(段階 1)、J は小さく速いのでそのままにする。

---

## 3. sara を BEAM の横でどう動かすか

### 3.1 形の比べ

| | Port(別のプロセス) | NIF(同じプロセス) |
|---|---|---|
| 前例 | `SukhiFedi.Matrix.Rules.Sara`(1 行に JSON 1 つ、1 問ずつ) | なし |
| 落ちたとき | Port だけ落ちる。起こし直して、その問いは「通さない」 | BEAM ごと落ちる |
| メモリ | 別のプロセス。参照カウントで頼みごとに解放される。**測った**: 待ち 1.6 MB、77 万字で 12.4 MB、繰り返しても 12.5 MB | 1.2 の「BEAM の外」にさらに足される |
| 代価 | 両側で JSON を作って読む。77 万字の頼みで、読むところから書くところまで 0.19 秒(測った) | 項の変換だけ。ただし 1 ms を超えるなら dirty scheduler |
| 作るもの | sara2c の C(リポジトリに置く)と `cc` だけ | cotta に「C から呼べるライブラリの形」が要る。2026-12-17 の cotta の main にはまだない(別のところで進んでいると聞いている。確かめていない) |

**Port にする。** 一つの活動に一回呼ぶ程度(受信箱、公開範囲、URL の判定)なら、往復の代価は気にならない。メモリも別のプロセスに分かれ、居座らないことを確かめられる(`PN_STATS=1` で `live=0`)。NIF は、Port の往復が測って重いと分かったものだけ、cotta に形ができてから考える。#223 の `PLAN.md` は「本番で呼ぶのは cotta が BEAM から呼べる形を持ってから」としていた。その後 `Matrix.Rules.Sara` の Port ができたので、このプランは Port で先に呼ぶ(§5 の 4 で決める)。

### 3.2 形

```
caller → facade → SukhiFedi.Backend.call(seam, …)
                     ├ primary: Elixir(今のまま)
                     └ shadow:  SukhiFedi.Sara(Port の pool) ─JSON 1 行→ sukhi-sara
```

- **バイナリは一つ**(仮に `sukhi-sara`)。頼みに `"m": "url.guard"` のような名前を入れ、中で振り分ける。sara/matrix の `serve.sara` を、この振り分けの一つの腕にする。Port の数だけメモリが要るので、モジュールごとにバイナリを分けない。
- **pool は一つ**(既定 2 つの Port)。今の `Matrix.Rules.Sara` は 1 つの Port に 1 問ずつで、受信箱のように数が来るものには足りない。これを一般にしたものを `SukhiFedi.Sara` にし、Matrix もそれを使う。
- **影から始める。** `Backend` の shadow に入れ、食い違いを log に出す(中身は出さない。今の `Backend` と同じ)。食い違いがなくなってから primary に替え、Elixir を影に残す。
- **答えられないとき**は、差し込み口ごとに決める。判定(URL、origin、見てよいか)は「通さない」、振り分け(受信箱)は Elixir の答えを使う。
- **JSON の読み書き**は `sara/matrix/json.sara` を `sara/lib/` に移して共有する。
- **作り方**は sara/matrix と同じ。sara2c の出力をリポジトリに置き、CI(`.github/workflows/sara.yml`)は C だけで作って試す。古くないかは `check-gen.sh`(OCaml が要る)で見る。

### 3.3 配ることへの影響

- image に C のバイナリが一つ増える(数百 KB の見込み。**推測**)。作るのは C のコンパイラだけの小さな段。今は `MATRIX_SARA_BIN` を運用者が用意する形で、image には入っていない。
- image の段の並べ方は、別の作業(#291、image と配ることを軽くする)が触っているので、この段を足すのはそちらが落ち着いてから。
- 環境変数は `SUKHI_SARA_BIN` 一つにまとめる(`MATRIX_SARA_BIN` は読み続ける)。

---

## 4. 段階

メモリの手(0〜1)と、sara の手(2〜6)は独立している。どちらから始めてもよいが、**0 だけは先に**やると、1 のどれが効くかが数字で決まる。

### 段階 0: 測る口(sara なし)

- **済(#309):** `SystemMetrics` にプロセスの RSS と「BEAM の外 = RSS − BEAM」を足し、`/admin/system`、`/api/metrics`、履歴に出す。
- 残り: gov の「サーバーの様子」に、この三つを症状として出す。
- hosigraph に、GHC と Racket のメモリを返す口を頼む(GHC は `getRTSStats`、Racket は `current-memory-use`)。これは hosigraph の側の変更。

### 段階 1: メモリを減らす(sara なし)。0 の数字を見て、効くものから

1. **配達の本文を一回だけ置く。** 本文は既に内容で引ける保管があるので、そこ(か outbox の行)に一回だけ書き、配達ジョブは `activity_id` と本文の指紋だけを持つ。保管のジョブも指紋だけ。**約束:** `raw_json` を持つ古いジョブも走るよう、worker は両方の形を読む。
2. **相手の文書の cache を小さく。** `:fedi_documents` は鍵を確かめるのに要る部分(公開鍵、`inbox`、`sharedInbox` など)だけを持つ。件数の上限も足す。
3. **Racket の読み手の数を選べるように。** 小さい箱では 4 つから 2 つへ。hosigraph-abi がこの数を受けるようにする必要がある(hosigraph の側)。
4. **LD 署名を ojak に。** `OJAK_SHADOW=1` で食い違いがないことを見てから `OJAK_LD_BACKEND=ojak`。sara ではなく Rust のまま。

### 段階 2: sara の土台と、最初の一つ(URL・IP の判定)

- `SukhiFedi.Sara`(Port の pool)と `sukhi-sara` の振り分けを作り、`Matrix.Rules.Sara` をその上に載せ替える。
- `UrlGuard` の IP の判定を `Backend` の差し込み口にし、#223 の `ipguard.sara` を影で入れる。main の表は `ipguard.sara` と同じ行を持ち、同じ例の fixture(`shared/test/fixtures/url_guard_ips.json`)もあるので、最初の一つにしやすい。
- ほかの部分も、例は同じように JSON の fixture にして、Elixir の test と sara の test の両方で通す(#223 の進め方 2)。

### 段階 3: 公開範囲と origin と f799 の形

- `audience.sara`(#223)を影に。`Notes.Read.visible_to?` から DB の問いを外に出す形(#223 §2.3)を、先に Elixir で揃える。
- `DeliverySuspension.Origin` と `Notice.parse/2` を sara で書く。f799 は下書きの仕様なので、名前が変わったときに、和の腕が足りないところで止まるのが効く。

### 段階 4: 受信箱の分類と振り分け

- #223 の進め方 1 のうち、振り分けの表(`AP.Instructions.Route`)は main に入った。残りは、活動を 1 回だけ読んで型にすること。それから `inbox.sara` を影に。

### 段階 5: Matrix を同じバイナリへ

- push rules を sara で書き、状態解決(既にある)と同じ `sukhi-sara` に入れる。

### 段階 6: テキスト(あとで、要るなら)

- linkify と OpenGraph の meta から。HTML の消毒は大きく、HtmlSanitizeEx の癖(`native-seams.md` の「quirks」)を写す必要があるので最後。
- Port の往復が重いと測れたものだけ、NIF を考える。

### このプランに入れないもの

- **hosigraph の部品を sara で書き直すこと。** GHC と Racket がプロセスから消えれば、1.2 の 1・2 がまとめて消えるので、メモリには一番効く手になりうる。ただし hosigraph の設計の話で、sukhi の中ではできない。
- EDN をやめて二進の形にすること(1.2 の 4)。hosigraph-ex の側。

---

## 5. 決めてほしいこと

1. 段階 0 は入った。本番で三回(起動直後、静かなとき、配達のあと)測って、段階 1 のどれから始めるか。
2. 配達の本文を一回だけ置く場所: 今の保管(内容で引く)か、outbox の行か。
3. 小さい箱での Racket の読み手の数(2 を提案)。hosigraph に頼むかどうか。
4. sara は Port だけで進め、NIF は測ってから、でよいか。
5. 答えられないときの倒し方: 判定は「通さない」、振り分けは「Elixir の答え」でよいか。
6. sara の最初の一つ: URL・IP の判定(提案)か、ほかか。

## 付録: sara の Port を測ったときのこと

- 2026-12-17、Linux x86_64、gcc。`sh sara/matrix/runtime/cc.sh` で作った `matrix-stateres`。
- 頼みは、2,000 人の部屋で 1,000 人が抜けたかどうかで食い違う二つの状態(作る script は残していない。`tests/big_room.sara` と同じ筋書き)。
- Port と同じく標準入力に 1 行ずつ送り、`/proc/<pid>/status` の `VmRSS` と `VmHWM` を読んだ。

| | 頼みの大きさ | かかった時間 | VmHWM |
|---|---|---|---|
| 待っているとき | — | — | 1.6 MB |
| 50 人ぶん食い違う | 3.8 万字 | 0.01 秒 | 2.3 MB |
| 1,000 人ぶん食い違う | 77 万字 | 0.19 秒 | 12.4 MB |
| 同じ頼みをもう一度 | 77 万字 | 0.19 秒 | 12.5 MB |
