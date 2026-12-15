// SPDX-License-Identifier: AGPL-3.0-or-later
// gateway(Elixir)の /api/v1 を、サーバから呼ぶ。
//
// SPA の api.ts の `req` と同じ約束を、サーバ側の言葉で:
//   ・トークンはセッションから付ける。ブラウザには、トークンは一度も渡らない
//   ・認証つき(auth: true)で 401 なら、refresh-token で一度だけ取り直して、一度だけ再送
//     それでも 401 なら、セッションは戻せない(Unauthorized → /login へ)
//   ・auth: 'optional' は、入っていればトークンを付けるが、401 でも終わらせない(公開の読み)
//   ・2xx でなければ、サーバの `error` を持った GatewayError を投げる

import { config } from './config.ts';
import { getClient } from './client.ts';
import { destroySession, dropActive, dropAll, dropSeat, replaceToken, setMe, type Seat } from './session.ts';
import { Unauthorized, NotFound, type Ctx } from './http.ts';
import type { Account, Page, TokenSet } from './types.ts';

export class GatewayError extends Error {
  status: number;
  details?: Record<string, string[]>;
  constructor(message: string, status: number, details?: Record<string, string[]>) {
    super(message);
    this.status = status;
    this.details = details;
  }
}

// 利用者の IP を、gateway に伝える。gateway の回数制限(メールを送る口、ログインなど)は
// `CF-Connecting-IP` を見て数える。伝えないと、web-next のコンテナ一つの IP に見えて、
// 利用者みんなで一つの上限を分け合うことになる(メールは 1 時間に 12 通まで、など)。
// Cloudflare の外から直接来た要求(dev・mock)には、このヘッダーは無い ── そのときは何も足さない。
//
// `User-Agent` も、利用者のブラウザのものを伝える。伝えないと、この郵便局の fetch の "node" が、
// 「入っている端末」の一覧にそのまま並んで、どれがどの端末か分からなくなる。
export function clientHeaders(ctx: Pick<Ctx, 'req'>): Record<string, string> {
  const first = (v: string | string[] | undefined) => (Array.isArray(v) ? v[0] : v)?.trim();
  const ip = first(ctx.req.headers['cf-connecting-ip']);
  const ua = first(ctx.req.headers['user-agent']);
  return { ...(ip ? { 'cf-connecting-ip': ip } : {}), ...(ua ? { 'user-agent': ua.slice(0, 512) } : {}) };
}

type Init = {
  auth?: boolean | 'optional';
  json?: unknown;
  form?: FormData;
  query?: Record<string, string | string[] | undefined>;
  notFound?: boolean; // 404 を NotFound にする(頁の 404 にしたいとき)
  accept?: string; // 既定は application/json。流れ(text/event-stream)を読むときだけ変える
  signal?: AbortSignal; // 待つのをやめるとき(流れを読みおえた・相手が去ったとき)
  background?: boolean; // だれも見ていない定期の取得。「後ろに回してよい」と名乗る(gateway の待機列が、人を先に通す)
  cookie?: string; // ブラウザの session cookie を添えるとき(アカウントを足すログイン。gateway が、いまの人の横に足す)
};

// 同時に飛んだ 401 が、それぞれ refresh を叩かないように、refresh token ごとに一本へ束ねる。
// refresh token は使うと rotate するので、並行に叩くと片方が負ける。
// (束ねる鍵はセッションではなく token そのもの ── マルチアカウントで、引きなおしのあいだに切り替わっても、
// 新しいトークンは持ち主の段に戻る。session.ts の replaceToken。)
const refreshing = new Map<string, Promise<TokenSet | null>>();

async function refresh(ctx: Ctx, old: TokenSet | undefined): Promise<TokenSet | null> {
  const s = ctx.session;
  if (!s || !old?.refresh_token) return null;
  const key = old.refresh_token;
  const inflight = refreshing.get(key);
  if (inflight) return inflight;

  const p = (async () => {
    try {
      const client = await getClient();
      const res = await fetch(`${config.gateway}/oauth/token`, {
        method: 'POST',
        headers: { 'content-type': 'application/json', ...clientHeaders(ctx) },
        body: JSON.stringify({
          grant_type: 'refresh_token',
          refresh_token: key,
          client_id: client.client_id,
          client_secret: client.client_secret
        })
      });
      if (!res.ok) return null;
      const t = (await res.json()) as TokenSet;
      replaceToken(s, old, t);
      return t;
    } catch {
      return null;
    }
  })().finally(() => refreshing.delete(key));
  refreshing.set(key, p);
  return p;
}

