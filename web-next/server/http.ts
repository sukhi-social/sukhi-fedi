// SPDX-License-Identifier: AGPL-3.0-or-later
// リクエスト一件ぶんの文脈(Ctx)と、ルーター、静的ファイル、gateway への通し道。
//
// 外の依存は持たない。Node の http と fetch と Web の Request(formData)だけ。

import { createServer, type IncomingMessage, type ServerResponse } from 'node:http';
import { createReadStream } from 'node:fs';
import { readFile, stat } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { Readable } from 'node:stream';
import { extname } from 'node:path';
import { config } from './config.ts';
import { themedManifest } from './theme.ts';
import { assetUrl, locate, locateIn } from './assets.ts';
import { detectLocale, makeT, type Locale, type T } from './i18n.ts';
import { validTz } from './time.ts';
import { createSession, getSession, saveSession, setMe, settle, type Session } from './session.ts';
import type { Account, TokenSet } from './types.ts';
import { SafeHtml } from './html.ts';

// ── 返事 ─────────────────────────────────────────────────────────
export type Reply = {
  status: number;
  headers: Record<string, string>;
  body: string | Buffer;
  // 流しつづける返事(SSE)。あれば、`body` は空で、長さは決まらない。
  // `write` で書き、相手が切ったら `gone` が鳴る ── そこで手を止めて、握っているものを放す。
  // この手が返ったら、返事はそこで閉じる。
  stream?: (write: (chunk: string) => void, gone: AbortSignal) => Promise<void>;
};

export function ok(body: SafeHtml | string, status = 200, headers: Record<string, string> = {}): Reply {
  return {
    status,
    headers: { 'content-type': 'text/html; charset=utf-8', ...headers },
    body: String(body)
  };
}

// ── 見ていたアカウント ──────────────────────────────────────────
// アカウントを入れ替えて使うので、開いたままの頁の形(<form>)が、別の人のときに送られることがある
// (別のタブで切り替えた)。ログインと安全のように、変えるのが「その人」でなければならない形は、
// 行き先に ?as=<見ていた人の id> を付ける。いまの人と違えば、送らずに戻す(下の dispatch で一か所)。
export function asQuery(me: { id: string }): string {
  return `?as=${encodeURIComponent(me.id)}`;
}

// いまの人の id。入っていない・読めないときは ''(どの ?as= とも合わない)。
async function nowShown(ctx: Ctx): Promise<string> {
  if (!ctx.session?.token) return '';
  return (await ctx.me().catch(() => null))?.id ?? '';
}

function shownElsewhere(ctx: Ctx): Reply {
  const message = ctx.t('accounts.changedElsewhere');
  if (/json/.test(ctx.req.headers['content-type'] ?? '')) {
    return { status: 409, headers: { 'content-type': 'application/json; charset=utf-8' }, body: JSON.stringify({ error: 'account_changed', message }) };
  }
  ctx.flash('error', message);
  // その設定の頁へ(/settings/security/totp/setup → /settings/security)。
  return redirect(/^\/settings\/[a-z]+/.exec(ctx.url.pathname)?.[0] ?? '/settings');
}

export function redirect(to: string, status = 303): Reply {
  return { status, headers: { location: to }, body: '' };
}

export function empty(status = 204): Reply {
  return { status, headers: {}, body: '' };
}

// ── 文脈 ─────────────────────────────────────────────────────────
export type Ctx = {
  req: IncomingMessage;
  url: URL;
  method: string;
  params: Record<string, string>;
  locale: Locale;
  // 閲覧者の tz(ブラウザが cookie sukhi_tz に置いたもの)。無ければ undefined で、言語の既定にもどる。
  tz?: string;
  t: T;
  // Unpoly からの要求か。一部の頁だけ(断片)を返してよいかの目安。
  isUp: boolean;
  // Unpoly が要求してきたターゲット(X-Up-Target)。
  upTarget?: string;
  // Unpoly のレイヤーモード(root, modal, drawer など)。
  upMode?: string;
  session: Session | undefined;
  // 返事に添える Set-Cookie。
  cookies: string[];
  // セッションを(なければ作って)返す。ログインや flash のように、状態を置く道で使う。
  sess(): Session;
  // 入っている人。トークンがなければ null。取れたらセッションにひかえる。
  me(opts?: { fresh?: boolean }): Promise<Account | null>;
  form(): Promise<FormData>;
  flash(kind: 'notice' | 'error', text: string): void;
  takeFlash(): Session['flash'];
  setCookie(name: string, value: string, opts?: { maxAge?: number; httpOnly?: boolean }): void;
};

