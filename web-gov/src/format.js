// SPDX-License-Identifier: AGPL-3.0-or-later
const WEEK = ['月', '火', '水', '木', '金', '土', '日'];
export const weekdayChar = (n) => WEEK[n - 1] ?? '';
export const weekdayName = (n) => (WEEK[n - 1] ? WEEK[n - 1] + '曜日' : '');

// 482913 → 482 913(読み上げやすいように)
export const receiptText = (r) => String(r).replace(/^(\d{3})(\d{3})$/, '$1 $2');

// きのう / 2日前 など。今日のうちは「きょう」。
export function ago(iso, now = new Date()) {
  const days = Math.floor((now - new Date(iso)) / 86_400_000);
  if (!(days >= 0)) return '';
  return days === 0 ? 'きょう' : days === 1 ? 'きのう' : `${days}日前`;
}

// あと3時間 / あと2日 / 終わっています。分までは言わない。
export function until(iso, now = new Date()) {
  if (!iso) return '';
  const mins = Math.floor((new Date(iso) - now) / 60_000);
  if (!(mins > 0)) return '終わっています';
  if (mins < 60) return `あと${mins}分`;
  if (mins < 24 * 60) return `あと${Math.floor(mins / 60)}時間`;
  return `あと${Math.floor(mins / (24 * 60))}日`;
}

// 制御の確認の結果を、ひとことで。
export function evidenceText(e) {
  if (!e) return 'まだ確かめていません';
  if (e.failure === 'unlinked') return '相手の頁に、この人へのつながりが見つかりません';
  if (e.failure) return `確かめられませんでした(${e.failure})`;
  return e.verified_at ? `確かめました(${ago(e.verified_at)})` : 'まだ確かめていません';
}