export async function gw(ctx: Ctx, method: string, path: string, init: Init = {}): Promise<Response> {
  const auth = init.auth ?? true;

  let url = config.gateway + path;
  if (init.query) {
    const qs = new URLSearchParams();
    for (const [k, v] of Object.entries(init.query)) {
      if (v === undefined) continue;
      for (const one of Array.isArray(v) ? v : [v]) qs.append(k, one);
    }
    const s = qs.toString();
    if (s) url += (path.includes('?') ? '&' : '?') + s;
  }

  // 送りはじめたときの人のトークン。返事を待つあいだに別のタブで切り替わっても、引きなおし・再送・
  // 「切れた」の知らせは、この人のぶんだけ(replaceToken は入れ物を替えないので、引きなおしたあとも同じ)。
  const token = ctx.session?.token;
  const send = (anonymous = false) => {
    const headers: Record<string, string> = { accept: init.accept ?? 'application/json', ...clientHeaders(ctx) };
    if (init.background) headers['x-sukhi-purpose'] = 'background';
    if (init.cookie) headers.cookie = init.cookie;
    let body: BodyInit | undefined;
    if (init.json !== undefined) {
      headers['content-type'] = 'application/json';
      body = JSON.stringify(init.json);
    } else if (init.form) {
      body = init.form;
    }
    if (auth !== false && token && !anonymous) headers.authorization = `Bearer ${token.access_token}`;
    return fetch(url, { method, headers, body, signal: init.signal });
  };

  if (auth === true && !token) throw new Unauthorized();

  let res = await send();

  if (auth === true && res.status === 401) {
    if (await refresh(ctx, token)) res = await send();
    if (res.status === 401) throw new Unauthorized(token);
  }

  // 'optional' は、入っていれば見える範囲が広がる、というだけの読み。トークンが古くて 401 でも、
  // 取り直してだめなら、匿名で読み直す(公開のものまで読めなくならないように)。終わらせはしない。
  if (auth === 'optional' && res.status === 401 && token) {
    if (await refresh(ctx, token)) res = await send();
    if (res.status === 401) res = await send(true);
  }

  if (init.notFound && res.status === 404) throw new NotFound();
  if (!res.ok) {
    const err = (await res.json().catch(() => ({}))) as { error?: string; details?: Record<string, string[]> };
    throw new GatewayError(err.error ?? `gateway_${res.status}`, res.status, err.details);
  }
  return res;
}

export async function gwJson<T>(ctx: Ctx, method: string, path: string, init: Init = {}): Promise<T> {
  const res = await gw(ctx, method, path, init);
  if (res.status === 204) return null as T;
  return (await res.json()) as T;
}

// プロフィールと設定(update_credentials)を書いて、返ってきた「自分」を、書いた人の段にひかえ直す(ナビのアイコンも、これを読む)。
// 持ち主は、送る前のトークン ── 返事を待つあいだに別のタブで切り替わっても、いまの人に、前の人の「自分」を置かない。
export async function updateMe(ctx: Ctx, form: FormData): Promise<Account> {
  const owner = ctx.session?.token;
  const updated = await gwJson<Account>(ctx, 'PATCH', '/api/v1/accounts/update_credentials', { form });
  if (ctx.session) setMe(ctx.session, updated, owner);
  return updated;
}

// Link: <…max_id=N>; rel="next" から、次のページの印(max_id)を読む。
function nextMaxId(link: string | null): string | null {
  if (!link) return null;
  for (const part of link.split(',')) {
    const m = part.match(/<([^>]+)>;\s*rel="next"/);
    if (!m) continue;
    try {
      return new URL(m[1], config.gateway).searchParams.get('max_id');
    } catch {
      return null;
    }
  }
  return null;
}

export async function gwPage<T>(ctx: Ctx, path: string, init: Init = {}): Promise<Page<T>> {
  const res = await gw(ctx, 'GET', path, init);
  const items = (await res.json()) as T[];
  // 0 件なら、Link が次を匂わせていても、ここが終わり。
  return { items, nextMaxId: items.length === 0 ? null : nextMaxId(res.headers.get('link')) };
}

// gateway が session_token などの cookie を立てて返したとき、ブラウザへそのまま渡す。
// (/oauth/authorize は、ブラウザの cookie を読むため。同じ origin の前にこの郵便局が立っている。)
export function forwardCookies(ctx: Ctx, res: Response): void {
  for (const c of res.headers.getSetCookie()) ctx.cookies.push(c);
}

