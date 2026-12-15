<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
# 0.4 のサーバーを、いまの版へ移す

> **意図:** a6253f7(v0.4.14。データは PostgreSQL)で動いているサーバーを、いまの版(v1。データは hosigraph、アカウントとサインインは PostgreSQL)へ、人・投稿・つながり・鍵を保ったまま移す。
> **読む人の困りごと(仮説):** 「移したら、フォロワーや投稿は残る? 他のサーバーから見て別人にならない? 失敗したら戻れる?」
>
> 状態: **案。アプリ側(書き出し → 取り込み)は CI で通しを確かめた**(`.github/workflows/migrate-0.4.yml`。a6253f7 自身が作った表に種データを入れ、書き出して取り込む)。**箱の上の手順と `scripts/sukhi-migrate-0.4.sh` は、まだ実機で通していない**(§8)。

## 1. 一言で

```
 受け付けを止める ─▶ 送り残しが 0 になるのを待つ ─▶ 古いアプリを止める(PostgreSQL は残す)
       │
       ▼
 控え(pg_dump) ─▶ 書き出し(rows.edn + manifest。古い DB は読むだけ) ─▶ 新しい版へ取り込み ─▶ 起動して開ける
```

- **古いデータベースには一度も書かない。** 書き出しは READ ONLY のトランザクションで読むだけ。だから、どの段階で止まっても、古いサーバーをそのまま起こせば元に戻る(§7)。
- 新しい版の PostgreSQL は、**古いものとは別の名前の DB** にする(例: `sukhi_fedi_v1`)。同じ名前だとスクリプトが止める。
- 取り込みは**空のサーバーにだけ**入れる。途中で止まったら `reset`(新しい側だけを空にする)→ もう一度 `import`。

## 2. 何が移り、何が移らないか

**そのまま移る(新しい id になるが、古い番号でも開ける):** アカウント(鍵・パスワード・二段階認証・passkey・設定)、投稿(メディア・タグ・投票・絵文字・プレビュー)、フォロー、ブースト、リアクション、通知、サインイン中のアプリとトークン、招待。

**0.4 で増えた表も移る:** ブロック、ミュート(期限つき)、ブックマーク、ピン、アカウントのメモ、リスト、フォローリクエスト、投票した記録、フォロー招待、関係を決めた他サーバー、リレー、通報、ご意見、引用の許可、下書き、デコ(とその投稿・フォロワー・設定)、お知らせと「読んだ」、管理の記録、アカウント削除の予約。

**形が変わるもの:**
- 他サーバーについての四つの表(`instance_blocks` `bubble_instances` `map_peers` `monitored_instances`)は、ドメインごとに一つの「サーバー」の記録にまとまる。
- デコの看板(`has_actor` のデコ)は、同じアドレス(`https://ドメイン/users/<slug>-deco`)と**同じ鍵**の Group アカウントとして作り直す。他のサーバーから見て同じ相手のまま。ローカルのユーザー名と重なる看板は作らず、レポートに `plate_name_taken` と出る。

**移らないもの(理由つき。取り込みのレポートには出ない):**

| 表 | 理由 | 移す前にすること |
| --- | --- | --- |
| `scheduled_statuses`(予約投稿) | 新しい版は予約を別の形で持つ | **止める前に、投稿してもらうか取り消してもらう**(§4 の 1) |
| `outbox`、Oban の仕事 | 送り残しは移さない | 受け付けを止めて、0 になるまで待つ(§4 の 3) |
| `inbound_events` `outbound_events` `delivery_receipts` `metric_samples` `nodeinfo_snapshots` `pull_log` `note_cleanup_ledger` `maintenance_runs` | 記録(ログ)。書き出しの manifest には数だけ残る | なし |
| `pull_*`(取りに行く連合の状態) | 新しい版がもう一度覚える | なし |
| `webauthn_challenges` | 数分で消えるもの | なし |

**取り込めない行(レポートに理由つきで数が出る):** 古いサーバーが相手を知らないフォロワーやリクエスト(`follower_unknown` `actor_unknown`)、消えた投稿やリストを指す行(`no_note` `no_list` など)、重なり(`merged`)。

## 3. 用意するもの

- 古いサーバーが **ちょうど a6253f7** であること。違う版なら書き出しが止まる(最新のマイグレーションが `20261029000001` か見る)。先に a6253f7 へ上げて、一度起動しておく。
- 新しい版の設定一式(`docs/OPS_PREPARE.ja.md` と `OPS_DEPLOY.ja.md`): combined の image(`ghcr.io/sukhi-social/sukhi-fedi-combined:v1`)、環境変数のファイル(`LEGAL_FLAVOR`、`DB_*` は**新しい DB 名**、`SUKHI_STORE` は**消す**)、`instance.json`、データのボリューム。ドメインは同じにする(アドレスが変わると別人になる)。
- 古い compose に **watchtower** があるなら止めておく(移している最中に古い側の image が替わらないように)。
- 置き場: 控えと rows.edn が入るだけの空き(目安: DB の大きさの 2〜3 倍)。`reset` は新しいストアを消さずに**よける**ので、やり直すたびにその分も増える。

スクリプトの設定(詳しくは `scripts/sukhi-migrate-0.4.sh` の先頭):

```sh
export OLD_DATABASE_URL='ecto://postgres:<パスワード>@postgres:5432/sukhi_fedi'   # 古い DB
export SUKHI_IMAGE=ghcr.io/sukhi-social/sukhi-fedi-combined:v1
export SUKHI_ENV_FILE=/path/to/new.env            # 新しいユニットが読むのと同じもの。秘密も中に書く
export SUKHI_VOLUME=sukhi-data                     # /var/lib/sukhi に入る
export SUKHI_INSTANCE=/path/to/instance.json
export SUKHI_PODMAN_ARGS='--network sukhi_default' # 古い compose の postgres に届くネットワーク(名前は docker network ls で)
export SUKHI_WORK_DIR=/srv/sukhi-migrate-0.4
```

