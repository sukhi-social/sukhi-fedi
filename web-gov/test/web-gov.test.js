// SPDX-License-Identifier: AGPL-3.0-or-later
import { afterEach, expect, test, vi } from 'vitest';
import * as formatModule from '../src/format.js';
import { ago, evidenceText, parse, receiptText, until } from '../src/format.js';
import { ApiError, applications, sayError, suspensions } from '../src/api.js';

afterEach(() => vi.unstubAllGlobals());

test('parse: 道具の頁は hash から。知らない hash は窓口', () => {
  expect(parse('')).toEqual({ name: 'public' });
  expect(parse('#/applications')).toEqual({ name: 'list' });
  expect(parse('#/applications/482913')).toEqual({ name: 'read', receipt: '482913' });
  expect(parse('#/applications/a/b')).toEqual({ name: 'public' });
});

test('receiptText と ago', () => {
  expect(receiptText('482913')).toBe('482 913');
  const now = new Date('2026-11-23T12:00:00Z');
  expect(ago('2026-11-23T01:00:00Z', now)).toBe('きょう');
  expect(ago('2026-11-22T01:00:00Z', now)).toBe('きのう');
  expect(ago('2026-11-20T01:00:00Z', now)).toBe('3日前');
});

test('管理の口には Bearer を付け、受付番号は符号化して送る', async () => {
  const f = vi.fn(async () => new Response(JSON.stringify({ state: 'welcomed' }), { status: 200 }));
  vi.stubGlobal('fetch', f);
  vi.stubGlobal('sessionStorage', { getItem: () => 'tok', setItem() {}, removeItem() {} });
  await applications.welcome('48/2', 'ひとこと');
  const [url, init] = f.mock.calls[0];
  expect(url).toBe('/api/admin/join_applications/48%2F2/welcome');
  expect(init.headers.authorization).toBe('Bearer tok');
  expect(JSON.parse(init.body)).toEqual({ note: 'ひとこと' });
});

test('失敗は ApiError(status・error)で、ことばに言い直せる', async () => {
  vi.stubGlobal('fetch', async () => new Response(JSON.stringify({ error: 'send_failed' }), { status: 502 }));
  const e = await applications.list().catch((x) => x);
  expect(e).toBeInstanceOf(ApiError);
  expect(e.status).toBe(502);
  expect(sayError(e)).toMatch(/メールが出ませんでした/);
  vi.stubGlobal('fetch', async () => { throw new TypeError('x'); });
  expect((await applications.list().catch((x) => x)).code).toBe('network');
});

test('login: challenge は verifier の SHA-256(RFC 7636 の例)', async () => {
  const { challengeOf, randomString } = await import('../src/login.js');
  expect(await challengeOf('dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk')).toBe('E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM');
  expect(randomString()).toMatch(/^[A-Za-z0-9_-]{43}$/);
});

test('login: 戻りの state が違えば、トークンに替えない', async () => {
  const store = { 'gov.state': 'S', 'gov.verifier': 'V' };
  vi.stubGlobal('sessionStorage', {
    getItem: (k) => store[k] ?? null,
    setItem: (k, v) => (store[k] = v),
    removeItem: (k) => delete store[k]
  });
  vi.stubGlobal('history', { replaceState() {} });
  vi.stubGlobal('location', { origin: 'https://gov.test', pathname: '/', hash: '' });
  const { finish } = await import('../src/login.js');
  const f = vi.fn();
  expect(await finish('?code=c&state=X', f)).toBe(false);
  expect(f).not.toHaveBeenCalled();
  expect(store['gov.verifier']).toBeUndefined();
});

