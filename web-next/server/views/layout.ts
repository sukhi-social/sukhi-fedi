// SPDX-License-Identifier: AGPL-3.0-or-later
// 頁の枠。<head>・ナビ・<main>・スクリプトの順番を、ここ一か所で決める。
//
// Cloudflare のメール保護は、頁の中のアドレスを「[email protected]」に書き換える。<!--email_off--> の間は、そのまま通す。
// Unpoly は、いつも <main up-main> を差し替える。だから、入ったか出たかで変わるもの(ナビ)は
// <main> の外に置き、ログイン・ログアウト・ことば替えは、ふつうのフォーム(フルリロード)にする。
// 頁そのものは、View Transitions の下絵(@view-transition)が、静かにつなぐ。

import { isShell } from '../shell.ts';
import { assetUrl } from '../assets.ts';
import { config } from '../config.ts';
import { html, type SafeHtml } from '../html.ts';
import type { Ctx } from '../http.ts';
import { nudgeSlot } from '../nudge.ts';
import { MAX_ACCOUNTS, seatKey } from '../session.ts';
import { THEMES } from '../theme.ts';
import type { Account } from '../types.ts';
import { avatar, icon, entranceBar, legalFooter, type IconName } from './parts.ts';
import { notifSlots, type Where } from './notify.ts';
import type { TranslationKey } from '../i18n.ts';

type Page = {
  title: string;
  body: SafeHtml;
  me?: Account | null;
  // 入る前の画面(帯と、法的ページへの入り口を出す)。
  entrance?: boolean;
  // 本文の下に、法的ページへの入り口を出す。
  legal?: boolean;
  description?: string;
};

type Flow = { href: string; key: TranslationKey; icon: IconName };

const FLOW: Record<string, Flow> = {
  compose: { href: '/compose', key: 'nav.compose', icon: 'compose' },
  home: { href: '/', key: 'nav.home', icon: 'home' },
  notifications: { href: '/notifications', key: 'nav.notifications', icon: 'bell' },
  search: { href: '/search', key: 'nav.search', icon: 'search' },
  // sukhi のシェル(アプリ)の下の帯だけに出る二枚。
  today: { href: '/today', key: 'nav.today', icon: 'sun' },
  rooms: { href: '/rooms', key: 'rooms.title', icon: 'users' }
};

function flowLink(ctx: Ctx, f: Flow, where: Where): SafeHtml {
  const current = ctx.url.pathname === f.href || (f === FLOW.rooms && ctx.url.pathname.startsWith('/rooms')) || (f.href === '/' && ctx.url.pathname === '/timeline');
  // 通知だけ、未見のしるしを抱える。置き場は空で来て、頁が描かれたあとに public/js/app.js が満たす
  // (頁を待たせない。数え方は server/notify.ts)。バッジにはしない ── 赤も丸もなく、ただの数と、育つかたち。
  return html`<a class="nav-link nav-flow" href="${f.href}" up-preload aria-current="${current ? 'page' : null}">
    ${icon(f.icon)}
    <span class="nav-text"><span class="nav-label">${ctx.t(f.key)}</span>${f === FLOW.notifications ? notifSlots(ctx, where) : ''}</span>
  </a>`;
}

// マルチアカウント: 控えの人へ切り替えるボタンと、「アカウントを足す」。切り替えは、ふつうのフォーム(フルリロード)。
function accountItems(ctx: Ctx): SafeHtml {
  const others = ctx.session?.others ?? [];
  const s = ctx.session;
  const items = others.map((o) => {
    // 「自分」をまだ読めていない控えも、隠さない(切り替えたときに読む)。
    const label = o.me ? `@${o.me.acct}` : ctx.t('accounts.unread');
    const face = o.me ? avatar(o.me.avatar, o.me.display_name || o.me.username, 'nav-menu-avatar') : icon('user');
    return html`<form method="post" action="/account/switch">
      <input type="hidden" name="id" value="${s ? seatKey(s, o) : ''}" />
      <button type="submit" class="nav-menu-item nav-menu-account" role="menuitem" aria-label="${ctx.t('accounts.switchTo', { acct: o.me?.acct ?? label })}">${face}<span>${label}</span></button>
    </form>`;
  });
  const add = others.length + 1 < MAX_ACCOUNTS
    ? html`<a class="nav-menu-item" role="menuitem" href="/login?add=true">${icon('plus')}<span>${ctx.t('nav.addAccount')}</span></a>`
    : '';
  return html`${items}${add}<div class="nav-menu-sep" role="separator"></div>`;
}

