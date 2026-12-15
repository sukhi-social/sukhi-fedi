// SPDX-License-Identifier: AGPL-3.0-or-later
// マルチアカウント。ひとつのブラウザで、二人目に入って(足す)、切り替えて、片方だけ出る。
// 偽の gateway(mock/api-server.mjs)は、コードが nabi で始まれば二人目のトークンを出し、そのトークンには nabi を返す。
// ブラウザの session cookie の並べかえ(/auth/sessions/*)と、トークンの取り消しは、requests-log に残る。
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, type ChildProcess } from 'node:child_process';

const PORT = 5262;
const BASE = `http://localhost:${PORT}`;
const MOCK = 'http://localhost:4262';
let child: ChildProcess;

before(async () => {
  child = spawn('node', ['mock/dev.mjs'], {
    env: { ...process.env, SUKHI_DEV_TOKEN: '', QUIET: '1', PORT: String(PORT), MOCK_PORT: '4262', PUBLIC_ORIGIN: BASE },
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

const log = async (): Promise<string[]> => ((await (await fetch(`${MOCK}/__mock/requests-log`)).json()) as string[]).filter((l) => l.startsWith('accounts '));

// cookie を一つだけ持ち回る小さなブラウザ(sukhi_sid だけ)。redirect は自分で辿る。
function browser() {
  let sid = '';
  // gateway のログインの cookie(session_token=…)を、sukhi_sid と一緒に送りたいとき。
  let extra = '';
  const go = async (path: string, init: RequestInit = {}) => {
    const cookie = [sid, extra].filter(Boolean).join('; ');
    const res = await fetch(`${BASE}${path}`, {
      redirect: 'manual',
      ...init,
      headers: { ...(cookie ? { cookie } : {}), origin: BASE, ...init.headers }
    });
    const set = res.headers.getSetCookie().find((c) => c.startsWith('sukhi_sid='))?.split(';')[0];
    if (set) sid = set;
    return res;
  };
  const form = (path: string, body: Record<string, string>) =>
    go(path, { method: 'POST', headers: { 'content-type': 'application/x-www-form-urlencoded' }, body: new URLSearchParams(body) });
  // パスワードで入って、/check が始めた自分の OAuth を、code で戻す。
  const signIn = async (code: string, browserCookie = '') => {
    const first = await go('/login', {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', ...(browserCookie ? { cookie: `${sid}; ${browserCookie}` } : {}) },
      body: new URLSearchParams({ method: 'password', username: 'a', password: 'b' })
    });
    assert.equal(first.headers.get('location'), '/check?intent=login');
    const state = new URL((await go('/check?intent=login')).headers.get('location') ?? '', BASE).searchParams.get('state');
    assert.ok(state);
    return go(`/app/callback?code=${code}&state=${state}`);
  };
  const page = async (path: string) => (await go(path)).text();
  const gatewayCookie = (c: string) => {
    extra = c;
  };
  return { go, form, signIn, page, gatewayCookie };
}

const nav = (body: string) => body.slice(body.indexOf('class="app-nav"'), body.indexOf('up-main'));

test('二人目に入ると、その人がいまの人になり、前の人はメニューの切り替えに残る', async () => {
  const b = browser();
  assert.equal((await b.signIn('c')).headers.get('location'), '/');
  assert.ok(nav(await b.page('/')).includes('href="/login?add=true"'), 'メニューに「アカウントを追加」');

  // 入っている人の /login は、おうちへ。add=true のときだけ、足す頁。
  assert.equal((await b.go('/login')).headers.get('location'), '/');
  const addPage = await b.page('/login?add=true');
  assert.ok(addPage.includes('@kuro'), '足す頁は、いまの人を言う');

  const before = (await log()).length;
  assert.equal((await b.signIn('nabi-1', 'session_token=tok_1; other=x')).headers.get('location'), '/');
  // gateway には、ブラウザの session cookie だけを添える(いまの人の横に足すため)。
  assert.ok((await log()).slice(before).includes('accounts login add cookie=[session_token=tok_1]'));
  const home = nav(await b.page('/'));
  assert.ok(home.includes('action="/account/switch"'), '控えの人への切り替え');
  assert.ok(home.includes('@kuro'), '控えに kuro');
  assert.ok(!home.includes('name="id" value="2"'), 'いまの人(nabi)は、切り替えに出ない');
  assert.ok(home.includes('name="all" value="1"'), '二人いれば「ぜんぶから出る」');
});

test('切り替えると、いまの人が入れ替わり、ブラウザの cookie の先頭も合わせる', async () => {
  const b = browser();
  await b.signIn('c');
  await b.signIn('nabi-2');
  const before = (await log()).length;

  const res = await b.form('/account/switch', { id: '1' });
  assert.equal(res.status, 303);
  assert.equal(res.headers.get('location'), '/');
  const home = nav(await b.page('/'));
  assert.ok(home.includes('name="id" value="2"'), 'こんどは nabi が控えに');
  assert.ok((await log()).slice(before).some((l) => l === 'accounts primary {"username":"kuro"}'));

  // 知らない id は、何も変えない。
  await b.form('/account/switch', { id: 'nobody' });
  assert.ok(nav(await b.page('/')).includes('name="id" value="2"'));
});

test('出るのは、いまの人だけ。残った人で続き、ぜんぶから出ると札も閉じる', async () => {
  const b = browser();
  await b.signIn('c');
  await b.signIn('nabi-3');
  const before = (await log()).length;

  const out = await b.form('/logout', {});
  assert.equal(out.headers.get('location'), '/');
  const after1 = (await log()).slice(before);
  assert.ok(after1.includes('accounts revoke mock-nabi'), '出た人のトークンを返す');
  assert.ok(after1.some((l) => l.startsWith('accounts remove') && l.includes('nabi')), 'ブラウザの cookie からも外す');
  const home = await b.page('/');
  assert.ok(home.includes('@kuro'), 'kuro で続く');
  assert.ok(!nav(home).includes('action="/account/switch"'), '控えは、もういない');

  await b.signIn('nabi-4');
  await b.form('/logout', { all: '1' });
  const gone = await b.go('/settings');
  assert.equal(gone.status, 303, 'ぜんぶから出たら、入っていない');
});

test('ブラウザの cookie を合わせられないときは、切り替えない', async () => {
  const b = browser();
  await b.signIn('c');
  await b.signIn('nabi-5');
  await fetch(`${MOCK}/__mock/sessions?down=1`, { method: 'POST' });
  try {
    const res = await b.form('/account/switch', { id: '1' });
    assert.equal(res.headers.get('location'), '/');
    const home = nav(await b.page('/'));
    assert.ok(home.includes('name="id" value="1"'), 'nabi のまま、kuro は控えに');
  } finally {
    await fetch(`${MOCK}/__mock/sessions?down=0`, { method: 'POST' });
  }
});

test('cookie の先頭が前の人のままなら、合言葉の頁は一度だけ並べなおし、それでも違えば欄を出さない', async () => {
  const b = browser();
  await b.signIn('c');
  await b.signIn('nabi-6');
  // ブラウザの cookie は kuro のもの(モックの /auth/state は kuro と答える)。いまの人は nabi。
  b.gatewayCookie('session_token=mock');
  const before = (await log()).length;
  const first = await b.go('/settings/password');
  assert.equal(first.status, 303);
  assert.equal(first.headers.get('location'), '/settings/password?aligned=1');
  assert.ok((await log()).slice(before).includes('accounts primary {"username":"nabi"}'), 'nabi を先頭に並べなおす');

  const again = await b.go('/settings/password?aligned=1');
  assert.equal(again.status, 409, '二度目は並べなおさず、食い違いを知らせる');
  assert.ok(!(await again.text()).includes('name="new_password"'), '別の人の合言葉の欄は出さない');
});

test('返事は、作り終えたときのいまの人を X-Sukhi-Me で言う(断片の返事も)', async () => {
  const b = browser();
  await b.signIn('c');
  await b.signIn('nabi-7');
  const fragment = { headers: { 'x-up-version': '3.15.0', 'x-up-target': 'main' } };
  assert.equal((await b.go('/', fragment)).headers.get('x-sukhi-me'), '2');
  await b.form('/account/switch', { id: '1' });
  assert.equal((await b.go('/', fragment)).headers.get('x-sukhi-me'), '1');
  await b.form('/logout', { all: '1' });
  const out = (await b.go('/')).headers.get('x-sukhi-me');
  assert.ok(out === null || out === '', '出たあとは、だれも言わない');
});