test('login: 正しい戻りは verifier だけで引き換え(secret なし)、トークンを置く', async () => {
  const store = { 'gov.state': 'S', 'gov.verifier': 'V' };
  vi.stubGlobal('sessionStorage', {
    getItem: (k) => store[k] ?? null,
    setItem: (k, v) => (store[k] = v),
    removeItem: (k) => delete store[k]
  });
  vi.stubGlobal('history', { replaceState() {} });
  vi.stubGlobal('location', { origin: 'https://gov.test', pathname: '/', hash: '' });
  const { finish } = await import('../src/login.js');
  const f = vi.fn(async () => new Response(JSON.stringify({ access_token: 'T' }), { status: 200 }));
  expect(await finish('?code=c&state=S', f)).toBe(true);
  const body = JSON.parse(f.mock.calls[0][1].body);
  expect(body).toMatchObject({ grant_type: 'authorization_code', code: 'c', code_verifier: 'V', redirect_uri: 'https://gov.test/' });
  expect(body.client_secret).toBeUndefined();
  expect(store['gov.token'] ?? Object.values(store).includes('T')).toBeTruthy();
  expect(await finish('', f)).toBe(null);
});

test('お休みの頁: hash から。あと何か・確かめの言い方', () => {
  expect(parse('#/suspensions')).toEqual({ name: 'suspensions' });
  const now = new Date('2026-11-28T09:00:00Z');
  expect(until('2026-11-28T09:30:00Z', now)).toBe('あと30分');
  expect(until('2026-11-28T12:10:00Z', now)).toBe('あと3時間');
  expect(until('2026-11-30T12:00:00Z', now)).toBe('あと2日');
  expect(until('2026-11-28T08:59:00Z', now)).toBe('終わっています');
  expect(until(null, now)).toBe('');
  expect(evidenceText(null)).toBe('まだ確かめていません');
  expect(evidenceText({ failure: 'unlinked' })).toMatch(/つながりが見つかりません/);
  expect(evidenceText({ failure: null, verified_at: '2026-11-28T09:00:00Z' })).toMatch(/^確かめました/);
});

test('無視する・やめるは、id を本文で(URL なのでパスに入れない)', async () => {
  const f = vi.fn(async () => new Response(JSON.stringify({ ignored: true }), { status: 200 }));
  vi.stubGlobal('fetch', f);
  vi.stubGlobal('sessionStorage', { getItem: () => 'tok', setItem() {}, removeItem() {} });
  await suspensions.ignore('https://rest.example/suspensions/1');
  let [url, init] = f.mock.calls[0];
  expect(url).toBe('/api/admin/delivery_suspensions/ignore');
  expect(init.method).toBe('POST');
  expect(init.headers.authorization).toBe('Bearer tok');
  expect(JSON.parse(init.body)).toEqual({ id: 'https://rest.example/suspensions/1' });
  await suspensions.unignore('n');
  [url] = f.mock.calls[1];
  expect(url).toBe('/api/admin/delivery_suspensions/unignore');
});

test('お休みがもう無いときは、そっと言う', async () => {
  vi.stubGlobal('fetch', async () => new Response(JSON.stringify({ error: 'suspension_not_found' }), { status: 404 }));
  const e = await suspensions.list().catch((x) => x);
  expect(sayError(e)).toMatch(/記録にありません/);
});