const YEAR = 60 * 60 * 24 * 365;

export function parseCookies(header: string | undefined): Record<string, string> {
  const out: Record<string, string> = {};
  for (const part of (header ?? '').split(';')) {
    const i = part.indexOf('=');
    if (i < 0) continue;
    out[part.slice(0, i).trim()] = decodeURIComponent(part.slice(i + 1).trim());
  }
  return out;
}

// `token` は、切れたトークン(gw が送ったもの)。外すのは、その人だけ(gateway.ts の letGo)。
export class Unauthorized extends Error {
  readonly token?: TokenSet;
  constructor(token?: TokenSet) {
    super('unauthorized');
    this.token = token;
  }
}

export class NotFound extends Error {
  constructor() {
    super('not_found');
  }
}

async function makeCtx(req: IncomingMessage, params: Record<string, string>): Promise<Ctx> {
  const url = new URL(req.url ?? '/', config.publicOrigin);
  const cookies = parseCookies(req.headers.cookie);
  let session = getSession(cookies.sukhi_sid);
  const locale = detectLocale(cookies.sukhi_locale, session?.me?.source?.language, req.headers['accept-language']);
  const out: string[] = [];

  // dev のときだけ(SUKHI_DEV_TOKEN)。入った状態から始める。mock の gateway で、画面を見るため。
  if (config.devToken && !session?.token) {
    session ??= createSession();
    session.token = { access_token: config.devToken, scope: config.scopes, created_at: 0 };
    saveSession(session);
    out.push(`sukhi_sid=${encodeURIComponent(session.id)}; Path=/; Max-Age=${YEAR}; SameSite=Lax; HttpOnly`);
  }

  const ctx: Ctx = {
    req,
    url,
    method: req.method ?? 'GET',
    params,
    locale,
    tz: validTz(cookies.sukhi_tz),
    t: makeT(locale),
    isUp: 'x-up-version' in req.headers,
    upTarget: typeof req.headers['x-up-target'] === 'string' ? req.headers['x-up-target'] : undefined,
    upMode: typeof req.headers['x-up-mode'] === 'string' ? req.headers['x-up-mode'] : undefined,
    session,
    cookies: out,
    sess() {
      if (!ctx.session) {
        ctx.session = createSession();
        ctx.setCookie('sukhi_sid', ctx.session.id, { httpOnly: true });
      }
      return ctx.session;
    },
    // 手元の「自分」は、設定の変わりうるもの(翻訳・ことば・タイムラインの既定…)を含む。別の端末・別のタブ
    // (= 別の session)で変えたものが届くよう、meTtlMs を過ぎたら gateway に引きなおす。fresh は、設定の頁を
    // 開くとき ── 古い値を見せて、その上に保存させない。引きなおせなかったとき(gateway が一瞬いない)は、
    // 古いひかえのまま続ける。トークンが古いときだけ、Unauthorized。
    async me(opts) {
      const s = ctx.session;
      if (!s?.token) return null;
      const young = s.meAt !== undefined && Date.now() - s.meAt < config.meTtlMs;
      if (s.me && young && !opts?.fresh) return s.me;
      const { gwJson } = await import('./gateway.ts');
      const token = s.token;
      try {
        const me = await gwJson<Account>(ctx, 'GET', '/api/v1/accounts/verify_credentials');
        setMe(s, me, token);
        // 入りなおしたときに「自分」が読めなかったら、控えに同じ人が残っている(auth.ts の settle が見分けられなかった)。
        // 読めたいま、片づける。
        if (s.token === token && s.others?.some((o) => o.me?.id === me.id)) {
          const { revokeSeats } = await import('./gateway.ts');
          await revokeSeats(ctx, settle(s));
        }
      } catch (e) {
        if (e instanceof Unauthorized || !s.me) throw e;
        // 古いひかえのまま。次の機会にまた試す。
      }
      return s.me ?? null;
    },
    async form() {
      const type = req.headers['content-type'] ?? '';
      const web = new Request('http://localhost/', {
        method: 'POST',
        headers: { 'content-type': type },
        body: Readable.toWeb(req) as ReadableStream,
        // @ts-expect-error Node の fetch が要求する(stream を body にするとき)
        duplex: 'half'
      });
      return web.formData();
    },
    flash(kind, text) {
      const s = ctx.sess();
      s.flash = { kind, text };
      saveSession(s);
    },
    takeFlash() {
      const s = ctx.session;
      if (!s?.flash) return undefined;
      const f = s.flash;
      s.flash = undefined;
      saveSession(s);
      return f;
    },
    setCookie(name, value, opts = {}) {
      const parts = [
        `${name}=${encodeURIComponent(value)}`,
        'Path=/',
        `Max-Age=${opts.maxAge ?? YEAR}`,
        'SameSite=Lax'
      ];
      if (opts.httpOnly) parts.push('HttpOnly');
      if (config.secureCookie) parts.push('Secure');
      out.push(parts.join('; '));
    }
  };
  return ctx;
}

