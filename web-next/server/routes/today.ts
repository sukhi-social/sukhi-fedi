// SPDX-License-Identifier: AGPL-3.0-or-later
// 「きょう」。アプリを開いたとき、まず見る一枚: あいさつ、前に来てから(通知の数だけ)、行き先の一覧。
// 投稿の流れは出さない ── 行き先は自分で選ぶ。数えるのは server/notify.ts の unseen 一か所(ここでは足さない)。

import { html, type SafeHtml } from '../html.ts';
import { GatewayError } from '../gateway.ts';
import { ok, route, type Ctx } from '../http.ts';
import { unseen } from '../notify.ts';
import { icon, type IconName } from '../views/parts.ts';
import { layout } from '../views/layout.ts';
import { needMe } from './shared.ts';

// 閲覧者の時刻(tz が分かればそれ、なければ UTC)での、時。
export function hourOf(now: Date, tz?: string): number {
  try {
    return Number(new Intl.DateTimeFormat('en-GB', { hour: 'numeric', hourCycle: 'h23', timeZone: tz ?? 'UTC' }).format(now));
  } catch {
    return now.getUTCHours();
  }
}

export function helloKey(hour: number): 'today.helloNight' | 'today.helloMorning' | 'today.helloDay' | 'today.helloEvening' {
  if (hour < 5) return 'today.helloNight';
  if (hour < 12) return 'today.helloMorning';
  if (hour < 18) return 'today.helloDay';
  return 'today.helloEvening';
}

async function counts(ctx: Ctx): Promise<{ direct: number; ambient: number }> {
  try {
    return await unseen(ctx);
  } catch (e) {
    if (e instanceof GatewayError || e instanceof TypeError) return { direct: 0, ambient: 0 };
    throw e;
  }
}

route('GET', '/today', async (ctx) => {
  const t = ctx.t;
  const me = await needMe(ctx);
  const n = await counts(ctx);
  const lines: string[] = [];
  if (n.direct > 0) lines.push(t('today.direct', { n: n.direct }));
  if (n.ambient > 0) lines.push(t('today.ambient'));

  const go = (href: string, ico: IconName, label: string, hint: string): SafeHtml =>
    html`<li><a href="${href}" up-preload>${icon(ico)}<span><b>${label}</b><small>${hint}</small></span></a></li>`;

  const body = html`<section class="today timeline" aria-labelledby="today-hello">
    <h1 id="today-hello" class="today-hello">${t(helloKey(hourOf(new Date(), ctx.tz)))}</h1>
    <section class="today-since" aria-labelledby="today-since-h">
      <h2 id="today-since-h" class="today-sec">${t('today.since')}</h2>
      ${lines.length ? html`<ul>${lines.map((l) => html`<li>${l}</li>`)}</ul>` : html`<p>${t('today.nothing')}</p>`}
    </section>
    <section aria-labelledby="today-go-h">
      <h2 id="today-go-h" class="today-sec">${t('today.go')}</h2>
      <ul class="today-go">
        ${go('/', 'home', t('today.goHome'), t('today.goHomeHint'))}
        ${go('/compose', 'compose', t('today.goCompose'), t('today.goComposeHint'))}
        ${go('/notifications', 'bell', t('today.goNotifications'), t('today.goNotificationsHint'))}
        ${go('/rooms', 'users', t('today.goRooms'), t('today.goRoomsHint'))}
        ${go('/search', 'search', t('today.goSearch'), t('today.goSearchHint'))}
      </ul>
    </section>
  </section>`;
  return ok(layout(ctx, { title: t('today.title'), me, body }));
});
