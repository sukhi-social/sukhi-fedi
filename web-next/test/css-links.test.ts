// SPDX-License-Identifier: AGPL-3.0-or-later
// CSS は <link> で並べ、@import で入れ子にしない。シェル(Blitz)は <link> だけを「描画を止める資源」と数えるので、
// @import だと、色や字の定義が届く前の素の頁が、頁の切り替えで一瞬見えた。
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { spawn, type ChildProcess } from 'node:child_process';

const PORT = 5196;
const BASE = `http://localhost:${PORT}`;
let child: ChildProcess;

before(async () => {
  child = spawn('node', ['mock/dev.mjs'], {
    env: { ...process.env, SUKHI_DEV_TOKEN: 'mock', QUIET: '1', PORT: String(PORT), MOCK_PORT: '4196', PUBLIC_ORIGIN: BASE },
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

test('app.css は @import を持たない', () => {
  const css = readFileSync(new URL('../public/css/app.css', import.meta.url), 'utf8');
  assert.doesNotMatch(css, /^\s*@import\b/m);
});

test('頁の head は app.css のすぐ後に tokens / base / primitives を <link> で並べる', async () => {
  const body = await (await fetch(`${BASE}/login`)).text();
  const hrefs = [...body.matchAll(/<link rel="stylesheet" href="\/assets\/(?:css\/)?([\w./-]+?)\.css/g)].map((m) => m[1]);
  const at = (n: string) => hrefs.indexOf(n);
  assert.ok(at('app') >= 0, 'app.css');
  assert.equal(at('tokens'), at('app') + 1);
  assert.equal(at('base'), at('app') + 2);
  assert.equal(at('primitives'), at('app') + 3);
});

test('?v= つきの /assets/ は immutable、付いていないものは毎回確かめる', async () => {
  const body = await (await fetch(`${BASE}/login`)).text();
  const href = body.match(/href="(\/assets\/css\/app\.css\?v=[0-9a-f]+)"/)?.[1];
  assert.ok(href, 'versioned app.css link');
  const versioned = await fetch(`${BASE}${href}`);
  assert.equal(versioned.status, 200);
  assert.match(versioned.headers.get('cache-control') ?? '', /max-age=31536000, immutable/);
  const plain = await fetch(`${BASE}/assets/css/app.css`);
  assert.equal(plain.headers.get('cache-control'), 'no-cache');
  const stale = await fetch(`${BASE}/assets/css/app.css?v=0123456789`);
  assert.equal(stale.headers.get('cache-control'), 'no-cache');
});