// ── ルーター ─────────────────────────────────────────────────────
type Handler = (ctx: Ctx) => Promise<Reply> | Reply;
type Route = { method: string; pattern: string; re: RegExp; keys: string[]; handler: Handler };

const routes: Route[] = [];

export function route(method: 'GET' | 'POST', pattern: string, handler: Handler): void {
  const keys: string[] = [];
  const src = pattern.replace(/[.+*?^${}()|[\]\\]/g, '\\$&').replace(/:([a-z_]+)/gi, (_m, k) => {
    keys.push(k);
    return '([^/]+)';
  });
  routes.push({ method, pattern, re: new RegExp(`^${src}/?$`), keys, handler });
}

// ── gateway への申告書 ───────────────────────────────────────────
// gateway が前に立つとき、読みに来る。/.sukhi/web.json(ドット始まりなので、外からは取れない)。
// 受ける道は、ここの route() と静的ファイルの置き場から作る ── 二つ目の一覧は持たない。
export type WebManifest = {
  name: string;
  claims: { methods?: string[]; path: string }[];
  cookies: string[];
};

export function webManifest(): WebManifest {
  const seen = new Set<string>();
  const claims: WebManifest['claims'] = [];
  const add = (method: string | undefined, path: string) => {
    const key = `${method ?? 'GET'} ${path}`;
    if (seen.has(key)) return;
    seen.add(key);
    claims.push(method ? { methods: method === 'GET' ? ['GET', 'HEAD'] : [method], path } : { path });
  };
  for (const r of routes) add(r.method, r.pattern);
  for (const p of ROOT_FILES) add(undefined, p);
  for (const p of Object.keys(ROOT_ALIAS)) add(undefined, p);
  for (const prefix of ['/assets/', '/twemoji/', '/brand/']) add(undefined, `${prefix}*`);
  return { name: 'web-next', claims, cookies: ['sukhi_sid'] };
}

// ── 静的ファイル ─────────────────────────────────────────────────
const MIME: Record<string, string> = {
  '.css': 'text/css; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.json': 'application/json',
  '.webmanifest': 'application/manifest+json',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.woff2': 'font/woff2',
  '.woff': 'font/woff',
  '.map': 'application/json'
};

// ルート直下に置く、ブラウザが決め打ちで取りに来るもの。
const ROOT_FILES = new Set([
  '/favicon.png',
  '/icon-192.png',
  '/icon-maskable-512.png',
  '/apple-touch-icon.png',
  '/icon-512.png',
  '/avatar-default.svg',
  '/manifest.webmanifest'
]);

