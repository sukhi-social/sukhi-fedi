// SPDX-License-Identifier: AGPL-3.0-or-later
// 殻(sukhi の Android アプリ)との受け渡し。殻は gateway のトークンを見ない。
//
//   GET  /_app/login?challenge&state   殻が外のブラウザで開く。入っていなければ /login を通ってから戻る
//   GET  /_app/login/confirm           「この端末の殻に入ります」の確認
//   POST /_app/login/confirm           押すと、一回きりの code を作って殻へ(social.sukhi.shell://callback)
//   POST /_app/token {code, verifier}  殻が自分の HTTP で呼ぶ。トークンを新しいセッションへ「移し」、sid を返す
//   GET  /_app/manifest.json           殻の更新ロビーが読む「いまの版」(data/app-release.json をそのまま)
//   GET  /_app/releases/:version.bin   その版の中身(data/app-releases/<version>.bin)
//
// 契約は blitz の apps/browser/dev/CONTRACT.md。code は 60 秒・一回きり・challenge に結ばれる。

import { createHash, randomBytes, timingSafeEqual } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { config } from '../config.ts';
import { html } from '../html.ts';
import { ok, redirect, route, type Ctx, type Reply } from '../http.ts';
import { createSession, saveSession, type Session } from '../session.ts';
import { layout } from '../views/layout.ts';

const SCHEME = 'social.sukhi.shell://callback';
const CODE_TTL_MS = 60_000;
const B64URL = /^[A-Za-z0-9_-]+$/;

type Code = { challenge: string; sessionId: string; exp: number };
const codes = new Map<string, Code>();

// 失敗が続く相手を止める(殻の前に立つ anubis とは別の、手元の戸締まり)。
let failures: number[] = [];
function tooMany(): boolean {
  const now = Date.now();
  failures = failures.filter((t) => now - t < 60_000);
  return failures.length >= 20;
}

function sweep(): void {
  const now = Date.now();
  for (const [k, v] of codes) if (v.exp < now) codes.delete(k);
}

function json(status: number, body: unknown): Reply {
  return {
    status,
    headers: { 'content-type': 'application/json', 'cache-control': 'no-store' },
    body: JSON.stringify(body)
  };
}

route('GET', '/_app/login', (ctx) => {
  const challenge = ctx.url.searchParams.get('challenge') ?? '';
  const state = ctx.url.searchParams.get('state') ?? '';
  // SHA-256 を base64url にすると 43 文字。state は殻の乱数。
  if (challenge.length !== 43 || !B64URL.test(challenge) || !state || state.length > 128 || !B64URL.test(state)) {
    return json(400, { error: 'bad_request' });
  }
  const s = ctx.sess();
  s.handoff = { challenge, state, nonce: randomBytes(18).toString('base64url'), at: Date.now() };
  saveSession(s);
  return redirect(s.token ? '/_app/login/confirm' : '/login');
});

function confirmPage(ctx: Ctx, s: Session, name: string): Reply {
  return ok(
    layout(ctx, {
      title: 'アプリでログイン',
      entrance: true,
      body: html`<section class="hero">
          <h1>アプリでログイン</h1>
          <p class="tagline">この端末の sukhi アプリに、<strong>${name}</strong> として入ります。</p>
        </section>
        <form method="post" action="/_app/login/confirm" up-submit="false">
          <input type="hidden" name="nonce" value="${s.handoff!.nonce}" />
          <button class="btn primary" type="submit">アプリに入る</button>
        </form>
        <p class="prose-small">
          アプリを開いた覚えがなければ、押さずに閉じてください。入ると、このブラウザではログアウトされます。
        </p>`
    })
  );
}

route('GET', '/_app/login/confirm', async (ctx) => {
  const s = ctx.session;
  if (!s?.handoff || Date.now() - s.handoff.at > 10 * 60_000) return redirect('/login');
  const me = await ctx.me().catch(() => null);
  if (!s.token || !me) return redirect('/login');
  return confirmPage(ctx, s, me.display_name || me.acct);
});

route('POST', '/_app/login/confirm', async (ctx) => {
  const s = ctx.session;
  const h = s?.handoff;
  if (!s || !h || !s.token || Date.now() - h.at > 10 * 60_000) return redirect('/login');
  const form = await ctx.form();
  if (form.get('nonce') !== h.nonce) return json(403, { error: 'bad_nonce' });
  s.handoff = undefined; // 一度きり
  saveSession(s);
  sweep();
  const code = randomBytes(32).toString('base64url');
  codes.set(code, { challenge: h.challenge, sessionId: s.id, exp: Date.now() + CODE_TTL_MS });
  return redirect(`${SCHEME}?code=${code}&state=${encodeURIComponent(h.state)}`, 302);
});

function sha256b64url(text: string): string {
  return createHash('sha256').update(text).digest('base64url');
}

route('POST', '/_app/token', async (ctx) => {
  if (tooMany()) return json(429, { error: 'slow_down' });
  let body: { code?: unknown; verifier?: unknown } = {};
  try {
    const chunks: Buffer[] = [];
    let size = 0;
    for await (const c of ctx.req) {
      size += (c as Buffer).length;
      if (size > 4096) return json(400, { error: 'invalid_request' });
      chunks.push(c as Buffer);
    }
    body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
  } catch {
    return json(400, { error: 'invalid_request' });
  }
  const code = typeof body.code === 'string' ? body.code : '';
  const verifier = typeof body.verifier === 'string' ? body.verifier : '';
  const row = codes.get(code);
  codes.delete(code); // 一回きり。verifier が違っても使い切る。
  const fail = () => {
    failures.push(Date.now());
    return json(400, { error: 'invalid_grant' });
  };
  if (!row || row.exp < Date.now()) return fail();
  const a = Buffer.from(sha256b64url(verifier));
  const b = Buffer.from(row.challenge);
  if (a.length !== b.length || !timingSafeEqual(a, b)) return fail();

  // トークンは、コピーでなく移す(refresh token は使うと入れ替わるため)。
  const { getSession } = await import('../session.ts');
  const old = getSession(row.sessionId);
  if (!old?.token) return fail();
  const fresh = createSession();
  fresh.token = old.token;
  fresh.me = old.me;
  fresh.meAt = old.meAt;
  saveSession(fresh);
  old.token = undefined;
  old.me = undefined;
  saveSession(old);
  return json(200, { sid: fresh.id });
});

route('GET', '/_app/manifest.json', () => {
  try {
    const rel = JSON.parse(readFileSync(`${config.dataDir}app-release.json`, 'utf8'));
    return { status: 200, headers: { 'content-type': 'application/json', 'cache-control': 'no-cache' }, body: JSON.stringify(rel) };
  } catch {
    return json(404, { error: 'no_release' });
  }
});

route('GET', '/_app/releases/:file', (ctx) => {
  const name = ctx.params.file ?? '';
  if (!/^[A-Za-z0-9._-]+\.bin$/.test(name) || name.includes('..')) return json(404, { error: 'not_found' });
  try {
    const bytes = readFileSync(`${config.dataDir}app-releases/${name}`);
    return { status: 200, headers: { 'content-type': 'application/octet-stream' }, body: bytes };
  } catch {
    return json(404, { error: 'not_found' });
  }
});