test('きょうのこと: hash から。一行は、何が何件、いちばん古いのはいつ、どこで開くか', () => {
  expect(parse('#/today')).toEqual({ name: 'today' });
  const now = new Date('2026-12-15T12:00:00Z');
  const { todayItem } = formatModule;
  expect(todayItem({ kind: 'join_applications', count: 2, oldest_at: '2026-12-12T09:00:00Z' }, '', now)).toEqual({
    kind: 'join_applications',
    label: '申し込み',
    count: 2,
    oldest: '3日前',
    href: '#/applications',
    external: false
  });
  // 通報は gov の通報の頁へ
  expect(todayItem({ kind: 'reports', count: 1, oldest_at: null }, 'https://sukhi.social', now)).toMatchObject({
    href: '#/reports',
    external: false,
    oldest: ''
  });
  expect(todayItem({ kind: 'feedback', count: 4, oldest_at: '2026-12-15T01:00:00Z' }, '', now)).toMatchObject({
    href: '#/feedback',
    oldest: 'きょう'
  });
  // 知らない種類は、そのままの名前で、開く先なし
  expect(todayItem({ kind: 'new_kind', count: 1 }, '', now)).toMatchObject({ label: 'new_kind', href: null });
  // 更新は、数えずに、何が起きているかを言う。入れるのは gov ではない
  expect(todayItem({ kind: 'update', count: 1, oldest_at: null, state: 'update_available', version: 'sha-3f9e0a1' }, '', now)).toMatchObject({
    label: '新しい版 sha-3f9e0a1 が来ています',
    count: null,
    href: null,
    note: expect.stringMatching(/サーバーの側/)
  });
  expect(todayItem({ kind: 'update', count: 1, state: 'stale', version: null }, '', now).label).toMatch(/止まっています/);
  expect(todayItem({ kind: 'update', count: 1, state: 'something_new' }, '', now).label).toMatch(/確かめられていません/);
  // ほかのサーバーのお休み(FEP-f799): お休みの頁へ。いちばん長く休んでいるのはいつからか、選ぶのはおかしいときだけ
  expect(todayItem({ kind: 'suspensions', count: 2, oldest_at: '2026-12-13T21:30:00Z' }, '', now)).toEqual({
    kind: 'suspensions',
    label: '配送をお休みしている相手',
    count: 2,
    oldest: 'きのうから',
    oldestWord: 'いちばん長いのは',
    href: '#/suspensions',
    external: false,
    note: expect.stringMatching(/おかしいと思ったときだけ/)
  });
  expect(todayItem({ kind: 'suspensions', count: 1, oldest_at: null }, '', now).oldest).toBe('');
});

test('きょうのことの口には Bearer を付ける', async () => {
  const f = vi.fn(async () => new Response(JSON.stringify([]), { status: 200 }));
  vi.stubGlobal('fetch', f);
  vi.stubGlobal('sessionStorage', { getItem: () => 'tok', setItem() {}, removeItem() {} });
  const { today } = await import('../src/api.js');
  expect(await today()).toEqual([]);
  const [url, init] = f.mock.calls[0];
  expect(url).toBe('/api/admin/today');
  expect(init.headers.authorization).toBe('Bearer tok');
});

test('通報: hash から。古いものから並べ、本文は HTML ではなく文字で', () => {
  const { oldestFirst, plain, actionText } = formatModule;
  expect(parse('#/reports')).toEqual({ name: 'reports', status: 'open' });
  expect(parse('#/reports/resolved')).toEqual({ name: 'reports', status: 'resolved' });
  expect(parse('#/reports/019a-1')).toEqual({ name: 'report', id: '019a-1' });
  const list = [{ id: 'b', created_at: '2026-12-14T00:00:00Z' }, { id: 'a', created_at: '2026-12-10T00:00:00Z' }];
  expect(oldestFirst(list).map((r) => r.id)).toEqual(['a', 'b']);
  expect(list[0].id).toBe('b');
  expect(plain('<p>a &amp; b<br>c</p><p><script>x</script>d</p>')).toBe('a & b\nc\n\nxd');
  expect(plain(null)).toBe('');
  expect(actionText('account_suspended')).toBe('アカウントを止めました');
  expect(actionText('something_new')).toBe('something_new');
});

