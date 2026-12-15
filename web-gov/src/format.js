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
  const r = h.match(/^\/reports\/([^/]+)$/);
  if (r) return { name: 'report', id: decodeURIComponent(r[1]) };
  return { name: 'public' };
}

// 「きょうのこと」の一行: 何が、何件、いちばん古いのはいつ、どこで開くか。
// gov に画面がまだ無いものは、/admin の頁へ(external)。画面がどこにも無いものは href なし。
const KINDS = {
  join_applications: { label: '申し込み', href: '#/applications' },
  reports: { label: '未処理の通報', href: '#/reports' },
  feedback: { label: '読んでいないフィードバック', href: '#/feedback' }
};

export function todayItem(item, apiBase = '', now = new Date()) {
  const kind = KINDS[item.kind] ?? { label: item.kind };
  const oldest = item.oldest_at ? ago(item.oldest_at, now) : '';
  let href = kind.href ?? null;
  let external = false;
  if (!href && kind.admin) {
    href = apiBase + kind.admin;
    external = true;
  }
  return { kind: item.kind, label: kind.label, count: item.count, oldest, href, external };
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
