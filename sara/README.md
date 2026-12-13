<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
# sara/: sukhi-fedi の判断の芯を sara で書いたもの

Elixir の実装から「決めるだけで、何も読み書きしない」部分を取り出し、[sara](https://github.com/sara-panna/sara-lang) で書き直した試作です。
本番のコードは何も変えていません。設計の話は [PLAN.md](PLAN.md) にあります。

| ファイル | 中身 | 元の Elixir |
|---|---|---|
| `fedi/json.sara` | JSON の値 `J` と、読み出しの小道具(`textAt?`、`ref?` など) | `Instructions.Extract` の一部 |
| `fedi/addr.sara` | URL を分けて、同じホストか、こちらのホストかを見る | `Extract.same_host?` / `own_host?` |
| `fedi/ipguard.sara` | 宛先 IP が公開アドレスかを、表で決める | `SukhiShared.UrlGuard.public_ip?` |
| `fedi/audience.sara` | 宛先から公開範囲を決め、見てよい相手を決める | `Extract.visibility_from`、`Notes.Read.visible_to?`、`Visibility` |
| `fedi/inbox.sara` | 受信した活動を分類し、何をするかの列にする | `Fedi.Inbox`、`AP.Instructions.execute` |

## 走らせ方

[cotta](https://github.com/sara-panna/cotta)(stage0 の isara)と saralib-std を横に置き、cotta を `dune build` してから:

```sh
COTTA=../cotta SARALIB_STD=../saralib-std sh sara/run.sh
```

各テスト(`sara/tests/*.sara`)の 1 行目に、期待する出力が書いてあります。
