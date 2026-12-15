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
