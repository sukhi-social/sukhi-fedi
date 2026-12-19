// SPDX-License-Identifier: AGPL-3.0-or-later
// gateway の口(/api/v1/join/info と /api/admin/join_applications*)への、ちいさな道具。
// トークンは、このタブの sessionStorage にだけ置く(閉じれば消える。localStorage には置かない)。

import { config } from './config.js';

const KEY = 'gov.token';
const base = () => config().apiBase;

export const token = {
  get() {
    try {
      return sessionStorage.getItem(KEY) ?? '';
    } catch {
      return '';
    }
  },
  set(v) {
    try {
      v ? sessionStorage.setItem(KEY, v) : sessionStorage.removeItem(KEY);
    } catch {
      // しまえなくても、この画面のあいだは使える。
    }
  }
};

// 失敗は ApiError に。status と、gateway の error ことばを持つ。
export class ApiError extends Error {
  constructor(status, code) {
    super(code);
    this.status = status;
    this.code = code;
  }
}

async function call(method, path, { body, auth } = {}) {
  const headers = {};
  if (body !== undefined) headers['content-type'] = 'application/json';
  if (auth) headers.authorization = `Bearer ${auth}`;
  let res;
  try {
    res = await fetch(base() + path, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) });
  } catch {
    throw new ApiError(0, 'network');
  }
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new ApiError(res.status, data.error ?? `http_${res.status}`);
  return data;
}

// だれでも読める窓口: だれが見ていて、つぎはいつか。取れなければ null(頁は開く)。
export async function info() {
  try {
    return await call('GET', '/api/v1/join/info');
  } catch {
    return null;
  }
}

const admin = (method, path, body) => call(method, `/api/admin/join_applications${path}`, { body, auth: token.get() });
const id = (receipt) => encodeURIComponent(receipt);

export const applications = {
  list: () => admin('GET', ''),
  show: (receipt) => admin('GET', `/${id(receipt)}`),
  welcome: (receipt, note) => admin('POST', `/${id(receipt)}/welcome`, { note }),
  decline: (receipt, reason) => admin('POST', `/${id(receipt)}/decline`, { reason })
};

// 他のサーバーからの「配送のお休み」(FEP-f799)。id は URL なので、パスではなく本文で渡す。
const resting = (method, path, body) => call(method, `/api/admin/delivery_suspensions${path}`, { body, auth: token.get() });

export const suspensions = {
  list: () => resting('GET', ''),
  ignore: (noticeId) => resting('POST', '/ignore', { id: noticeId }),
  unignore: (noticeId) => resting('POST', '/unignore', { id: noticeId })
};

// 「きょうのこと」: 待っていることの種類ごとに、件数といちばん古い日時。何も無ければ []。
export const today = () => call('GET', '/api/admin/today', { auth: token.get() });

// 通報。一覧は status(open / resolved)ごと。詳細には、同じ人への他の通報と、これまでの処置(context)が付く。
const adminCall = (method, path, body) => call(method, path, { body, auth: token.get() });

export const reports = {
  list: (status = 'open') => adminCall('GET', `/api/admin/reports?status=${status === 'resolved' ? 'resolved' : 'open'}&per_page=100`),
  show: (id) => adminCall('GET', `/api/admin/reports/${encodeURIComponent(id)}`),
  resolve: (id) => adminCall('POST', `/api/admin/reports/${encodeURIComponent(id)}/resolve`, {}),
  suspend: (accountId, reason) => adminCall('POST', `/api/admin/accounts/${encodeURIComponent(accountId)}/suspend`, { reason })
};

// フィードバック(使う人が「ここが困った」と送ってきたもの)。読んだら handled にする。
export const feedback = {
  list: (handled = false) => adminCall('GET', `/api/admin/feedback?handled=${handled ? 'true' : 'false'}&per_page=100`),
  handled: (id) => adminCall('POST', `/api/admin/feedback/${encodeURIComponent(id)}/handled`, {})
};

// 利用者。一覧は、絞り(all / suspended / admins)と、ユーザー名の頭で。
// 利用者はこのサーバーの人だけ。「止めている人」だけは、よその人も出す(ここから解くので)。
const FILTERS = { all: 'local=true', suspended: 'suspended=true', admins: 'local=true&is_admin=true' };

export const accounts = {
  list: (filter = 'all', username = '') => {
    const q = ['per_page=100'];
    q.push(FILTERS[filter] ?? FILTERS.all);
    if (username.trim()) q.push(`username=${encodeURIComponent(username.trim())}`);
    return adminCall('GET', `/api/admin/accounts?${q.join('&')}`);
  },
  show: (id) => adminCall('GET', `/api/admin/accounts/${encodeURIComponent(id)}`),
  suspend: (id, reason) => adminCall('POST', `/api/admin/accounts/${encodeURIComponent(id)}/suspend`, { reason }),
  unsuspend: (id) => adminCall('POST', `/api/admin/accounts/${encodeURIComponent(id)}/unsuspend`, {}),
  promote: (id) => adminCall('POST', `/api/admin/accounts/${encodeURIComponent(id)}/promote`, {}),
  demote: (id) => adminCall('POST', `/api/admin/accounts/${encodeURIComponent(id)}/demote`, {})
};