test('通報の口: 一覧は status を限り、止めるときは理由を本文で', async () => {
  const f = vi.fn(async () => new Response(JSON.stringify({ items: [], pagination: { total: 0 } }), { status: 200 }));
  vi.stubGlobal('fetch', f);
  vi.stubGlobal('sessionStorage', { getItem: () => 'tok', setItem() {}, removeItem() {} });
  const { reports } = await import('../src/api.js');
  await reports.list('nonsense');
  expect(f.mock.calls[0][0]).toBe('/api/admin/reports?status=open&per_page=100');
  await reports.resolve('r/1');
  expect(f.mock.calls[1][0]).toBe('/api/admin/reports/r%2F1/resolve');
  expect(f.mock.calls[1][1].method).toBe('POST');
  await reports.suspend('acc1', 'spam');
  const [url, init] = f.mock.calls[2];
  expect(url).toBe('/api/admin/accounts/acc1/suspend');
  expect(init.headers.authorization).toBe('Bearer tok');
  expect(JSON.parse(init.body)).toEqual({ reason: 'spam' });
});

test('フィードバック: hash から。読んだものとまだのもの、読んだら handled に', async () => {
  expect(parse('#/feedback')).toEqual({ name: 'feedback', handled: false });
  expect(parse('#/feedback/handled')).toEqual({ name: 'feedback', handled: true });
  const f = vi.fn(async () => new Response(JSON.stringify({ items: [], pagination: { total: 0 } }), { status: 200 }));
  vi.stubGlobal('fetch', f);
  vi.stubGlobal('sessionStorage', { getItem: () => 'tok', setItem() {}, removeItem() {} });
  const { feedback } = await import('../src/api.js');
  await feedback.list();
  expect(f.mock.calls[0][0]).toBe('/api/admin/feedback?handled=false&per_page=100');
  await feedback.handled('7');
  expect(f.mock.calls[1][0]).toBe('/api/admin/feedback/7/handled');
  expect(f.mock.calls[1][1].method).toBe('POST');
});

test('利用者: hash から。絞りとユーザー名は、問い合わせに', async () => {
  expect(parse('#/accounts')).toEqual({ name: 'accounts', filter: 'all' });
  expect(parse('#/accounts/suspended')).toEqual({ name: 'accounts', filter: 'suspended' });
  expect(parse('#/accounts/admins')).toEqual({ name: 'accounts', filter: 'admins' });
  expect(parse('#/accounts/id/019a-2')).toEqual({ name: 'account', id: '019a-2' });
  const f = vi.fn(async () => new Response(JSON.stringify({ items: [], pagination: { total: 0 } }), { status: 200 }));
  vi.stubGlobal('fetch', f);
  vi.stubGlobal('sessionStorage', { getItem: () => 'tok', setItem() {}, removeItem() {} });
  const { accounts } = await import('../src/api.js');
  await accounts.list('suspended', ' ali ce ');
  expect(f.mock.calls[0][0]).toBe('/api/admin/accounts?per_page=100&suspended=true&username=ali%20ce');
  await accounts.list();
  expect(f.mock.calls[1][0]).toBe('/api/admin/accounts?per_page=100&local=true');
  await accounts.unsuspend('a1');
  expect(f.mock.calls[2][0]).toBe('/api/admin/accounts/a1/unsuspend');
  await accounts.promote('a1');
  expect(f.mock.calls[3][0]).toBe('/api/admin/accounts/a1/promote');
});

test('つながる: hash と、ブロックの影響を文に', async () => {
  const { impactLines } = await import('../src/format.js');
  expect(parse('#/connect')).toEqual({ name: 'connect', tab: 'blocks' });
  expect(parse('#/connect/relays')).toEqual({ name: 'connect', tab: 'relays' });
  expect(parse('#/connect/nope')).toEqual({ name: 'public' });
  expect(impactLines({ known_accounts: 0, block: null })).toEqual(['このサーバーの人は、まだ一人も見かけていません。']);
  const lines = impactLines({
    known_accounts: 12,
    we_follow: { follows: 5, people: 3 },
    they_follow: { follows: 0, people: 0 },
    reports: { open: 1, total: 2 },
    block: { severity: 'silence', reason: 'spam' }
  });
  expect(lines[0]).toBe('もう「目立たなくする」にしています(理由: spam)。');
  expect(lines).toContain('ここの 3 人が、あちらの人をフォローしています(5 件)。');
  expect(lines).toContain('あちらから、ここの人へのフォローはありません。');
  expect(lines).toContain('あちらの人への通報が 2 件あります(うち未処理 1 件)。');
});

