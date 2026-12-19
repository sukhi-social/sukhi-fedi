<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
# sukhi の仕様(日本語版・読み方)

ActivityPub や HTTP の知識がなくても読めるように書き直した版です。前提にしているのは、「もし A ならば B」「B でないなら A でない」といった基本的な論理が分かることだけです。英語版([README.md](README.md))が正本で、食い違いがあれば英語版に合わせます。

## 先に知っておく言葉

| 言葉 | ここでの意味 |
| --- | --- |
| サーバ | ActivityPub で投稿をやりとりする、一つ一つの運営単位。sukhi もその一つ。 |
| actor(アクター) | 「だれが」にあたるもの。ユーザーの口座のようなもの。URL で名前が付く。 |
| activity(アクティビティ) | 「何をした」にあたる一通のメッセージ。投稿する、フォローする、など。 |
| inbox(受信箱) | サーバが activity を受け取る窓口の URL。 |
| 署名 | 送り主が「この鍵を持つ者が送った」と証明するための印。鍵の持ち主だけが作れる。 |
| ダイジェスト | 本文から計算した短い値。本文が一文字でも変わると別の値になる。 |

## 必須・推奨・任意

仕様の文では、守る強さを三つの語で書き分けます(RFC 2119 に従う用法です)。

| 語 | 意味 | 守らないと |
| --- | --- | --- |
| 必須(MUST) | 守らなければならない | 他のサーバと通信できない、データを失う、安全でなくなる |
| 推奨(SHOULD) | 特別な理由がなければ守る | 動くが、他のサーバに迷惑がかかる、または効率が落ちる |
| 任意(MAY) | 好きにしてよい | 何も起きない(sukhi がそうしている、というだけ) |

「必須」は、真似をした実装が通信できなくなる場合に限って使っています。

## 一覧

sukhi の仕様の本文は、[sukhi-social/spec-sukhi](https://github.com/sukhi-social/spec-sukhi)(`https://spec.sukhi.social` で配信する予定)にあります。ここでは `sukhi-0001` から `sukhi-0004` と呼んでいましたが、あちらでは `sukhi-1` から `sukhi-4` です。

| 名前 | 題 | 一言で |
| --- | --- | --- |
| [sukhi-1](https://github.com/sukhi-social/spec-sukhi/blob/main/specs/sukhi-1-signature-fallback.ja.md) | 署名方式のやりなおし | 相手がどの署名方式を受けるか分からないとき、一度だけ別の方式でやりなおす |
| [sukhi-2](https://github.com/sukhi-social/spec-sukhi/blob/main/specs/sukhi-2-follower-sync-guard.ja.md) | フォロワー一覧の安全な突き合わせ | 一覧が空・一部しか見えないときは、何も消さない |
| [sukhi-3](https://github.com/sukhi-social/spec-sukhi/blob/main/specs/sukhi-3-legacy-quote-profile.ja.md) | 引用の互換の形 | 引用を三通りの書き方で送り、どれでも読めるようにする |
| [sukhi-4](https://github.com/sukhi-social/spec-sukhi/blob/main/specs/sukhi-4-signer-binding.ja.md) | 署名した者と名乗った者の結び付け | 「署名が正しい」だけでは足りない |
