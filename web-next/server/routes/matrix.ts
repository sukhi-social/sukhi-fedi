// SPDX-License-Identifier: AGPL-3.0-or-later
// Matrix の端末と鍵: Matrix のアプリ(Element など)が「ここで本人確認をして」と送ってくる頁。
// gateway の MatrixSettingsController の口を、cookie を一本添えて呼ぶ(gwCookie)。
//
// アプリから来るときは ?action=… が付く(Matrix の決まり、MSC4191)。
//   org.matrix.device_delete&device_id=X  → その端末の「サインアウトさせる」を開いておく
//   org.matrix.cross_signing_reset        → 「作りなおしを認める」を開いておく
//   ほか(一覧・見る)                    → 一覧を出すだけ
// どちらの操作も本人確認つき。ログインと安全の頁と同じ欄(reauthField)を使う。
// Matrix のサーバー(アドオンか、別に立てた sukhi-matrix)が無いときは、gateway が 404 を返すので、この頁も 404。

import { gwCookie, type CookieReply } from '../gateway.ts';
import { html, type SafeHtml } from '../html.ts';
import { asQuery, NotFound, ok, redirect, route, type Ctx, type Reply } from '../http.ts';
import { timeWords } from '../time.ts';
import { layout } from '../views/layout.ts';
import { explain, reauthField, reauthOf, type Auth } from './security.ts';
import { needMe } from './shared.ts';

export type MatrixDevice = { device_id: string; display_name?: string; last_seen_ts?: number };
export type MatrixState = { user_id: string; devices: MatrixDevice[]; reset_until: number | null };

// 開いておく折りたたみの印。URL に載るので、形を決めておく。端末の ID は Matrix の決まりの文字だけ。
const OPEN = /^(reset|dev:[A-Za-z0-9._~-]{1,64})$/;
export const openOf = (v: string) => (OPEN.test(v) ? v : '');

// アプリから来たときの ?action= を、開いておく折りたたみに。
export function openFromAction(action: string | null, deviceId: string | null): string {
  if (action === 'org.matrix.cross_signing_reset') return 'reset';
  if ((action === 'org.matrix.device_delete' || action === 'org.matrix.session_end') && deviceId) return openOf(`dev:${deviceId}`);
  return '';
}

const str = (f: FormData, k: string) => String(f.get(k) ?? '');
const good = (r: CookieReply) => r.status >= 200 && r.status < 300;
const back = (open: string) => `/settings/matrix${open ? `?open=${encodeURIComponent(open)}` : ''}`;

type Opts = { open?: string; error?: { where: 'device' | 'reset'; code?: string }; status?: number };

