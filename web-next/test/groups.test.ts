// SPDX-License-Identifier: AGPL-3.0-or-later
// 他所のグループ(Bonfire の Group)。読む(フォロー)と書く(参加)は別の行いとして、画面に二つ出る。
// 参加すると「書く」の口が出て、そこから書いた投稿に group_id が付いて gateway に届く。
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, type ChildProcess } from 'node:child_process';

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
const log = async (): Promise<string[]> => (await fetch('http://localhost:4197/__mock/requests-log')).json();
const post = (path: string, fields: Record<string, string> = {}) => {
  const fd = new FormData();
  for (const [k, v] of Object.entries(fields)) fd.set(k, v);
  return go(path, { method: 'POST', body: fd, headers: { 'x-up-target': '#pf-actions', 'x-up-version': '3.15.0' } });
};

test('グループの頁: 印と「入る」が出て、入っていないうちは「書く」は出ない', async () => {
  const page = await (await go('/@libs@bonfire.test')).text();
  assert.match(page, /profile-group-note/);
  assert.match(page, /action="\/groups\/7\/join"/);
  assert.doesNotMatch(page, /href="\/compose\?group=7"/);
});

test('入る: gateway の join に届き、「グループを出る」に組みなおされる', async () => {
  const before = (await log()).length;
  const res = await post('/groups/7/join');
  assert.equal(res.status, 200);
  assert.deepEqual((await log()).slice(before), ['group join 7']);
  const frag = await res.text();
  assert.match(frag, /action="\/groups\/7\/leave"/);
});

test('入ったあと: 頁に「このグループに書く」が出て、書く頁は公開だけで、group_id が付く', async () => {
  const page = await (await go('/@libs@bonfire.test')).text();
  assert.match(page, /href="\/compose\?group=7"/);

  const compose = await (await go('/compose?group=7')).text();
  assert.match(compose, /name="group_id" value="7"/);
  assert.doesNotMatch(compose, /<option value="direct"/);
  assert.doesNotMatch(compose, /<option value="private"/);

  const fd = new FormData();
  for (const [k, v] of Object.entries({ status: 'こんにちは', visibility: 'public', group_id: '7' })) fd.set(k, v);
  const res = await go('/compose', { method: 'POST', body: fd });
  assert.equal(res.status, 303);
  // 投稿はお預かり(scheduled_at)で渡る。group_id もそこに載っている。
  const held = (await (await fetch('http://localhost:4197/api/v1/scheduled_statuses')).json()) as { params: { text: string; group_id: string | null } }[];
  assert.equal(held.find((h) => h.params.text === 'こんにちは')?.params.group_id, '7');
});

test('出る: leave に届く', async () => {
  const before = (await log()).length;
  const res = await post('/groups/7/leave');
  assert.equal(res.status, 200);
  assert.deepEqual((await log()).slice(before), ['group leave 7']);
  assert.match(await res.text(), /action="\/groups\/7\/join"/);
});