// service worker は、拡張子のない道で配る。Cloudflare は、.js の静的ファイルに max-age を足す ──
// 更新が、最長 4 時間おくれる。scope は / のまま(道が / 直下にあるので)。
const ROOT_ALIAS: Record<string, string> = { '/sw': 'sw.js' };

// manifest は、紙の色だけテーマ(SITE_THEME)に合わせて返す。ほかは、public/ のファイルのまま。
async function serveManifest(req: IncomingMessage, res: ServerResponse): Promise<boolean> {
  const at = locateIn(config.publicDir, 'manifest.webmanifest', false);
  const raw = at ? await readFile(at.full, 'utf8').catch(() => null) : null;
  if (raw === null) return false;
  const body = themedManifest(raw, config.theme);
  const etag = `W/"${createHash('sha256').update(body).digest('hex').slice(0, 16)}"`;
  const headers = {
    'content-type': MIME['.webmanifest'],
    'content-length': String(Buffer.byteLength(body)),
    etag,
    'cache-control': 'no-cache'
  };
  if (req.headers['if-none-match'] === etag) {
    res.writeHead(304, headers);
    res.end();
    return true;
  }
  res.writeHead(200, headers);
  res.end(req.method === 'HEAD' ? undefined : body);
  return true;
}

function isCurrentVersion(pathname: string, url: string): boolean {
  const v = new URLSearchParams(url.slice(url.indexOf('?') + 1)).get('v');
  return !!v && url.includes('?') && assetUrl(pathname) === `${pathname}?v=${v}`;
}

async function serveStatic(req: IncomingMessage, res: ServerResponse, pathname: string): Promise<boolean> {
  if (pathname === '/manifest.webmanifest') return serveManifest(req, res);
  const at = ROOT_FILES.has(pathname)
    ? locateIn(config.publicDir, pathname.slice(1), false)
    : ROOT_ALIAS[pathname]
      ? locateIn(config.publicDir, ROOT_ALIAS[pathname], false)
      : locate(pathname);
  if (!at) return false;
  const { full } = at;
  // ?v=<中身のハッシュ>(assetUrl が付ける)つきの URL は、中身が変われば URL が変わる。いつまでも使ってよい。
  // 付いていない URL と、ハッシュが手元の中身と合わない URL は、毎回確かめる(no-cache)。
  // 入れ替えの途中で、新しい ?v= が古いサーバーに届くことがある。古い中身を、その URL で持たせない。
  const immutable = at.immutable || (pathname.startsWith('/assets/') && isCurrentVersion(pathname, req.url ?? ''));
  const st = await stat(full).catch(() => null);
  if (!st?.isFile()) return false;

  const etag = `W/"${st.size.toString(16)}-${Math.floor(st.mtimeMs).toString(16)}"`;
  const headers: Record<string, string> = {
    'content-type': MIME[extname(full)] ?? 'application/octet-stream',
    'content-length': String(st.size),
    etag,
    'cache-control': immutable ? 'public, max-age=31536000, immutable' : 'no-cache'
  };
  if (req.headers['if-none-match'] === etag) {
    res.writeHead(304, headers);
    res.end();
    return true;
  }
  res.writeHead(200, headers);
  if (req.method === 'HEAD') res.end();
  else createReadStream(full).pipe(res);
  return true;
}

// ── gateway への通し道 ───────────────────────────────────────────
// gateway が自分で持っている入り口(OAuth、法的ページ、メディア、連合)は、そのまま通す。
// ここを通さないと、ブラウザは gateway に届かない(同じ origin の前に、この郵便局が立つため)。
const PROXY_PREFIXES = [
  '/oauth/',
  '/admin/',
  '/api/',
  '/.well-known/',
  '/nodeinfo',
  '/terms',
  '/privacy',
  '/static/',
  '/uploads/',
  '/proxy/',
  '/users/',
  '/inbox'
];

