// SPDX-License-Identifier: AGPL-3.0-or-later
// Matrix の端末と鍵(/settings/matrix): Matrix のアプリが本人確認のために送ってくる頁。偽の gateway と郵便局を
// 子プロセスで立てて、アプリから来たときに開く折りたたみ、本人確認つきのサインアウトと作りなおしの許しを歩く。
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, type ChildProcess } from 'node:child_process';
import { openFromAction, openOf } from '../server/routes/matrix.ts';

const PORT = 5266;
const MOCK_PORT = 4266;
const BASE = `http://localhost:${PORT}`;
let child: ChildProcess;

before(async () => {
  child = spawn('node', ['mock/dev.mjs'], {
    env: { ...process.env, SUKHI_DEV_TOKEN: 'mock', QUIET: '1', PORT: String(PORT), MOCK_PORT: String(MOCK_PORT), PUBLIC_ORIGIN: BASE },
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
async function go(path: string, init: { signedIn?: boolean; form?: Record<string, string> } = {}) {
  const { signedIn = true, form } = init;
  const cookie = [sid, signedIn ? 'session_token=mock' : ''].filter(Boolean).join('; ');
  const res = await fetch(`${BASE}${path}`, {
    redirect: 'manual',
    ...(form ? { method: 'POST', body: new URLSearchParams(form) } : {}),
    headers: { ...(cookie ? { cookie } : {}), origin: BASE, ...(form ? { 'content-type': 'application/x-www-form-urlencoded' } : {}) }
  });
  const set = res.headers.get('set-cookie')?.split(';')[0];
  if (set?.startsWith('sukhi_sid=')) sid = set;
  return res;
}
const text = async (path: string, init?: Parameters<typeof go>[1]) => (await go(path, init)).text();
const log = async () => (await (await fetch(`http://localhost:${MOCK_PORT}/__mock/requests-log`)).json()) as string[];

test('アプリの ?action= から、開いておく折りたたみを決める(知らない形は開かない)', () => {
  assert.equal(openFromAction('org.matrix.cross_signing_reset', null), 'reset');
  assert.equal(openFromAction('org.matrix.device_delete', 'LAPTOPABCD'), 'dev:LAPTOPABCD');
  assert.equal(openFromAction('org.matrix.device_delete', null), '');
  assert.equal(openFromAction('org.matrix.device_delete', 'a"b<c'), '');
  assert.equal(openFromAction('org.matrix.devices_list', null), '');
  assert.equal(openFromAction(null, null), '');
  assert.equal(openOf('dev:<x>'), '');
});

test('ログインと安全の頁から、Matrix の端末と鍵へ行ける', async () => {
  const page = await text('/settings/security');
  assert.match(page, /href="\/settings\/matrix"/);
});

test('cookie が無い人には、フォームを出さずに「入りなおして」', async () => {
  const page = await text('/settings/matrix', { signedIn: false });
  assert.match(page, /href="\/login\?next=\/settings\/matrix"/);
  assert.doesNotMatch(page, /sign_out/);
});

test('アプリから端末のサインアウトを頼まれて来たら、その端末の折りたたみが開いている', async () => {
  const page = await text('/settings/matrix?action=org.matrix.device_delete&device_id=LAPTOPABCD');
  assert.match(page, /@kuro:sukhi\.test/);
  assert.match(page, /Element Desktop/);
  assert.match(page, /<details open><summary class="chip">[^<]*<\/summary><form class="stack" method="post" action="\/settings\/matrix\/devices\/LAPTOPABCD\/sign_out\?as=[^"]+">/);
  assert.doesNotMatch(page, /<details open><summary class="chip">[^<]*<\/summary><form class="stack" method="post" action="\/settings\/matrix\/devices\/PHONEABCDE/);
  assert.match(page, /formaction="\/settings\/matrix\/reauth\?as=[^"]+"/);
});

test('サインアウト: 本人確認が違えば止まり、通れば一覧から消える', async () => {
  const bad = await go('/settings/matrix/devices/LAPTOPABCD/sign_out', { form: { reauth_code: '000000' } });
  assert.equal(bad.status, 422);
  assert.match(await bad.text(), /class="error"/);

  const good = await go('/settings/matrix/devices/LAPTOPABCD/sign_out', { form: { reauth_code: '123456' } });
  assert.equal(good.status, 303);
  assert.equal(good.headers.get('location'), '/settings/matrix');
  assert.ok((await log()).includes('matrix/sign_out LAPTOPABCD'));

  const page = await text('/settings/matrix');
  assert.doesNotMatch(page, /Element Desktop/);
  assert.match(page, /PHONEABCDE/);
});

test('鍵の作りなおし: アプリから来たら開いていて、本人確認が通れば許す', async () => {
  const page = await text('/settings/matrix?action=org.matrix.cross_signing_reset');
  assert.match(page, /<details open><summary class="chip">[^<]*<\/summary><form class="stack" method="post" action="\/settings\/matrix\/reset\?as=[^"]+">/);

  const bad = await go('/settings/matrix/reset', { form: { reauth_code: '111111' } });
  assert.equal(bad.status, 422);

  const good = await go('/settings/matrix/reset', { form: { reauth_code: '123456' } });
  assert.equal(good.status, 303);
  assert.ok((await log()).includes('matrix/reset'));
  // 許しているあいだは、そう書いてある
  assert.match(await text('/settings/matrix'), /いま、作りなおせます/);
});

test('鍵の作りなおし: まだ使っていない・サーバーが答えないときは、そのわけを言い、許さない', async () => {
  const refuse = (code: string) => fetch(`http://localhost:${MOCK_PORT}/__mock/matrix?refuse=${code}`, { method: 'POST' });
  const before = (await log()).filter((l) => l === 'matrix/reset').length;
  for (const [code, words] of [
    ['no_matrix_account', /まだ Matrix を使っていない/],
    ['matrix_unavailable', /Matrix のサーバーにつながりません/]
  ] as const) {
    await refuse(code);
    const res = await go('/settings/matrix/reset', { form: { reauth_code: '123456' } });
    assert.equal(res.status, 422);
    assert.match(await res.text(), words);
  }
  await refuse('');
  assert.equal((await log()).filter((l) => l === 'matrix/reset').length, before);
});

test('確認コードを送ったら、押した折りたたみを開いて戻る', async () => {
  const res = await go('/settings/matrix/reauth', { form: { open: 'dev:PHONEABCDE' } });
  assert.equal(res.status, 303);
  assert.equal(res.headers.get('location'), '/settings/matrix?open=dev%3APHONEABCDE');
});