test('つながる: api のパス', async () => {
  const f = vi.fn(async () => new Response('[]', { status: 200 }));
  vi.stubGlobal('fetch', f);
  vi.stubGlobal('sessionStorage', { getItem: () => 'tok', setItem() {}, removeItem() {} });
  const { blocks, bubble, mapPeers, relays } = await import('../src/api.js');
  await blocks.impact('Ex.Social');
  await blocks.remove('a.b');
  await bubble.candidates(' foo ');
  await mapPeers.remove('c.d');
  await relays.leave('r1');
  expect(f.mock.calls.map((c) => [c[1]?.method ?? 'GET', c[0]])).toEqual([
    ['GET', '/api/admin/domain_blocks/impact?domain=Ex.Social'],
    ['DELETE', '/api/admin/domain_blocks?domain=a.b'],
    ['GET', '/api/admin/bubble_instances/candidates?q=foo'],
    ['DELETE', '/api/admin/map_peers?domain=c.d'],
    ['DELETE', '/api/admin/relays/r1']
  ]);
});

test('招待コード: hash、リンク、期限の日付', async () => {
  const { inviteLink, endOfDay } = await import('../src/format.js');
  expect(parse('#/invites')).toEqual({ name: 'invites' });
  expect(inviteLink('https://sukhi.social', 'ab c')).toBe('https://sukhi.social/invite/ab%20c');
  expect(inviteLink('', 'x', 'https://here.example')).toBe('https://here.example/invite/x');
  expect(endOfDay('')).toBeNull();
  expect(endOfDay('2027-01-02')).toBe(new Date(2027, 0, 2, 23, 59, 59).toISOString());
});

test('告げる: お知らせの見え方と、絵文字の取り込み', async () => {
  const { announcementState, localToIso, isoToLocal, byCategory, parseEmojiPack } = await import('../src/format.js');
  expect(parse('#/announcements')).toEqual({ name: 'announcements' });
  expect(parse('#/emojis')).toEqual({ name: 'emojis' });
  const now = new Date('2026-12-15T12:00:00Z');
  expect(announcementState({ published: false }, now)).toBe('下書き');
  expect(announcementState({ published: true, starts_at: '2026-12-16T00:00:00Z' }, now)).toBe('まだ始まっていません');
  expect(announcementState({ published: true, ends_at: '2026-12-14T00:00:00Z' }, now)).toBe('終わりました');
  expect(announcementState({ published: true }, now)).toBe('出ています');
  expect(localToIso('')).toBeNull();
  expect(isoToLocal(localToIso('2027-03-04T05:06'))).toBe('2027-03-04T05:06');
  expect(byCategory([{ shortcode: 'a' }, { shortcode: 'b', category: 'Z' }, { shortcode: 'c', category: 'A' }]).map((g) => g.category)).toEqual(['A', 'Z', '']);
  expect(parseEmojiPack('nope')).toBeNull();
  expect(parseEmojiPack('{"emojis": [{"shortcode": "x"}]}')).toEqual([{ shortcode: 'x' }]);
  expect(parseEmojiPack('[1]')).toBeNull();
});

