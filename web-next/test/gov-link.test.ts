// SPDX-License-Identifier: AGPL-3.0-or-later
// 設定の「管理」は、gov(別の窓口)へのリンク。トークンを /admin へ橋渡ししていた
// POST /settings/admin は、もう無い(docs/GOV_PLAN.ja.md の段 4)。
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, type ChildProcess } from 'node:child_process';
import { govUrlFrom } from '../server/config.ts';

const PORT = 5197;
const BASE = `http://localhost:${PORT}`;
let child: ChildProcess;

before(async () => {
  child = spawn('node', ['mock/dev.mjs'], {
    env: {
      ...process.env,
      SUKHI_DEV_TOKEN: 'mock',
      QUIET: '1',
      PORT: String(PORT),
      MOCK_PORT: '4197',
      PUBLIC_ORIGIN: BASE,
      MOCK_ADMIN: '1',
      GOV_URL: 'https://gov.example.test/'
    },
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
async function go(path: string, init: RequestInit = {}) {
  const res = await fetch(`${BASE}${path}`, {
    redirect: 'manual',
    ...init,
    headers: { ...(sid ? { cookie: sid } : {}), origin: BASE, ...init.headers }
  });
  const set = res.headers.get('set-cookie')?.split(';')[0];
  if (set) sid = set;
  return res;
}

test('gov のもと: GOV_URL があればそれ、無ければ gov. を頭に付ける', () => {
  assert.equal(govUrlFrom('https://gov.example.org/', 'https://example.org'), 'https://gov.example.org');
  assert.equal(govUrlFrom(undefined, 'https://sukhi.social'), 'https://gov.sukhi.social');
  assert.equal(govUrlFrom('  ', 'https://sukhi.social:8443'), 'https://gov.sukhi.social');
});

test('管理する人の設定: gov へのリンクがあり、/settings/admin への form は無い', async () => {
  const res = await go('/settings');
  assert.equal(res.status, 200);
  const page = await res.text();
  assert.match(page, /href="https:\/\/gov\.example\.test\/"/);
  assert.doesNotMatch(page, /action="\/settings\/admin"/);
});

test('POST /settings/admin はもう無い(トークンを /admin へ渡さない)', async () => {
  const res = await go('/settings/admin', { method: 'POST' });
  assert.notEqual(res.status, 302);
  assert.equal(res.headers.get('location'), null);
  assert.equal(res.headers.get('set-cookie')?.includes('_sukhi_admin_session') ?? false, false);
});