async function matrixPage(ctx: Ctx, o: Opts = {}): Promise<Reply> {
  const t = ctx.t;
  const me = await needMe(ctx);
  const head = html`<header class="timeline page-head"><h1>${t('matrix.title')}</h1></header>`;
  const backLink = html`<p class="prose-small"><a class="chip" href="/settings/security">${t('matrix.backToSecurity')}</a></p>`;
  const wrap = (inner: SafeHtml, status = 200) =>
    ok(layout(ctx, { title: t('matrix.title'), me, body: html`${head}<div class="timeline stack">${inner}</div>` }), status);

  const auth = await gwCookie<Auth>(ctx, 'GET', '/auth/state');
  const a = auth.status === 200 ? (auth.body as Auth) : null;
  if (!a || !a.manageable) {
    return wrap(
      html`<section class="stack"><p>${t('security.needRelogin')}</p><p><a class="chip" href="/login?next=/settings/matrix">${t('security.reloginLink')}</a></p></section>`
    );
  }
  // 入れ替えて使っているとき: cookie の持ち主と、いま見せているアカウントが違うと、別の人の端末を出してしまう。
  if (a.acct !== me.username) {
    return wrap(
      html`<section class="stack"><p>${t('security.accountMismatch', { acct: a.acct })}</p><p><a class="chip" href="/login?next=/settings/matrix">${t('security.reloginLink')}</a></p></section>`
    );
  }

  const state = await gwCookie<MatrixState>(ctx, 'GET', '/settings/matrix/state');
  if (state.status === 404) throw new NotFound();
  if (!good(state)) return wrap(html`<p class="error">${t('common.readFailed')}</p>${backLink}`);
  const s = state.body as MatrixState;

  const open = o.open ?? '';
  const err = (where: 'device' | 'reset') =>
    o.error?.where === where ? html`<p class="error" role="alert">${explainMatrix(ctx, o.error.code, a.has_password)}</p>` : '';
  const fold = (key: string, label: string, form: SafeHtml) =>
    html`<details ${open === key ? 'open' : ''}><summary class="chip">${label}</summary>${form}</details>`;

  // ── 端末 ──
  const devices = s.devices ?? [];
  const deviceSection = html`<section class="stack">
    <h2 class="text-base">${t('matrix.devicesTitle')}</h2>
    <p class="prose-small">${t('matrix.devicesHelp')}</p>
    ${devices.length === 0
      ? html`<p class="muted">${t('matrix.devicesNone')}</p>`
      : html`<ul class="rows">
          ${devices.map((d) => {
            const key = openOf(`dev:${d.device_id}`);
            const seen = d.last_seen_ts ? timeWords(new Date(d.last_seen_ts).toISOString(), ctx.locale, new Date(), ctx.tz) : '—';
            return html`<li>
              <span>${d.display_name ?? d.device_id} <span class="muted text-sm"><code>${d.device_id}</code></span></span>
              <span class="muted text-sm">${t('security.lastUsed')}: ${seen}</span>
              ${key
                ? fold(
                    key,
                    t('matrix.signOut'),
                    html`<form class="stack" method="post" action="/settings/matrix/devices/${encodeURIComponent(d.device_id)}/sign_out${asQuery(me)}">
                      ${reauthField(ctx, a, key, '/settings/matrix/reauth')}
                      <div><button type="submit" class="btn px-6 py-2">${t('matrix.signOut')}</button></div>
                    </form>`
                  )
                : ''}
            </li>`;
          })}
        </ul>`}
    ${err('device')}
  </section>`;

  // ── 鍵の作りなおし ──
  const resetOpen = typeof s.reset_until === 'number' && s.reset_until > Date.now();
  const resetSection = html`<section class="stack">
    <h2 class="text-base">${t('matrix.resetTitle')}</h2>
    <p class="prose-small">${t('matrix.resetHelp')}</p>
    ${resetOpen ? html`<p class="notice" role="status">${t('matrix.resetOpen')}</p>` : ''}
    ${fold(
      'reset',
      t('matrix.resetApprove'),
      html`<form class="stack" method="post" action="/settings/matrix/reset${asQuery(me)}">
        ${reauthField(ctx, a, 'reset', '/settings/matrix/reauth')}
        <div><button type="submit" class="btn px-6 py-2">${t('matrix.resetApprove')}</button></div>
      </form>`
    )}
    ${err('reset')}
  </section>`;

  return wrap(
    html`<p class="prose-small">${t('matrix.intro', { user: s.user_id })}</p>
      <div class="settings-form">${deviceSection}${resetSection}</div>${backLink}`,
    o.status ?? 200
  );
}

function explainMatrix(ctx: Ctx, code: string | undefined, hasPassword: boolean): string {
  if (code === 'not_found') return ctx.t('matrix.deviceGone');
  if (code === 'no_matrix_account') return ctx.t('matrix.notUsed');
  if (code === 'matrix_unavailable') return ctx.t('matrix.unavailable');
  return explain(ctx, code, hasPassword);
}

function failed(ctx: Ctx, r: CookieReply, where: 'device' | 'reset', open: string): Promise<Reply> {
  if (r.status === 404 && where === 'reset') throw new NotFound();
  return matrixPage(ctx, { open, error: { where, code: r.body.error }, status: r.status === 429 ? 429 : 422 });
}

route('GET', '/settings/matrix', async (ctx) => {
  const q = ctx.url.searchParams;
  const open = openOf(q.get('open') ?? '') || openFromAction(q.get('action'), q.get('device_id'));
  return matrixPage(ctx, { open });
});

// 本人確認のコードを送って、押した折りたたみを開いて戻る。
route('POST', '/settings/matrix/reauth', async (ctx) => {
  await needMe(ctx);
  const f = await ctx.form();
  const open = openOf(str(f, 'open'));
  const a = await gwCookie<Auth>(ctx, 'GET', '/auth/state');
  const r = await gwCookie(ctx, 'POST', '/settings/reauth/request', {});
  if (good(r)) ctx.flash('notice', ctx.t('security.codeSent'));
  else ctx.flash('error', explain(ctx, r.body.error, a.status === 200 && !!(a.body as Auth).has_password));
  return redirect(back(open));
});

route('POST', '/settings/matrix/devices/:id/sign_out', async (ctx) => {
  await needMe(ctx);
  const f = await ctx.form();
  const open = openOf(`dev:${ctx.params.id}`);
  const r = await gwCookie(ctx, 'POST', `/settings/matrix/devices/${encodeURIComponent(ctx.params.id)}/sign_out`, reauthOf(f));
  if (!good(r)) return failed(ctx, r, 'device', open);
  ctx.flash('notice', ctx.t('matrix.signedOut'));
  return redirect('/settings/matrix');
});

route('POST', '/settings/matrix/reset', async (ctx) => {
  await needMe(ctx);
  const f = await ctx.form();
  const r = await gwCookie(ctx, 'POST', '/settings/matrix/reset', reauthOf(f));
  if (!good(r)) return failed(ctx, r, 'reset', 'reset');
  ctx.flash('notice', ctx.t('matrix.resetApproved'));
  return redirect('/settings/matrix');
});