function appNav(ctx: Ctx, me: Account): SafeHtml {
  const name = me.display_name || me.username;
  const top = [FLOW.compose, FLOW.home, FLOW.notifications, FLOW.search];
  // シェル(アプリ)では、開いたら「きょう」。下の帯は きょう / ホーム / ふたりの部屋 / 通知 の四枚。
  const bottom = isShell(ctx)
    ? [FLOW.today, FLOW.home, FLOW.rooms, FLOW.notifications]
    : [FLOW.home, FLOW.search, FLOW.compose, FLOW.notifications];
  const profileHref = `/@${me.acct}`;
  const others = ctx.session?.others ?? [];
  return html`<header class="app-nav" data-me="${me.id}" data-notif="/notifications/unseen" data-notif-stream="/notifications/stream">
    <div class="wrap app-nav-row">
      <a class="app-nav-name" href="/" up-preload>
        <img class="app-nav-mark" src="${config.siteLogo}" alt="" width="64" height="64" />${config.siteName}
      </a>
      <nav class="nav-top" aria-label="${ctx.t('nav.label')}" up-nav>
        ${top.map((f) => flowLink(ctx, f, 'top'))}
        <div class="nav-menu" x-data="{ open: false }" @click.outside="open = false" @keydown.escape="open = false" @closemenus.document="open = false">
          <button type="button" class="nav-link nav-menu-trigger nav-avatar-trigger" aria-haspopup="menu" :aria-expanded="open" aria-label="${ctx.t('nav.account')}" @click="open = !open">
            ${avatar(me.avatar, name, 'nav-avatar')}
          </button>
          <div class="nav-menu-panel" role="menu" x-show="open" x-cloak x-transition.opacity.duration.150ms>
            <a class="nav-menu-item" role="menuitem" href="${profileHref}" aria-current="${ctx.url.pathname === profileHref ? 'page' : null}">${icon('user')}<span>${ctx.t('nav.profile')}</span></a>
            <a class="nav-menu-item" role="menuitem" href="/bookmarks" aria-current="${ctx.url.pathname === '/bookmarks' ? 'page' : null}">${icon('bookmark')}<span>${ctx.t('nav.bookmarks')}</span></a>
            <a class="nav-menu-item" role="menuitem" href="/favourites" aria-current="${ctx.url.pathname === '/favourites' ? 'page' : null}">${icon('star')}<span>${ctx.t('nav.favourites')}</span></a>
            <a class="nav-menu-item" role="menuitem" href="/rooms" aria-current="${ctx.url.pathname.startsWith('/rooms') ? 'page' : null}">${icon('mail')}<span>${ctx.t('rooms.title')}</span></a>
            <a class="nav-menu-item" role="menuitem" href="/lists" aria-current="${ctx.url.pathname === '/lists' ? 'page' : null}">${icon('list')}<span>${ctx.t('nav.lists')}</span></a>
            <a class="nav-menu-item" role="menuitem" href="/settings" aria-current="${ctx.url.pathname === '/settings' ? 'page' : null}">${icon('settings')}<span>${ctx.t('nav.settings')}</span></a>
            <div class="nav-menu-sep" role="separator"></div>
            ${accountItems(ctx)}
            <form method="post" action="/logout">
              <button type="submit" class="nav-menu-item" role="menuitem">${icon('logout')}<span>${ctx.t('nav.logout')}</span></button>
            </form>
            ${others.length ? html`<form method="post" action="/logout">
              <input type="hidden" name="all" value="1" />
              <button type="submit" class="nav-menu-item" role="menuitem">${icon('logout')}<span>${ctx.t('accounts.logoutAll')}</span></button>
            </form>` : ''}
          </div>
        </div>
      </nav>
    </div>
  </header>
  <nav class="nav-bottom" aria-label="${ctx.t('nav.bottomLabel')}" up-nav>
    ${bottom.map((f) => flowLink(ctx, f, 'bottom'))}
  </nav>`;
}

