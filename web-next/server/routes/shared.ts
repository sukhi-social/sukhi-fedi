// SPDX-License-Identifier: AGPL-3.0-or-later
// 道をまたいで使う、小さな助け。

import { html, type SafeHtml } from '../html.ts';
import { gwJson, GatewayError, letGo } from '../gateway.ts';
import { empty, NotFound, redirect, ok, Unauthorized, type Ctx, type Reply } from '../http.ts';
import { MAX_ACCOUNTS } from '../session.ts';
import type { Account, Status } from '../types.ts';
import { warmTranslation } from '../translate.ts';
import { MAX_ATTACHMENTS } from '../views/media.ts';
import { statusCard, theEnd } from '../views/status.ts';

// 入っている人。入っていなければ Unauthorized(→ /login へ)。
// fresh = 設定の頁を開くとき。別の端末で変えた値を、古いまま見せない(ctx.me の fresh)。
export async function needMe(ctx: Ctx, opts?: { fresh?: boolean }): Promise<Account> {
  const me = await ctx.me(opts);
  if (!me) throw new Unauthorized();
  return me;
}

// 頁ではなく、頁の裏から呼ばれる口(fetch・EventSource)。入っていない人を /login へ送らない
// ── fetch が追いかけて、ログインの頁を、頁の中に差してしまう。401 を返す。
export function quiet(handler: (ctx: Ctx) => Promise<Reply>) {
  return async (ctx: Ctx): Promise<Reply> => {
    if (!ctx.session?.token) return empty(401);
    try {
      return await handler(ctx);
    } catch (e) {
      if (e instanceof Unauthorized) return empty(401);
      if (e instanceof NotFound) return empty(404);
      if (e instanceof GatewayError) return empty(e.status >= 500 ? 502 : e.status);
      throw e;
    }
  };
}

// 公開の頁のための「入っていれば、入っている人」。トークンが古くて戻せなかったら、静かに「入っていない人」。
// マルチアカウント: いまの人が切れていたら外し、控えの次の人で、もう一度(その人も切れていれば、また次へ)。
export async function maybeMe(ctx: Ctx): Promise<Account | null> {
  for (let i = 0; i <= MAX_ACCOUNTS; i++) {
    try {
      return await ctx.me();
    } catch (e) {
      if (!(e instanceof Unauthorized)) throw e;
      if (!ctx.session) return null;
      await letGo(ctx, e);
      if (!ctx.session.token) return null;
    }
  }
  return null;
}

// 返信先の acct を、id から引く。同じ人を何度も引かないよう、手元にしばらく覚えておく。
const acctCache = new Map<string, { acct: string; at: number }>();
const ACCT_TTL = 10 * 60_000;
const ACCT_MAX = 500;

export async function replyAcctsFor(ctx: Ctx, statuses: Status[]): Promise<Map<string, string>> {
  // 投稿の札を組む前の支度のついでに、「この場所に訳し役がいるか」も(60 秒に一度)確かめておく。
  if (ctx.session?.token) await warmTranslation(ctx);
  const out = new Map<string, string>();
  const need = new Set<string>();
  const now = Date.now();
  for (const s of statuses) {
    const inner = s.reblog ?? s;
    const id = inner.in_reply_to_account_id;
    if (!inner.in_reply_to_id || !id) continue;
    const hit = acctCache.get(id);
    if (hit && now - hit.at < ACCT_TTL) out.set(id, hit.acct);
    else need.add(id);
  }
  // 一頁に何人も並んでも、引くのは多くて十人まで。残りは、名前なしの「返信」。
  await Promise.all(
    [...need].slice(0, 10).map(async (id) => {
      try {
        const a = await gwJson<Account>(ctx, 'GET', `/api/v1/accounts/${encodeURIComponent(id)}`, { auth: false });
        if (acctCache.size >= ACCT_MAX) acctCache.delete(acctCache.keys().next().value!);
        acctCache.set(id, { acct: a.acct, at: now });
        out.set(id, a.acct);
      } catch {
        // 引けなかった人は、そのまま。
      }
    })
  );
  return out;
}

