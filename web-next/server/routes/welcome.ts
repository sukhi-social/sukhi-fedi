// SPDX-License-Identifier: AGPL-3.0-or-later
// 歓迎の専用頁(/welcome)。
// チュートリアル形式で、アプリの紹介と Chrome 向け PWA インストール推薦を案内する。

import { gwCookie } from '../gateway.ts';
import { html } from '../html.ts';
import { asQuery, ok, route, type Ctx, type Reply } from '../http.ts';
import { layout } from '../views/layout.ts';
import type { Auth } from './security.ts';

// パスキーをすすめるのは、ここで足せて(manageable)、まだ一つも無い人にだけ。
// 訊けなかったときは、すすめない(歓迎の頁は、そのまま出す)。
async function wantsPasskey(ctx: Ctx): Promise<boolean> {
  const state = await gwCookie<Auth>(ctx, 'GET', '/auth/state').catch(() => null);
  return state?.status === 200 && state.body.manageable && state.body.passkeys.length === 0;
}

async function welcomePage(ctx: Ctx): Promise<Reply> {
  const t = ctx.t;
  const me = ctx.session?.token ? await ctx.me().catch(() => null) : null;
  // 出すかどうかの残り半分(この端末の指紋・顔・画面ロックが使えるか)は、ブラウザが決める(app.js)。
  const passkey = me && (await wantsPasskey(ctx))
    ? html`<div class="welcome-card stack" data-pwa-step="passkey" data-passkey-offer data-shown-as="${asQuery(me)}" hidden>
      <h2 class="text-base">${t('pwa.passkeyTitle')}</h2>
      <p class="prose-small">${t('pwa.passkeyMsg')}</p>
      <p class="prose-small">${t('pwa.passkeyNote')}</p>
      <p class="prose-small" role="alert" data-passkey-error hidden></p>
      <div class="pwa-install-actions">
        <button type="button" class="btn primary px-6 py-2" data-passkey-register>${t('pwa.passkeyBtn')}</button>
        <button type="button" class="btn secondary px-6 py-2" data-passkey-later>${t('pwa.dismissBtn')}</button>
      </div>
    </div>`
    : '';

  const body = html`<div class="measure stack welcome-container" data-welcome-page>
    <section class="hero">
      <h1>${t('pwa.welcomeTitle')}</h1>
    </section>

    <div class="welcome-card stack" data-pwa-step="welcome">
      <p class="prose-small">${t('pwa.welcomeDesc')}</p>
      <div class="pwa-install-actions">
        <button type="button" class="btn primary px-6 py-2" data-pwa-next>${t('pwa.welcomeNext')}</button>
      </div>
    </div>

    ${passkey}

    <div class="welcome-card stack" data-pwa-step="prompt" hidden>
      <h2 class="text-base">${t('pwa.installTitle')}</h2>
      <p class="prose-small">${t('pwa.installBanner')}</p>
      <div class="pwa-install-actions">
        <button type="button" class="btn primary px-6 py-2" data-pwa-install>${t('pwa.installBtn')}</button>
        <button type="button" class="btn secondary px-6 py-2" data-pwa-dismiss>${t('pwa.dismissBtn')}</button>
      </div>
    </div>

    <div class="welcome-card stack" data-pwa-step="installed" hidden>
      <h2 class="text-base">${t('pwa.installedTitle')}</h2>
      <p class="prose-small">${t('pwa.installedMsg')}</p>
      <div class="pwa-install-actions">
        <a href="/" class="btn primary px-6 py-2" data-pwa-start>${t('pwa.closeBtn')}</a>
      </div>
    </div>

    <div class="welcome-card stack" data-pwa-step="skipped" hidden>
      <h2 class="text-base">${t('pwa.skippedTitle')}</h2>
      <p class="prose-small">${t('pwa.skippedMsg')}</p>
      <div class="pwa-install-actions">
        <a href="/" class="btn primary px-6 py-2" data-pwa-start>${t('pwa.closeBtn')}</a>
      </div>
    </div>
  </div>`;

  return ok(layout(ctx, { title: t('pwa.welcomeTitle'), entrance: !me, legal: true, body }));
}

route('GET', '/welcome', (ctx) => welcomePage(ctx));
