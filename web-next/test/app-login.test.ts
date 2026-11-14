// SPDX-License-Identifier: AGPL-3.0-or-later
// 殻(Android アプリ)との受け渡し。code は一回きり・60 秒・challenge に結ばれ、トークンは移る。
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, type ChildProcess } from 'node:child_process';
import { createHash } from 'node:crypto';

const PORT = 5198;
const BASE = `http://localhost:${PORT}`;
let child: ChildProcess;

before(async () => {
  // SUKHI_DEV_TOKEN は mock の既定(入った状態)のまま。
  child = spawn('node', ['mock/dev.mjs'], {
    env: { ...process.env, QUIET: '1', PORT: String(PORT), MOCK_PORT: '4198', PUBLIC_ORIGIN: BASE },
    stdio: 'ignore'
  });
  for (let i = 0; i < 50; i++) {
    try {
      if ((await fetch(`${BASE}/login`)).ok) return;
    } catch {
      // まだ立っていない。
    }
    await new Promise((r) => setTimeout(r, 100));
  }
  throw new Error('web-next did not start');
});
after(() => child?.kill());

function browser() {
  let sid = '';
  return async (path: string, init: RequestInit = {}) => {
    const res = await fetch(`${BASE}${path}`, {
      redirect: 'manual',
      ...init,
      headers: { ...(sid ? { cookie: sid } : {}), origin: BASE, ...init.headers }
    });
    const set = res.headers.get('set-cookie')?.split(';')[0];
    if (set) sid = set;
    return res;
  };
}

const verifier = 'v'.repeat(43);
const challenge = createHash('sha256').update(verifier).digest('base64url');

async function handOff(state = 'st4te') {
  const b = browser();
  const start = await b(`/_app/login?challenge=${challenge}&state=${state}`);
  assert.equal(start.headers.get('location'), '/_app/login/confirm'); // 入っている(mock)
  const page = await (await b('/_app/login/confirm')).text();
  const nonce = /name="nonce" value="([^"]+)"/.exec(page)?.[1];
  assert.ok(nonce, 'confirm page carries a nonce');
  return { b, nonce: nonce! };
}
const post = (code: string, v: string): RequestInit => ({
  method: 'POST',
  headers: { 'content-type': 'application/json' },
  body: JSON.stringify({ code, verifier: v })
});
const confirm = (nonce: string): RequestInit => ({
  method: 'POST',
  headers: { 'content-type': 'application/x-www-form-urlencoded' },
  body: new URLSearchParams({ nonce })
});

test('challenge が壊れていたら始まらない', async () => {
  const r = await browser()('/_app/login?challenge=short&state=x');
  assert.equal(r.status, 400);
});

test('押すと殻へ code が渡り、verifier が合えば sid が返る。code は一回きり', async () => {
  const { b, nonce } = await handOff('abc');
  const done = await b('/_app/login/confirm', confirm(nonce));
  assert.equal(done.status, 302);
  const loc = new URL(done.headers.get('location')!);
  assert.equal(`${loc.protocol}//${loc.host}`, 'social.sukhi.shell://callback');
  assert.equal(loc.searchParams.get('state'), 'abc');
  const code = loc.searchParams.get('code')!;

  const t = await fetch(`${BASE}/_app/token`, post(code, verifier));
  assert.equal(t.status, 200);
  const { sid } = (await t.json()) as { sid: string };
  assert.ok(sid.length > 20);

  const again = await fetch(`${BASE}/_app/token`, post(code, verifier));
  assert.equal(again.status, 400);

  // 新しい sid で、入った状態の頁が開く(トークンが移っている)。
  const home = await fetch(`${BASE}/`, { redirect: 'manual', headers: { cookie: `sukhi_sid=${sid}` } });
  assert.equal(home.status, 200);
});

test('verifier が違えば 400。しかも code は使い切る', async () => {
  const { b, nonce } = await handOff();
  const code = new URL((await b('/_app/login/confirm', confirm(nonce))).headers.get('location')!).searchParams.get('code')!;
  assert.equal((await fetch(`${BASE}/_app/token`, post(code, 'w'.repeat(43)))).status, 400);
  assert.equal((await fetch(`${BASE}/_app/token`, post(code, verifier))).status, 400);
});

test('nonce が違えば押しても code は出ない', async () => {
  const { b } = await handOff();
  const r = await b('/_app/login/confirm', confirm('nope'));
  assert.equal(r.status, 403);
});

test('ブラウザ側の確認は一度きり(もう一度押しても code は出ない)', async () => {
  const { b, nonce } = await handOff();
  assert.equal((await b('/_app/login/confirm', confirm(nonce))).status, 302);
  assert.notEqual((await b('/_app/login/confirm', confirm(nonce))).status, 302);
});

test('release が無いとき manifest は 404', async () => {
  assert.equal((await fetch(`${BASE}/_app/manifest.json`)).status, 404);
});