// ── cookie 専用の口 ───────────────────────────────────────────────
// gateway の /auth/state と /settings/*(ログインの要素・端末・あいことば)は、ブラウザが持っている
// `session_token` cookie だけを見る(bearer は第三者のアプリにも渡るので、ログインの要素には触らせない)。
// その cookie は、入るときに forwardCookies でブラウザへ渡したもの。ここでは、それを一本だけ取り出して
// 添える ── ほかの cookie(sukhi_sid など)は、gateway へは渡さない。
// /auth/state だけは、cookie が無くても bearer で読める(manageable: false が返る)ので、bearer も添える。
export function sessionCookie(ctx: Pick<Ctx, 'req'>): string | null {
  const m = /(?:^|;\s*)session_token=([^;\s]+)/.exec(ctx.req.headers.cookie ?? '');
  return m ? m[1] : null;
}

export type CookieReply<T = Record<string, unknown>> = { status: number; body: T & { error?: string }; setCookies: string[] };

// 2xx でなくても投げない ── 呼び元が、status と error のことばで頁を作る。届かなかったとき(TypeError)だけ投げる。
export async function gwCookie<T = Record<string, unknown>>(
  ctx: Ctx,
  method: 'GET' | 'POST',
  path: string,
  json?: unknown
): Promise<CookieReply<T>> {
  const headers: Record<string, string> = { accept: 'application/json', ...clientHeaders(ctx) };
  const cookie = sessionCookie(ctx);
  if (cookie) headers.cookie = `session_token=${cookie}`;
  const token = ctx.session?.token;
  if (token) headers.authorization = `Bearer ${token.access_token}`;
  // 変える呼び出しは、cookie の持ち主が、いま見せている人と同じときだけ送る。
  // アカウントを入れ替えて使うので、別のタブの切り替えで cookie の先頭が別の人になっていることがある
  // ── そのまま送ると、その人のログインの要素や合言葉を変えてしまう。
  // 頁が見ていた人(?as=)があれば、送る直前にも、いまの人と同じかを見なおす(確かめを待つあいだに、別のタブで切り替わることがある)。
  // 持ち主が読めないとき(届かない・名前が無い)は、送らない。cookie が無い(manageable: false)ときは、gateway がそのまま断る。
  const me = token ? ctx.session?.me : undefined;
  if (method === 'POST' && me) {
    const refuse = (error: string): CookieReply<T> => ({ status: 409, body: { error } as T & { error?: string }, setCookies: [] });
    const shown = ctx.url.searchParams.get('as');
    if (shown !== null && shown !== me.id) return refuse('account_mismatch');
    const owner = await callCookie<{ acct?: string; manageable?: boolean }>('GET', '/auth/state', { ...headers });
    if (owner.status !== 200 || (owner.body.manageable !== false && !owner.body.acct)) return refuse('account_unverified');
    if (owner.body.manageable !== false && owner.body.acct !== me.username) return refuse('account_mismatch');
    const liveId = ctx.session?.token ? ctx.session.me?.id : undefined;
    if (liveId !== me.id) return refuse('account_mismatch');
  }
  return callCookie<T>(method, path, headers, json);
}

// ── ブラウザの cookie だけで聞く口 ────────────────────────────────
// 同意の頁(/oauth/authorize)は、ブラウザが持っている session cookie を、あるだけ見て決める:
// 同名の session_token が二つ(古い host-only と、新しい Domain 付き)・複数アカウントの session_tokens。
// bearer は添えない ── この郵便局の札は、いまブラウザで入っている人とは別の人かもしれず、
// api は、添えられた bearer を「この呼び手」と読んでしまう。
// この返事で、もう Set-Cookie を積んであれば(加入の直後など)、それを足した形 ── ブラウザが次に送ってくるはずのもの。
// 積んだ名前は、要求に来ていたほうを置き換える(消す Set-Cookie なら、外す)。
export function browserSessions(ctx: Pick<Ctx, 'req'> & Partial<Pick<Ctx, 'cookies'>>): string {
  let pairs = (ctx.req.headers.cookie ?? '')
    .split(';')
    .map((p) => p.trim())
    .filter((p) => /^session_tokens?=/.test(p));
  for (const c of ctx.cookies ?? []) {
    const m = /^(session_tokens?)=([^;]*)/.exec(c);
    if (!m) continue;
    pairs = pairs.filter((p) => !p.startsWith(`${m[1]}=`));
    const cleared = !m[2] || /;\s*max-age=0\b/i.test(c) || /;\s*expires=thu, 01 jan 1970/i.test(c);
    if (!cleared) pairs.push(`${m[1]}=${m[2]}`);
  }
  return pairs.join('; ');
}

