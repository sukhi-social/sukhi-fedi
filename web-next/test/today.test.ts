// SPDX-License-Identifier: AGPL-3.0-or-later
// 「きょう」と、シェル(アプリ)だけの下の帯。ふつうのブラウザの帯は変わらないことも確かめる。
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, type ChildProcess } from 'node:child_process';
import { helloKey, hourOf } from '../server/routes/today.ts';
import { isShell } from '../server/shell.ts';

const PORT = 5197;
const BASE = `http://localhost:${PORT}`;
let child: ChildProcess;

before(async () => {
  child = spawn('node', ['mock/dev.mjs'], {
    env: { ...process.env, SUKHI_DEV_TOKEN: 'mock', QUIET: '1', PORT: String(PORT), MOCK_PORT: '4197', PUBLIC_ORIGIN: BASE },
    stdio: 'ignore'
  });
  for (let i = 0; i < 50; i++) {
    try {
      if ((await fetch(`${BASE}/login`)).status < 500) return;
    } catch {
      // まだ立っていない。
    }
    await new Promise((r) => setTimeout(r, 100));
  }
  throw new Error('web-next did not start');
});

after(() => child?.kill());

let sid = '';
async function text(path: string, ua?: string) {
  const headers: Record<string, string> = sid ? { cookie: sid } : {};
  if (ua) headers['user-agent'] = ua;
  const res = await fetch(`${BASE}${path}`, { redirect: 'manual', headers });
  const set = res.headers.get('set-cookie')?.split(';')[0];
  if (set) sid = set;
  return { status: res.status, body: await res.text() };
}

const bottomOf = (body: string) => body.match(/<nav class="nav-bottom"[\s\S]*?<\/nav>/)?.[0] ?? '';

test('時刻で、あいさつが変わる', () => {
  assert.equal(helloKey(2), 'today.helloNight');
  assert.equal(helloKey(9), 'today.helloMorning');
  assert.equal(helloKey(14), 'today.helloDay');
  assert.equal(helloKey(20), 'today.helloEvening');
  assert.equal(hourOf(new Date('2026-12-22T15:30:00Z'), 'Asia/Tokyo'), 0);
  assert.equal(hourOf(new Date('2026-12-22T15:30:00Z'), 'not/a-zone'), 15);
});

test('シェルは User-Agent の印で見分ける', () => {
  assert.equal(isShell({ req: { headers: { 'user-agent': 'Mozilla/5.0 Firefox/81.0 SukhiShell/1' } } } as never), true);
  assert.equal(isShell({ req: { headers: { 'user-agent': 'Mozilla/5.0 Firefox/81.0' } } } as never), false);
});

test('きょう: 開けて、行き先が並ぶ', async () => {
  const { status, body } = await text('/today');
  assert.equal(status, 200);
  assert.match(body, /class="today timeline"/);
  assert.match(body, /class="today-go"/);
  assert.match(body, /href="\/rooms"/);
});

test('下の帯: ブラウザは今のまま、シェルは四枚(きょう/ホーム/部屋/通知)', async () => {
  const web = bottomOf((await text('/')).body);
  assert.doesNotMatch(web, /href="\/today"/);
  assert.match(web, /href="\/search"/);
  const shell = bottomOf((await text('/', 'Mozilla/5.0 Firefox/81.0 SukhiShell/1')).body);
  assert.match(shell, /href="\/today"/);
  assert.match(shell, /href="\/rooms"/);
  assert.match(shell, /href="\/notifications"/);
  assert.doesNotMatch(shell, /href="\/search"/);
  const onToday = bottomOf((await text('/today', 'SukhiShell/1')).body);
  assert.match(onToday, /href="\/today"[^>]*aria-current="page"/);
});

test('isLongBody: 短い投稿は畳まず、長文と改行の多い投稿は畳む', async () => {
  const { isLongBody } = await import('../server/views/status.ts');
  assert.equal(isLongBody('<p>おはよう</p>'), false);
  assert.equal(isLongBody(`<p>${'あ'.repeat(201)}</p>`), true);
  assert.equal(isLongBody('<p>a<br>b<br>c<br>d<br>e<br>f<br>g</p>'), true);
});