const HOP = new Set([
  'connection',
  'keep-alive',
  'transfer-encoding',
  'upgrade',
  'host',
  'content-length',
  'content-encoding'
]);

// /oauth/ のうち、頁(同意・アカウントの選択)は、この郵便局が描く。決めるのは gateway の api(routes/oauth.ts)。
// 通すのは、コードをトークンに替える口(/oauth/token)と、取り消す口(/oauth/revoke)など、頁でないほう。
const OWN_PAGES = new Set(['/oauth/authorize']);

function isProxied(pathname: string): boolean {
  if (OWN_PAGES.has(pathname)) return false;
  return PROXY_PREFIXES.some((p) => pathname === p.replace(/\/$/, '') || pathname.startsWith(p));
}

async function proxy(req: IncomingMessage, res: ServerResponse): Promise<void> {
  const headers = new Headers();
  for (const [k, v] of Object.entries(req.headers)) {
    if (HOP.has(k) || v === undefined) continue;
    headers.set(k, Array.isArray(v) ? v.join(', ') : v);
  }
  const host = req.headers.host ?? new URL(config.publicOrigin).host;
  headers.set('x-forwarded-host', host);
  headers.set('x-forwarded-proto', new URL(config.publicOrigin).protocol.replace(':', ''));

  const hasBody = req.method !== 'GET' && req.method !== 'HEAD';
  let upstream: Response;
  try {
    upstream = await fetch(config.gateway + (req.url ?? '/'), {
      method: req.method,
      headers,
      body: hasBody ? (Readable.toWeb(req) as ReadableStream) : undefined,
      // @ts-expect-error duplex は Node の fetch の拡張
      duplex: hasBody ? 'half' : undefined,
      redirect: 'manual'
    });
  } catch {
    res.writeHead(502, { 'content-type': 'text/plain; charset=utf-8' });
    res.end('gateway に届きませんでした。');
    return;
  }

  const out: Record<string, string | string[]> = {};
  upstream.headers.forEach((v, k) => {
    if (HOP.has(k) || k === 'set-cookie') return;
    out[k] = v;
  });
  const cookies = upstream.headers.getSetCookie();
  if (cookies.length) out['set-cookie'] = cookies;
  // gateway の origin を指す戻り先は、この郵便局の origin に直す。
  const loc = upstream.headers.get('location');
  if (loc?.startsWith(config.gateway)) out.location = config.publicOrigin + loc.slice(config.gateway.length);

  res.writeHead(upstream.status, out);
  if (upstream.body && req.method !== 'HEAD') Readable.fromWeb(upstream.body as never).pipe(res);
  else res.end();
}

// ── 本体 ─────────────────────────────────────────────────────────
// POST は、同じ origin からだけ受ける。SameSite=Lax の cookie に加えての、二重の戸締まり。
function sameOrigin(req: IncomingMessage): boolean {
  const origin = req.headers.origin;
  if (origin) {
    try {
      return new URL(origin).host === req.headers.host;
    } catch {
      return false;
    }
  }
  const site = req.headers['sec-fetch-site'];
  return site === undefined || site === 'same-origin' || site === 'none';
}

type ErrorPage = (ctx: Ctx, status: number) => Reply;
let errorPage: ErrorPage = (_c, status) => ok(String(status), status);
export function setErrorPage(fn: ErrorPage): void {
  errorPage = fn;
}