test('様子: 届かない先の一行、残り時間、きょうのことの症状', async () => {
  const { reachLine, etaText, healthSymptoms } = await import('../src/format.js');
  expect(parse('#/health')).toEqual({ name: 'health' });
  const now = new Date('2026-12-15T12:00:00Z');
  expect(reachLine({ retrying: 4, given_up: 1, since: '2026-12-14T10:00:00Z', resting_until: null }, now)).toBe(
    '4 件を送り直しています、1 件はあきらめました(きのうから)。'
  );
  expect(reachLine({ retrying: 2, given_up: 0, resting_until: '2026-12-15T15:00:00Z' }, now)).toBe(
    '2 件を送り直しています。あちらがお休みを知らせています(あと3時間)。'
  );
  expect(etaText(null)).toBe('');
  expect(etaText(30)).toBe('もうすぐ終わります');
  expect(etaText(600)).toBe('あと約10分');
  expect(healthSymptoms([], { running: [], ended: [] })).toEqual([]);
  expect(healthSymptoms(null, null)).toEqual([]);
  expect(
    healthSymptoms([{ host: 'a' }], { running: [{ stale: true }, { stale: false }], ended: [{ state: 'failed' }, { state: 'done' }] })
  ).toEqual([
    '1 か所のサーバーに、投稿が届いていません。',
    '止まっているかもしれない作業が 1 件あります。',
    'きのうから、うまくいかなかった作業が 1 件あります。'
  ]);
});

test('backfill: 数をひとことで。取り終えていない一人ずつの一行', async () => {
  const { backfillSummary, backfillLine } = await import('../src/format.js');
  const now = new Date('2026-12-16T09:00:00+09:00');
  expect(backfillSummary({ done: 0, running: 0, pending: 0, failed: 0, untouched: 0 })).toBe('ほかのサーバーの人は、まだだれもフォローしていません。');
  expect(backfillSummary({ done: 5, running: 0, pending: 0, failed: 0, untouched: 0 })).toBe('フォロー先 5 人とも、過去の投稿を取り終えています。');
  expect(backfillSummary({ done: 40, running: 1, pending: 0, failed: 2, untouched: 3 })).toBe(
    'フォロー先 46 人のうち、40 人は過去の投稿を取り終えました。取れなかった人が 2 人、いま取っている人が 1 人、まだ手を付けていない人が 3 人います。'
  );
  expect(backfillLine({ state: 'failed', attempted_at: '2026-12-15T09:00:00+09:00' }, now)).toBe(
    '取れませんでした(きのう)。サーバーが次に起きたとき、もう一度試します。'
  );
  expect(backfillLine({ state: 'running', mirrored: 12 }, now)).toBe('取っています(12 件まで)。');
  expect(backfillLine({ state: 'running', mirrored: 0 }, now)).toBe('取りはじめたところです。');
  expect(backfillLine({ state: 'untouched' }, now)).toBe('まだ手を付けていません。サーバーが次に起きたときに拾います。');
});

test('Pull Federation の相手: 困っていることと、やりとりの一行', async () => {
  const { pullPeerTrouble, pullPeerLine } = await import('../src/format.js');
  const now = new Date('2026-12-16T09:00:00+09:00');
  const quiet = { host: 'b', counts: {}, notify: null, pull: null, last_at: null };
  expect(pullPeerTrouble(quiet)).toEqual([]);
  expect(pullPeerLine(quiet, now)).toBe('やりとりは、まだわずかです。');

  const busy = {
    host: 'a',
    counts: { notify_sent: 120, stream_served: 40, activities_rejected: 0 },
    notify: { failures: 4, last_error: 'timeout' },
    pull: null,
    last_at: '2026-12-16T08:00:00+09:00'
  };
  expect(pullPeerTrouble(busy)).toEqual(['知らせが 4 回続けて届いていません。そのあいだ、この相手には今までどおり送っています。']);
  expect(pullPeerLine(busy, now)).toBe('知らせを 120 件送り、あちらが 40 回取りに来ました(最後はきょう)。');

  const follower = { host: 'c', counts: { notify_received: 9, activities_rejected: 2 }, notify: null, pull: { failures: 2 } };
  expect(pullPeerTrouble(follower)).toHaveLength(1);
  expect(pullPeerLine(follower, now)).toBe('知らせを 9 件受け取りました。2 件は受け取りを断りました。');
});