// #/applications/482913 → { name: 'read', receipt }
export function parse(hash) {
  const h = hash.replace(/^#/, '');
  const m = h.match(/^\/applications\/([^/]+)$/);
  if (m) return { name: 'read', receipt: decodeURIComponent(m[1]) };
  if (h === '/applications') return { name: 'list' };
  if (h === '/suspensions') return { name: 'suspensions' };
  if (h === '/today') return { name: 'today' };
  if (h === '/reports') return { name: 'reports', status: 'open' };
  if (h === '/reports/resolved') return { name: 'reports', status: 'resolved' };
  if (h === '/feedback') return { name: 'feedback', handled: false };
  if (h === '/feedback/handled') return { name: 'feedback', handled: true };
  if (h === '/accounts') return { name: 'accounts', filter: 'all' };
  if (h === '/accounts/suspended') return { name: 'accounts', filter: 'suspended' };
  if (h === '/accounts/admins') return { name: 'accounts', filter: 'admins' };
  const ac = h.match(/^\/accounts\/id\/([^/]+)$/);
  if (ac) return { name: 'account', id: decodeURIComponent(ac[1]) };
  const c = h.match(/^\/connect(?:\/(blocks|bubble|relays|map))?$/);
  if (c) return { name: 'connect', tab: c[1] ?? 'blocks' };
  if (h === '/invites') return { name: 'invites' };
  if (h === '/announcements') return { name: 'announcements' };
  if (h === '/emojis') return { name: 'emojis' };
  if (h === '/health') return { name: 'health' };
  const r = h.match(/^\/reports\/([^/]+)$/);
  if (r) return { name: 'report', id: decodeURIComponent(r[1]) };
  return { name: 'public' };
}

// 「きょうのこと」の一行: 何が、何件、いちばん古いのはいつ、どこで開くか。
// gov に画面がまだ無いものは、/admin の頁へ(external)。画面がどこにも無いものは href なし。
const KINDS = {
  join_applications: { label: '申し込み', href: '#/applications' },
  reports: { label: '未処理の通報', href: '#/reports' },
  feedback: { label: '読んでいないフィードバック', href: '#/feedback' },
  // ほかのサーバーのお休み(FEP-f799)。することではなく、知らせ。選ぶのは、おかしいと思ったときだけ。
  suspensions: {
    label: '配送をお休みしている相手',
    href: '#/suspensions',
    oldestWord: 'いちばん長いのは',
    oldestTail: 'から',
    note: 'その相手への配送は、明けたら送ります。おかしいと思ったときだけ「ここでは無視する」を選べます。'
  }
};

// 更新の知らせ。数えるものではないので「n 件」は付けない。入れるのは gov ではなく、サーバーの側。
const UPDATE_LABELS = {
  update_available: (v) => (v ? `新しい版 ${v} が来ています` : '新しい版が来ています'),
  rejected: () => '新しい版を入れられず、見送っています',
  error: () => '新しい版を確かめられていません',
  stale: () => '新しい版を確かめる仕組みが止まっています'
};
const UPDATE_NOTE = '入れるのは gov ではなく、サーバーの側の手順です。';

export function todayItem(item, apiBase = '', now = new Date()) {
  if (item.kind === 'update') {
    const say = UPDATE_LABELS[item.state] ?? UPDATE_LABELS.error;
    return { kind: 'update', label: say(item.version), count: null, oldest: '', href: null, external: false, note: UPDATE_NOTE };
  }
  const kind = KINDS[item.kind] ?? { label: item.kind };
  let oldest = item.oldest_at ? ago(item.oldest_at, now) : '';
  if (oldest && kind.oldestTail) oldest += kind.oldestTail;
  let href = kind.href ?? null;
  let external = false;
  if (!href && kind.admin) {
    href = apiBase + kind.admin;
    external = true;
  }
  const out = { kind: item.kind, label: kind.label, count: item.count, oldest, href, external };
  if (kind.note) out.note = kind.note;
  if (kind.oldestWord) out.oldestWord = kind.oldestWord;
  return out;
}

// 投稿の本文(HTML)を、ただの文字に。画面では HTML として描かない(通報された中身なので)。
export function plain(html) {
  if (!html) return '';
  return String(html)
    .replace(/<br\s*\/?>/gi, '\n')
    .replace(/<\/p>\s*<p[^>]*>/gi, '\n\n')
    .replace(/<[^>]*>/g, '')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .replace(/&amp;/g, '&')
    .trim();
}

// 通報は、古いものから(長く出ているものを先に)。
export const oldestFirst = (reports) =>
  [...reports].sort((a, b) => String(a.created_at ?? '').localeCompare(String(b.created_at ?? '')));

// admin_audits の action を、ひとことに。知らないものは、そのまま。
const ACTIONS = {
  account_suspended: 'アカウントを止めました',
  account_unsuspended: '止めるのをやめました',
  instance_blocked: 'サーバーをブロックしました',
  instance_unblocked: 'サーバーのブロックを外しました',
  report_resolved: '通報を解決にしました',
  account_promoted: '管理する人にしました',
  account_demoted: '管理する人から外しました'
};
export const actionText = (a) => ACTIONS[a] ?? a;

// インスタンスのブロックの重さ。severity のことばを、何が起きるかで。
export const SEVERITY = {
  suspend: { label: '切る', what: 'このサーバーとのやりとりを、すべて止めます。フォローも外れます。' },
  silence: { label: '目立たなくする', what: 'フォローしている人には届きますが、公開のタイムラインには出しません。' },
  noop: { label: '記録だけ', what: '何も止めません。理由を残しておくだけです。' }
};
export const severityText = (s) => SEVERITY[s]?.label ?? s;

// ブロックする前に読む「何が切れるか」(/api/admin/domain_blocks/impact)を、文に。
export function impactLines(i) {
  if (!i) return [];
  const lines = [];
  if (i.block) lines.push(`もう「${severityText(i.block.severity)}」にしています${i.block.reason ? `(理由: ${i.block.reason})` : ''}。`);
  if (i.known_accounts === 0) {
    lines.push('このサーバーの人は、まだ一人も見かけていません。');
    return lines;
  }
  lines.push(`このサーバーの人を、${i.known_accounts} 人知っています。`);
  lines.push(
    i.we_follow?.people > 0
      ? `ここの ${i.we_follow.people} 人が、あちらの人をフォローしています(${i.we_follow.follows} 件)。`
      : 'ここの人で、あちらをフォローしている人はいません。'
  );
  lines.push(
    i.they_follow?.people > 0
      ? `ここの ${i.they_follow.people} 人が、あちらからフォローされています(${i.they_follow.follows} 件)。`
      : 'あちらから、ここの人へのフォローはありません。'
  );
  if (i.reports?.total > 0) lines.push(`あちらの人への通報が ${i.reports.total} 件あります(うち未処理 ${i.reports.open} 件)。`);
  return lines;
}

// bubble・地図に載せたサーバーの、届くかどうか。
const REACH = { reachable: '届いています', failing: '届かないことがあります', gone_quiet: '静かになりました', unknown: 'まだ確かめていません' };
export const reachText = (r) => REACH[r] ?? r;

// リレーの返事。
const RELAY = { pending: '返事待ち', accepted: '受け入れられました', rejected: '断られました' };
export const relayText = (s) => RELAY[s] ?? s;

// 招待コード。リンクは、本体のサーバー(api_base)の /invite/:code。
export const inviteLink = (apiBase, code, origin = globalThis.location?.origin ?? '') =>
  `${apiBase || origin}/invite/${encodeURIComponent(code)}`;

const INVITE = { open: '使えます', used_up: '使い切りました', expired: '期限切れ' };
export const inviteState = (s) => INVITE[s] ?? s;

// 「あと何日」の日付(input type=date の値)を、その日の終わり(手元の時刻)の ISO に。
export function endOfDay(date) {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(date ?? '')) return null;
  const [y, m, d] = date.split('-').map(Number);
  return new Date(y, m - 1, d, 23, 59, 59).toISOString();
}