export function serve(port: number): ReturnType<typeof createServer> {
  const server = createServer(async (req, res) => {
    const started = Date.now();
    const { pathname } = new URL(req.url ?? '/', 'http://localhost');
    let status = 500;

    try {
      if (pathname === '/.sukhi/web.json' && (req.method === 'GET' || req.method === 'HEAD')) {
        res.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' });
        res.end(req.method === 'HEAD' ? undefined : JSON.stringify(webManifest()));
        status = 200;
        return;
      }

      if ((req.method === 'GET' || req.method === 'HEAD') && (await serveStatic(req, res, pathname))) {
        status = res.statusCode;
        return;
      }

      if (isProxied(pathname)) {
        await proxy(req, res);
        status = res.statusCode;
        return;
      }

      let matched: { route: Route; params: Record<string, string> } | undefined;
      let pathKnown = false;
      for (const r of routes) {
        const m = r.re.exec(pathname);
        if (!m) continue;
        pathKnown = true;
        if (r.method !== (req.method === 'HEAD' ? 'GET' : req.method)) continue;
        const params: Record<string, string> = {};
        r.keys.forEach((k, i) => (params[k] = decodeURIComponent(m[i + 1])));
        matched = { route: r, params };
        break;
      }

      const ctx = await makeCtx(req, matched?.params ?? {});
      let reply: Reply;

      if (!matched) {
        reply = errorPage(ctx, pathKnown ? 405 : 404);
      } else if (req.method === 'POST' && !sameOrigin(req)) {
        reply = errorPage(ctx, 403);
      } else if (req.method === 'POST' && ctx.url.searchParams.has('as') && (await nowShown(ctx)) !== ctx.url.searchParams.get('as')) {
        reply = shownElsewhere(ctx);
      } else {
        try {
          reply = await matched.route.handler(ctx);
        } catch (e) {
          if (e instanceof Unauthorized) {
            // いまのアカウントのログインが切れた。外して、ほかのアカウントが残っていれば、その人でおうちへ
            // (切れた人は、ひとこと添えて知らせる。もう一度使うなら「アカウントを追加」から)。
            const s = ctx.session;
            const { letGo } = await import('./gateway.ts');
            const gone = await letGo(ctx, e);
            if (s?.token) {
              if (gone?.me) ctx.flash('notice', ctx.t('accounts.expired', { acct: gone.me.acct }));
              reply = redirect('/');
            } else {
              reply = redirect('/login?again=true');
            }
          } else if (e instanceof NotFound) {
            reply = errorPage(ctx, 404);
          } else {
            console.error(`[error] ${req.method} ${pathname}`, e);
            reply = errorPage(ctx, 502);
          }
        }
      }

      status = reply.status;
      const headers: Record<string, string | string[]> = { ...reply.headers, vary: 'X-Up-Version, Cookie' };
      if (ctx.cookies.length) headers['set-cookie'] = ctx.cookies;
      // この返事を作り終えたときの、いまの人(入っていなければ空)。頁の断片(「もっと読む」など)にも付くので、
      // 返事のあいだにログインが切れて控えの人に替わったことを、pwa.js が <main> の無い返事でも気づける。
      // 「自分」をまだ読めていないあいだは付けない(分からないものを、替わったと言わない)。
      const holder = ctx.session;
      if (holder && (!holder.token || holder.me)) headers['x-sukhi-me'] = holder.me?.id ?? '';
      if (reply.stream) {
        // 流す返事は、長さを持たない。HEAD には、はじめから「もう居ない」と伝えて、すぐ手を放させる。
        if (!headers['cache-control']) headers['cache-control'] = 'no-store';
        res.writeHead(reply.status, headers);
        res.flushHeaders();
        const gone = new AbortController();
        if (req.method === 'HEAD') gone.abort();
        res.on('close', () => gone.abort());
        try {
          await reply.stream((chunk) => void (gone.signal.aborted || res.write(chunk)), gone.signal);
        } catch (e) {
          console.error(`[error] ${req.method} ${pathname} (stream)`, e);
        }
        res.end();
        return;
      }
      headers['content-length'] = String(Buffer.byteLength(reply.body));
      if (reply.body && !headers['cache-control']) headers['cache-control'] = 'no-store';
      res.writeHead(reply.status, headers);
      res.end(req.method === 'HEAD' ? undefined : reply.body);
    } catch (e) {
      console.error('[fatal]', e);
      if (!res.headersSent) res.writeHead(500, { 'content-type': 'text/plain; charset=utf-8' });
      res.end('error');
    } finally {
      if (process.env.QUIET !== '1') console.log(`${req.method} ${pathname} ${status} ${Date.now() - started}ms`);
    }
  });
  server.listen(port);
  return server;
}
