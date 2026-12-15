// SPDX-License-Identifier: AGPL-3.0-or-later
// 環境からの設定。ここに集めて、ほかの場所は process.env を読まない。
//
//   PORT              待ち受けるポート(既定 5174)
//   GATEWAY_URL       Elixir gateway のもと(既定 http://localhost:4000)
//   PUBLIC_ORIGIN     ブラウザから見えるこのサイトの origin。OAuth の戻り先に使う
//   COOKIE_SECURE     1 のとき、cookie に Secure を付ける(https の裏に置くとき)
//   POST_DELAY_MIN    投稿が上がるまでの「見直しの余白」(分、既定 15 = 約四半刻)。0 ならすぐ上がる。
//                     1〜5 は 6 に上げる(postDelay。gateway は 5 分より近い予約を断る)
//   NOTIFY_HOLD_MIN   通知をポツポツ届けるまでの間(分、既定 60 = 一刻のうち)
//   ABOUT_URL         はじめての人の行き先(既定 https://about.sukhi.social)。空にすると、ここの入口を見せる
//   SITE_NAME         ナビ・入口の帯・<title> に出すサイトの名前(既定 sukhi-fedi)
//   SITE_LOGO         その横に出すロゴの画像。`/…` のパスか `https://…`(既定 /favicon.png)。
//                     image を焼きなおさずに替えるなら、data/brand/ にファイルを置いて /brand/<ファイル名> を書く
//   SITE_THEME        見た目のテーマ(about / ink。既定 about)。server/theme.ts。知らない名前は about
//   ME_TTL_MS         手元にひかえた「自分」(設定を含む)を、gateway に引きなおすまでの間(ms、既定 15000)。
//                     別の端末・別のタブで変えた設定が、この間のうちに届く
//   GOV_URL           管理の窓口(web-gov)のもと。設定の「管理」がここへ案内する。
//                     既定は PUBLIC_ORIGIN の名前の頭に gov. を付けたもの(sukhi.social → https://gov.sukhi.social)
//   SUKHI_DEV_TOKEN   dev のときだけ。入った状態から始める(mock 用)

import { fileURLToPath } from 'node:url';
import { parseTheme } from './theme.ts';

const port = Number(process.env.PORT ?? 5174);

// 管理の窓口のもと。GOV_URL があればそれ、無ければこのサイトの名前に gov. を付ける。
// gov は別の origin に置く(管理のトークンを、ふだんの頁と分けるため。docs/GOV_PLAN.ja.md)。
export function govUrlFrom(govUrl: string | undefined, publicOrigin: string): string {
  const given = (govUrl ?? '').trim();
  if (given) return given.replace(/\/$/, '');
  return `https://gov.${new URL(publicOrigin).hostname}`;
}

// gateway は、5 分より近い scheduled_at を断る(`ScheduledStatuses` の @min_lead_seconds)。
// 預かりの時刻は「いま + この分」で、gateway に着くまでに少し減るので、5 ちょうどでも断られうる。
// だから、預かるなら 6 分から。0(預からない)はそのまま。数でないものは既定の 15。
export const MIN_POST_DELAY = 6;

export function postDelay(raw: string | undefined): number {
  const n = Number(raw ?? 15);
  if (!Number.isFinite(n) || n < 0) return 15;
  if (n === 0) return 0;
  return Math.max(n, MIN_POST_DELAY);
}
// URL.pathname は、日本語・韓国語のフォルダー名を %XX にしてしまう。ディスクのパスには fileURLToPath。
const here = (rel: string) => fileURLToPath(new URL(rel, import.meta.url));

export const config = {
  port,
  gateway: (process.env.GATEWAY_URL ?? 'http://localhost:4000').replace(/\/$/, ''),
  publicOrigin: (process.env.PUBLIC_ORIGIN ?? `http://localhost:${port}`).replace(/\/$/, ''),
  siteName: (process.env.SITE_NAME ?? '').trim() || 'sukhi-fedi',
  // パス(/…)か http(s) の URL だけ。ほかは既定に戻す。
  siteLogo: /^(\/(?!\/)|https?:\/\/)/.test((process.env.SITE_LOGO ?? '').trim())
    ? (process.env.SITE_LOGO ?? '').trim()
    : '/favicon.png',
  theme: parseTheme(process.env.SITE_THEME),
  govUrl: govUrlFrom(process.env.GOV_URL, process.env.PUBLIC_ORIGIN ?? `http://localhost:${port}`),
  aboutUrl: (process.env.ABOUT_URL ?? 'https://about.sukhi.social').replace(/\/$/, ''),
  secureCookie: process.env.COOKIE_SECURE === '1',
  postDelayMin: postDelay(process.env.POST_DELAY_MIN),
  notifyHoldMin: Number(process.env.NOTIFY_HOLD_MIN ?? 60),
  meTtlMs: Number(process.env.ME_TTL_MS ?? 15_000),
  devToken: process.env.NODE_ENV === 'production' ? undefined : process.env.SUKHI_DEV_TOKEN,
  // 書き読みの scope。広げたら、登録しなおしになる(client.ts が比べる)。
  scopes: 'read write follow push',
  dataDir: here('../data/'),
  publicDir: here('../public/'),
  nodeModules: here('../node_modules/')
};