// 投稿の列。終わりの印か、「もっと読む」のどちらかが、かならず末尾に付く。
//   moreHref を渡すと、Unpoly が「あとに足す」道(#items:after と #more の差し替え)になる。
export async function statusList(
  ctx: Ctx,
  items: Status[],
  o: { me: Account | null; idPrefix: string; moreHref: string | null; full?: boolean }
): Promise<SafeHtml> {
  const replyAccts = await replyAcctsFor(ctx, items);
  const more = o.moreHref
    ? html`<a class="load-more" href="${o.moreHref}" up-target="#${o.idPrefix}-items:after, #${o.idPrefix}-more" up-history="false" up-scroll="false" up-revalidate="false">${ctx.t('common.loadMore')}</a>`
    : items.length > 0
      ? theEnd(ctx)
      : '';
  return html`<div id="${o.idPrefix}-items">${items.map((s) => statusCard(ctx, s, { me: o.me, replyAccts, full: o.full }))}</div>
    <div id="${o.idPrefix}-more">${more}</div>`;
}

// 押した・消した、のあと。Unpoly なら押したところだけを返し、そうでなければ元の頁へ戻す。
export function backOr(ctx: Ctx, fragment: SafeHtml | null): Reply {
  if (ctx.isUp && fragment) return ok(fragment);
  const ref = ctx.req.headers.referer;
  if (ref) {
    try {
      const u = new URL(ref);
      if (u.host === ctx.req.headers.host) return redirect(u.pathname + u.search);
    } catch {
      // 戻り先が読めなければ、ホームへ。
    }
  }
  return redirect('/');
}

// gateway のエラーを、やさしいひとことに。
export function failText(ctx: Ctx, e: unknown): string {
  console.warn('[gateway]', e instanceof GatewayError ? `${e.status} ${e.message}` : e);
  if (e instanceof GatewayError) {
    if (e.status === 429) return ctx.t('compose.err.rateLimited');
    if (e.status === 413) return ctx.t('compose.err.tooLarge');
    if (e.status === 422) return ctx.t('compose.err.invalid');
    if (e.status === 502 || e.status === 503) return ctx.t('compose.err.busy');
  }
  if (e instanceof TypeError) return ctx.t('compose.err.network');
  return ctx.t('common.deliverFailedRetry');
}

// 書く欄(multipart)から、添えるファイルを取り出す。0 バイトは捨て、MAX_ATTACHMENTS 枚まで。
// alt は、ファイルと同じ順で並んで届く ── 0 バイトを捨てる前に組にする(捨てたあとだと、添字がずれる)。
export function attachedFiles(f: FormData): { file: File; alt: string }[] {
  const alts = f.getAll('alt').map((x) => String(x).trim());
  return f
    .getAll('files')
    .map((file, i) => ({ file, alt: alts[i] ?? '' }))
    .filter((x): x is { file: File; alt: string } => x.file instanceof File && x.file.size > 0)
    .slice(0, MAX_ATTACHMENTS);
}

// 取り出したファイルを、先に gateway へ(alt があれば description として添える)。id を、同じ順で返す。
export async function uploadAttached(ctx: Ctx, files: { file: File; alt: string }[]): Promise<string[]> {
  const ids: string[] = [];
  for (const { file, alt } of files) {
    const fd = new FormData();
    fd.set('file', file);
    if (alt) fd.set('description', alt);
    const m = await gwJson<{ id: string }>(ctx, 'POST', '/api/v1/media', { form: fd });
    ids.push(m.id);
  }
  return ids;
}

// JSON の本文(64KB まで)。読めなければ空。
export async function readJson(ctx: Ctx): Promise<Record<string, unknown>> {
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const c of ctx.req) {
    size += (c as Buffer).length;
    if (size > 64 * 1024) return {};
    chunks.push(c as Buffer);
  }
  try {
    const v = JSON.parse(Buffer.concat(chunks).toString('utf8'));
    return v && typeof v === 'object' && !Array.isArray(v) ? (v as Record<string, unknown>) : {};
  } catch {
    return {};
  }
}

export const json = (body: unknown, status = 200): Reply =>
  ok(JSON.stringify(body), status, { 'content-type': 'application/json; charset=utf-8' });