export function layout(ctx: Ctx, p: Page): SafeHtml {
  const flash = ctx.takeFlash();
  const title = p.title ? `${p.title} · ${config.siteName}` : config.siteName;
  const theme = THEMES[config.theme];
  return html`<!doctype html>
<html lang="${ctx.locale}" data-theme="${config.theme}">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover, interactive-widget=resizes-content" />
  <meta name="description" content="${p.description ?? 'しずかな Fediverse のお家。'}" />
  <title>${title}</title>
  <link rel="icon"${/\.svg(\?|$)/i.test(config.siteLogo) ? html` type="image/svg+xml"` : ''} href="${config.siteLogo}" />
  <link rel="apple-touch-icon" href="/apple-touch-icon.png" />
  <link rel="manifest" href="/manifest.webmanifest" />
  <meta name="application-name" content="${config.siteName}" />
  <meta name="mobile-web-app-capable" content="yes" />
  <meta name="apple-mobile-web-app-capable" content="yes" />
  <meta name="apple-mobile-web-app-title" content="${config.siteName}" />
  <meta name="apple-mobile-web-app-status-bar-style" content="default" />
  <meta name="theme-color" content="${theme.color.light}" media="(prefers-color-scheme: light)" />
  <meta name="theme-color" content="${theme.color.dark}" media="(prefers-color-scheme: dark)" />
  <link rel="stylesheet" href="${assetUrl('/assets/vendor/unpoly/unpoly.min.css')}" />
  <link rel="stylesheet" href="${assetUrl('/assets/css/app.css')}" />
  <link rel="stylesheet" href="${assetUrl('/assets/css/tokens.css')}" />
  <link rel="stylesheet" href="${assetUrl('/assets/css/base.css')}" />
  <link rel="stylesheet" href="${assetUrl('/assets/css/primitives.css')}" />
  <link rel="stylesheet" href="${assetUrl('/assets/css/components.css')}" />
  <link rel="stylesheet" href="${assetUrl('/assets/css/extra.css')}" />
  ${theme.css ? html`<link rel="stylesheet" href="${assetUrl(theme.css)}" />` : ''}
  <script src="${assetUrl('/assets/vendor/unpoly/unpoly.min.js')}"></script>
  <script src="${assetUrl('/assets/js/app.js')}"></script>
  <script defer src="${assetUrl('/assets/js/pwa.js')}"></script>
  <script type="module" src="${assetUrl('/assets/js/media.js')}"></script>
  <script defer src="${assetUrl('/assets/vendor/alpine/cdn.min.js')}"></script>
</head>
<body>
  <div id="net-banner" class="net-banner" role="status" hidden>
    <span data-net="offline">${ctx.t('net.offline')}</span>
    <span data-net="server" hidden>${ctx.t('net.server')}</span>
    <button type="button" class="net-banner-retry">${ctx.t('net.retry')}</button>
  </div>
  ${p.me ? appNav(ctx, p.me) : ''}
  <main class="wrap stack" up-main data-me="${p.me?.id ?? null}">
    ${p.entrance ? entranceBar(ctx) : ''}
    <div id="flash-container" up-hungry>
      ${flash ? html`<p class="${flash.kind === 'error' ? 'error' : 'notice'}" role="status">${flash.text}</p>` : ''}
    </div>
    ${nudgeSlot(ctx, Boolean(p.me) && !p.entrance && !p.legal)}
    <!--email_off-->
    ${p.body}
    <!--/email_off-->
    ${p.legal ? legalFooter(ctx) : ''}
  </main>
</body>
</html>`;
}