export async function gwBrowser<T = Record<string, unknown>>(
  ctx: Ctx,
  method: 'GET' | 'POST',
  path: string,
  json?: unknown
): Promise<CookieReply<T>> {
  const headers: Record<string, string> = { accept: 'application/json', ...clientHeaders(ctx) };
  const cookie = browserSessions(ctx);
  if (cookie) headers.cookie = cookie;
  return callCookie<T>(method, path, headers, json);
}

async function callCookie<T>(
  method: 'GET' | 'POST',
  path: string,
  headers: Record<string, string>,
  json?: unknown
): Promise<CookieReply<T>> {
  let body: string | undefined;
  if (json !== undefined) {
    headers['content-type'] = 'application/json';
    body = JSON.stringify(json);
  }
  const res = await fetch(config.gateway + path, { method, headers, body });
  const parsed = (await res.json().catch(() => ({}))) as CookieReply<T>['body'];
  return { status: res.status, body: parsed, setCookies: res.headers.getSetCookie() };
}

// gateway にトークンの失効を伝える(RFC 7009、ベストエフォート)。落ちても、出るのは止めない。
async function revokeToken(ctx: Ctx, token: TokenSet): Promise<void> {
  try {
    const client = await getClient();
    await fetch(`${config.gateway}/oauth/revoke`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', ...clientHeaders(ctx) },
      body: JSON.stringify({ token: token.access_token, client_id: client.client_id, client_secret: client.client_secret })
    });
  } catch {
    // そっとしておく。
  }
}

// 控えから外れたアカウント(同じ人で入りなおした・多すぎた)のトークンを返す。
export async function revokeSeats(ctx: Ctx, seats: Seat[]): Promise<void> {
  await Promise.all(seats.map((seat) => revokeToken(ctx, seat.token)));
}

// ブラウザの session cookie(gateway のもの)を、この郵便局のアカウントの並びに合わせる。
//   forget   このブラウザから出たアカウント。残っていると、次に入るとき「どのアカウントで?」に並んでしまう
//   primary  いま使っているアカウント。ログインと安全の設定(cookie 専用)は、cookie の先頭の人に効くので
// 返ってきた Set-Cookie を、そのままブラウザへ。合わせきれたら true ── 切り替えは、これを見て決める(accounts.ts)。
// 出るときは見ない(出るのは止めない)。
export async function alignBrowser(ctx: Ctx, opts: { forget?: string[]; primary?: string }): Promise<boolean> {
  try {
    let ok = true;
    if (opts.forget?.length) {
      const r = await gwBrowser(ctx, 'POST', '/auth/sessions/remove', { usernames: opts.forget });
      for (const c of r.setCookies) ctx.cookies.push(c);
      ok &&= r.status === 200;
    }
    if (opts.primary) {
      const r = await gwBrowser(ctx, 'POST', '/auth/sessions/primary', { username: opts.primary });
      for (const c of r.setCookies) ctx.cookies.push(c);
      ok &&= r.status === 200;
    }
    return ok;
  } catch {
    return false;
  }
}

// ログインが切れた人を外す(Unauthorized を受けたところ: http.ts と、公開の頁の maybeMe)。外すのは、切れたトークンの人だけ
// ── 待つあいだに別のタブで切り替わっていても、いまの人は巻きこまない。ブラウザの cookie も、残った人に合わせる。
export async function letGo(ctx: Ctx, e: Unauthorized): Promise<Seat | undefined> {
  const s = ctx.session;
  if (!s) return undefined;
  const gone = dropSeat(s, e.token ?? s.token);
  const forget = gone?.me ? [gone.me.username] : [];
  if (forget.length || s.me) await alignBrowser(ctx, { forget, primary: s.me?.username });
  return gone;
}

// この郵便局から、いまのアカウントを外す(出る・合言葉を変えたあと)。gateway にも失効を伝える。
// ほかのアカウントが残っていれば、その先頭がいまの人になり、札(sukhi_sid)は残る。`all` なら、ぜんぶ外して札も閉じる。
export async function endSession(ctx: Ctx, opts: { all?: boolean } = {}): Promise<void> {
  const s = ctx.session;
  if (s) {
    const gone = opts.all ? dropAll(s) : [dropActive(s)].filter((x): x is Seat => !!x);
    await revokeSeats(ctx, gone);
    const forget = gone.map((seat) => seat.me?.username).filter((u): u is string => !!u);
    await alignBrowser(ctx, { forget, primary: s.me?.username });
    if (s.token) return;
    destroySession(s.id);
  }
  ctx.setCookie('sukhi_sid', '', { maxAge: 0, httpOnly: true });
}