// datetime-local の値(手元の時刻)と ISO を行き来する。空は null。
export function localToIso(v) {
  if (!v) return null;
  const d = new Date(v);
  return Number.isNaN(d.getTime()) ? null : d.toISOString();
}
export function isoToLocal(iso) {
  if (!iso) return '';
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return '';
  const p = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())}T${p(d.getHours())}:${p(d.getMinutes())}`;
}

// お知らせが、いま読む人に見えているか。
export function announcementState(a, now = new Date()) {
  if (!a.published) return '下書き';
  if (a.starts_at && new Date(a.starts_at) > now) return 'まだ始まっていません';
  if (a.ends_at && new Date(a.ends_at) < now) return '終わりました';
  return '出ています';
}

// 絵文字を、カテゴリーごとに。カテゴリーなしは最後に。
export function byCategory(items) {
  const groups = new Map();
  for (const e of items) {
    const k = e.category || '';
    if (!groups.has(k)) groups.set(k, []);
    groups.get(k).push(e);
  }
  return [...groups.entries()]
    .sort(([a], [b]) => (a === '' ? 1 : b === '' ? -1 : a.localeCompare(b)))
    .map(([category, emojis]) => ({ category, emojis }));
}

// 取り込む絵文字の JSON(配列か、{emojis: [...]})を読む。読めなければ null。
export function parseEmojiPack(text) {
  let data;
  try {
    data = JSON.parse(text);
  } catch {
    return null;
  }
  const list = Array.isArray(data) ? data : Array.isArray(data?.emojis) ? data.emojis : null;
  if (!list || list.some((e) => !e || typeof e !== 'object')) return null;
  return list;
}

const EMOJI_ERRORS = {
  invalid_emoji_attributes: '名前か画像のアドレスが、正しくありません'
};
export const emojiErrorText = (e) => EMOJI_ERRORS[e] ?? e;

// 届いていないサーバーの一行(/api/admin/reach の一件)。
export function reachLine(r, now = new Date()) {
  const parts = [];
  if (r.retrying > 0) parts.push(`${r.retrying} 件を送り直しています`);
  if (r.given_up > 0) parts.push(`${r.given_up} 件はあきらめました`);
  let line = parts.join('、') || '遅れています';
  if (r.since) line += `(${ago(r.since, now)}から)`;
  if (r.resting_until && new Date(r.resting_until) > now) line += `。あちらがお休みを知らせています(${until(r.resting_until, now)})`;
  return line + '。';
}

// 残り時間を、おおまかに。
export function etaText(s) {
  if (s == null || !(s >= 0)) return '';
  if (s < 90) return 'もうすぐ終わります';
  if (s < 90 * 60) return `あと約${Math.round(s / 60)}分`;
  if (s < 36 * 3600) return `あと約${Math.round(s / 3600)}時間`;
  return `あと約${Math.round(s / 86400)}日`;
}

// 「きょうのこと」に足す、サーバーの様子(症状だけ)。何もなければ []。
export function healthSymptoms(reach, work) {
  const out = [];
  if (reach?.length) out.push(`${reach.length} か所のサーバーに、投稿が届いていません。`);
  const stale = work?.running?.filter((r) => r.stale).length ?? 0;
  if (stale) out.push(`止まっているかもしれない作業が ${stale} 件あります。`);
  const failed = work?.ended?.filter((r) => r.state === 'failed').length ?? 0;
  if (failed) out.push(`きのうから、うまくいかなかった作業が ${failed} 件あります。`);
  return out;
}

// フォロー先の過去の投稿(backfill)を、ひとことで。c は /api/admin/backfill の counts。
export function backfillSummary(c) {
  if (!c) return '';
  const n = (k) => c[k] ?? 0;
  const total = n('done') + n('running') + n('pending') + n('failed') + n('untouched');
  if (total === 0) return 'ほかのサーバーの人は、まだだれもフォローしていません。';
  if (n('done') === total) return `フォロー先 ${total} 人とも、過去の投稿を取り終えています。`;
  const rest = [];
  if (n('failed')) rest.push(`取れなかった人が ${n('failed')} 人`);
  if (n('running')) rest.push(`いま取っている人が ${n('running')} 人`);
  if (n('pending')) rest.push(`順番を待っている人が ${n('pending')} 人`);
  if (n('untouched')) rest.push(`まだ手を付けていない人が ${n('untouched')} 人`);
  return `フォロー先 ${total} 人のうち、${n('done')} 人は過去の投稿を取り終えました。${rest.join('、')}います。`;
}

// 取り終えていない一人の一行(/api/admin/backfill の unfinished の一件)。
export function backfillLine(a, now = new Date()) {
  switch (a.state) {
    case 'failed':
      return `取れませんでした${a.attempted_at ? `(${ago(a.attempted_at, now)})` : ''}。サーバーが次に起きたとき、もう一度試します。`;
    case 'running':
      return a.mirrored ? `取っています(${a.mirrored} 件まで)。` : '取りはじめたところです。';
    case 'pending':
      return '順番を待っています。';
    default:
      return 'まだ手を付けていません。サーバーが次に起きたときに拾います。';
  }
}

// Pull Federation の相手のうち、いま困っていること。何もなければ []。
export function pullPeerTrouble(p) {
  const out = [];
  if (p.notify?.failures > 0) out.push(`知らせが ${p.notify.failures} 回続けて届いていません。そのあいだ、この相手には今までどおり送っています。`);
  if (p.pull?.failures > 0) out.push(`こちらから取りに行くのが ${p.pull.failures} 回続けてうまくいっていません。間をあけて試し直しています。`);
  return out;
}

// Pull Federation の相手と、何がやりとりされたかの一行(/api/admin/pull_peers の一件)。
export function pullPeerLine(p, now = new Date()) {
  const c = p.counts ?? {};
  const parts = [];
  if (c.notify_sent) parts.push(`知らせを ${c.notify_sent} 件送り`);
  if (c.stream_served) parts.push(`あちらが ${c.stream_served} 回取りに来ました`);
  if (c.notify_received) parts.push(`知らせを ${c.notify_received} 件受け取り`);
  if (c.pull_ok) parts.push(`こちらから ${c.pull_ok} 回取りに行きました`);
  let line = parts.length ? parts.join('、') : 'やりとりは、まだわずかです';
  line = line.replace(/送り$|受け取り$/, (m) => (m === '送り' ? '送りました' : '受け取りました'));
  if (c.activities_rejected) line += `。${c.activities_rejected} 件は受け取りを断りました`;
  if (p.last_at) line += `(最後は${ago(p.last_at, now)})`;
  return line + '。';
}