// つながる: インスタンスのブロック、bubble、リレー、地図のピア。
const qd = (d) => `domain=${encodeURIComponent(d)}`;

export const blocks = {
  list: () => adminCall('GET', '/api/admin/domain_blocks?per_page=100'),
  impact: (domain) => adminCall('GET', `/api/admin/domain_blocks/impact?${qd(domain)}`),
  add: (domain, severity, reason) => adminCall('POST', '/api/admin/domain_blocks', { domain, severity, reason }),
  remove: (domain) => adminCall('DELETE', `/api/admin/domain_blocks?${qd(domain)}`)
};

const peerList = (base) => ({
  list: () => adminCall('GET', base),
  candidates: (q = '') => adminCall('GET', `${base}/candidates?q=${encodeURIComponent(q.trim())}`),
  add: (domain) => adminCall('POST', base, { domain }),
  remove: (domain) => adminCall('DELETE', `${base}?${qd(domain)}`)
});

export const bubble = peerList('/api/admin/bubble_instances');
export const mapPeers = peerList('/api/admin/map_peers');

export const relays = {
  list: () => adminCall('GET', '/api/admin/relays'),
  follow: (url) => adminCall('POST', '/api/admin/relays', { url }),
  leave: (id) => adminCall('DELETE', `/api/admin/relays/${encodeURIComponent(id)}`)
};

// 招待コード。新しい 100 件と、作ること。
export const invites = {
  list: () => adminCall('GET', '/api/admin/invite_codes'),
  create: (opts) => adminCall('POST', '/api/admin/invite_codes', opts)
};

// お知らせ。作ると、ふつうはすぐ出る(published: false で下書き)。
export const announcements = {
  list: () => adminCall('GET', '/api/admin/announcements'),
  create: (attrs) => adminCall('POST', '/api/admin/announcements', attrs),
  update: (id, attrs) => adminCall('PUT', `/api/admin/announcements/${encodeURIComponent(id)}`, attrs),
  remove: (id) => adminCall('DELETE', `/api/admin/announcements/${encodeURIComponent(id)}`)
};

// このサーバーの絵文字。取り込みは shortcode ごとの上書き。dryRun で、書かずに確かめるだけ。
export const emojis = {
  list: () => adminCall('GET', '/api/admin/emojis'),
  import: (list, dryRun) => adminCall('POST', '/api/admin/emojis', { emojis: list, dry_run: !!dryRun })
};

// サーバーの様子: 投稿が届いていない先と、走っている作業。
export const reach = () => adminCall('GET', '/api/admin/reach');
export const work = () => adminCall('GET', '/api/admin/work');
// フォロー先の過去の投稿(backfill)の進み具合と、Pull Federation でやりとりしている相手。
export const backfill = () => adminCall('GET', '/api/admin/backfill');
export const pullPeers = () => adminCall('GET', '/api/admin/pull_peers');

// 失敗を、そっと言える一文に。
export function sayError(e) {
  if (!(e instanceof ApiError)) return 'うまくいきませんでした。';
  switch (e.code) {
    case 'network':
      return 'つながりませんでした。すこし待って、もう一度。';
    case 'join_not_found':
      return 'この申し込みは、もうありません(迎えたか、見送ったか、消えたかです)。';
    case 'send_failed':
      return 'メールが出ませんでした。申し込みはそのままです。もう一度ためせます。';
    case 'validation_failed':
      return '長すぎるようです。500 字までに、してください。';
    case 'suspension_not_found':
      return 'このお休みは、もう記録にありません(期限が過ぎて、忘れられたようです)。';
    case 'report_not_found':
      return 'この通報は、見つかりませんでした。';
    case 'account_not_found':
      return 'このアカウントは、もうありません。';
    case 'feedback_not_found':
      return 'このフィードバックは、もうありません。';
    case 'admin_required':
      return 'このトークンの人は、管理する人ではありません。';
    case 'insufficient_scope':
      return 'このトークンには、この操作の力がありません(admin:read と admin:write が要ります)。';
    case 'domain_block_not_found':
      return 'このサーバーは、もうブロックしていません。';
    case 'bubble_instance_not_found':
    case 'map_peer_not_found':
      return 'このサーバーは、もう載っていません。';
    case 'unsafe_url':
      return 'このアドレスには、つなげません(公開された https のアドレスにしてください)。';
    case 'relay_unreachable':
      return 'リレーに、たずねられませんでした。アドレスを確かめてください。';
    case 'relay_no_inbox':
      return 'このアドレスは、リレーではないようです(受け取り口がありません)。';
    case 'already_subscribed':
      return 'このリレーは、もうフォローしています。';
    case 'announcement_not_found':
      return 'このお知らせは、もうありません。';
    case 'emojis_empty':
    case 'emojis_required':
      return '取り込む絵文字が、ありませんでした。';
    case 'too_many':
      return '一度に取り込めるのは 2000 個までです。分けてください。';
    case 'rate_limited':
      return 'すこし多いようです。待ってから、もう一度。';
  }
  if (e.status === 401) return 'トークンが、合いませんでした。';
  if (e.status === 503) return 'いま、gateway につながっていません。';
  return 'うまくいきませんでした。';
}