## 4. 手順

1. **知らせる。** いつ止めるか、予約投稿は前日までに投稿か取り消しを、と伝える。
2. **数える(何も書かない):** `scripts/sukhi-migrate-0.4.sh check`
   表ごとの行数、外す表と理由、送り残し(`outbox` / `jobs_due`)と、`jobs_due` の内訳(仕事の種類と状態ごと: `jobs_due_by`)、先の予定の仕事(`jobs_booked`、仕事の種類ごと)が出る。版が違えばここで止まる。時刻を過ぎた予約(`scheduled`)は、止まっているサーバーが動かさないので `jobs_due` に数える。
3. **受け付けを止めて、送り残しを待つ。** 入口(cloudflared や nginx)を止めて、外からの受信と書き込みを止める。他のサーバーは 5xx を受けると、あとで送り直してくれる。古いアプリはそのまま動かして、`check` の `outbox` と `jobs_due` が 0 になるまで待つ。
4. **古いアプリを止める**(PostgreSQL だけ残す): `docker compose stop gateway delivery bun api`
5. **控え:** `scripts/sukhi-migrate-0.4.sh backup` — `pg_dump -Fc` を取り、読み戻せるかも確かめる。
6. **書き出し:** `scripts/sukhi-migrate-0.4.sh export` — `rows.edn` と `rows.manifest.json` ができる。manifest には行数・外した表・sha256 が入る。送り残しがあると止まる(どうしても捨てるなら `SUKHI_ALLOW_PENDING=1`。その分は失われる)。
7. **取り込み**(新しいユニットは止めたまま): `scripts/sukhi-migrate-0.4.sh import`
   rows.edn が manifest と同じか確かめ、新しい DB の表を作ってから取り込む。最後に、書き出した行が全部読まれたかを表ごとに照らす。表ごとのレポート(書いた数・飛ばした理由)は `import.log` に残る。
8. **新しい版を起動して、確かめてから開ける。** 管理者でサインインできる、自分の投稿とフォロワー数が見える、デコの看板がある、を見てから入口を戻す。

**compose でない古い側**(haloy など、アプリが単一のコンテナで、DB や NATS が別コンテナの箱)では、3・4 の「入口を止める」「`docker compose stop gateway delivery bun api`」を、その箱のやり方に読み替える。入口(nginx など)が**他のサーバーと共用**なら、それごとは止めない(止めると巻き込む)。そのサーバーの名前だけ、前段(Cloudflare など)で受け付けを止める。

時間の目安: 取り込みは行数しだい(未計測)。止めている時間を短くしたければ、前日に 2・5・6・7 を練習として通しておく(`reset` で新しい側は何度でも空にできる)。

## 5. 途中で止まったら

- `check` / `export` が止まった: 古い DB は読んだだけ。理由を読んで直し、もう一度。
- `import` が止まった: 新しい側に半分入っている。新しいユニットは止めたまま、
  `scripts/sukhi-migrate-0.4.sh reset --confirm "erase the new server's data"` → `import`。
  `reset` は、対象の DB が 0.4 のもの(a6253f7 の最新の migration が入っている)なら、何も動かさずに止まる。新しい unit が systemd で見えないとき(別のユーザーで実行している、unit の名前が違う、など)は「止まっているか分からない」として止まる。自分で止めたうえで `SUKHI_ASSUME_STOPPED=1` を付ける。
  `reset` は新しいストアのディレクトリを `ecto_hosi.before-reset-<時刻>` に**よけて**(消さない)、取り込みが書く PostgreSQL の表を空にする。古い DB には触らない。

## 6. 決めたこと(既定)

- 古いデータは PostgreSQL にある前提(`SUKHI_STORE` を Datalevin にしていた e3eef55 のサーバーは、これまでどおり `sukhi-export` で)。
- `map_peers`(地図に載せる相手)は、新しい版の「サーバー」の `on_map` として移す。
- 予約投稿は移さない(移す前に投稿か取り消し)。送り残しは移さない(0 まで待つ)。
- 古いサーバーが知らないフォロワーは移さない(理由つきで数える)。
- 新しい版の PostgreSQL は別の DB 名にして、古い DB は戻り先として残す。

## 7. 戻し方

新しい版を開ける前なら、何も失わない: 新しいユニットを止め、`docker compose start` で古いアプリを起こし、入口を戻す。古い DB は書き換えていない。
開けたあとに戻すと、そのあと新しい版で起きたこと(投稿・フォロー)は古い側にはない。戻すなら早いうちに。

## 8. 未確認

- `scripts/sukhi-migrate-0.4.sh` を実際の箱(docker / podman、ネットワーク、秘密の渡し方)で通していない。
- 本物の大きさのデータでの時間と、hosigraph の書き込みの重さ。
- **メモリ。** 取り込みは、移す表の行を、表ごとにメモリへ全部持つ(`Rows.stream` は一行ずつだが、集めてから書く)。投稿が数百万件の箱では、上限を実データで測ってから。
- `jobs_due` が 0 にならない箱。古い `retryable` や `available` が残っていると、書き出しは `SUKHI_ALLOW_PENDING=1` でしか通らない。何が残っているかは、止まったときの内訳で見る。
- ブースト・いいね・フォローの activity のアドレス(新しい版が作り直すもの)が、0.4 で送ったものと同じになるか。違うと、取り消し(Undo)が相手に届かないことがある。
- 新しい版を開けた直後に、他のサーバーの送り直しがまとめて届いたときの重さ。
