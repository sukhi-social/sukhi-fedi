// SPDX-License-Identifier: AGPL-3.0-or-later
// スクショのための、にせのサーバ。
//
// gateway は立てない ── Playwright の route が `/api/...` を途中で
// 受け取って、ここに書いてある固定のデータを返す。時計も止めてある
// ので、何度撮っても同じ絵になる(差分で見られる)。
//
// **中身は ja と ko の両方が要る。** これは i18n を目で見るための道具
// なので、日本語しか無いデータだと、いちばん見たいところが見えない。
// 書く人を三人にして、一人は韓国語で書いている ── どちらの言語で開いて
// も「訳される画面」と「訳されない中身」が分かれて見える。
//
// 知らない口が来たら空を返しつつ名前を控える(run.mjs が最後に出す)
// ── 空っぽの絵に気づかないまま docs に貼らないように。

// 絵を撮るときは、時計を止めて同じ絵にする(run.mjs が page.clock で止める)。
// 本物のブラウザに出す偽サーバ(api-server.mjs)は、止められない時計の
// ほうに合わせる ── 起動の時刻を SUKHI_MOCK_NOW で渡すと、「何分前」が
// 起動したときを基準に並ぶ。
export const NOW = process.env.SUKHI_MOCK_NOW
  ? new Date(process.env.SUKHI_MOCK_NOW)
  : new Date('2026-08-28T12:00:00+09:00');

const ago = (mins) => new Date(NOW.getTime() - mins * 60_000).toISOString();

// ── 人 ────────────────────────────────────────────────────────────

const account = (id, acct, display, note, extra = {}) => ({
  id,
  username: acct.split('@')[0],
  acct,
  display_name: display,
  emojis: [],
  // build/ に在るもの。`/static/...` は本番のサーバが付ける前置きで、
  // 素の build には無い ── 割れた絵をドキュメントに貼らないように。
  avatar: '/avatar-default.svg',
  avatar_static: '/avatar-default.svg',
  header: null,
  header_static: null,
  url: `https://sukhi.f3liz.casa/@${acct}`,
  note,
  locked: false,
  bot: false,
  created_at: ago(60 * 24 * 400),
  followers_count: 84,
  following_count: 61,
  statuses_count: 512,
  fields: [],
  ...extra
});

export const ME = account('1', 'kuro', 'くろ', '<p>お茶と、古い本。ここの管理人です。</p>', {
  followers_count: 132,
  fields: [{ name: 'blog', value: '<a href="https://blog.atfedi.de">blog.atfedi.de</a>', verified_at: ago(60) }]
});
const NABI = account('2', 'nabi', '나비', '<p>부산에서. 디저트를 찾아다녀요.</p>', { followers_count: 47 });
const HINA = account('3', 'hinata@natadeco.com', 'ひなた', '<p>となりの星から来ました。</p>', {
  followers_count: 210
});

export const PEOPLE = [ME, NABI, HINA];

// ── 投稿 ──────────────────────────────────────────────────────────

const status = (id, who, content, mins, extra = {}) => ({
  id,
  created_at: ago(mins),
  content,
  emojis: [],
  spoiler_text: '',
  sensitive: false,
  visibility: 'public',
  in_reply_to_id: null,
  in_reply_to_account_id: null,
  account: who,
  media_attachments: [],
  tags: [],
  url: `https://sukhi.f3liz.casa/@${who.acct}/${id}`,
  reactions: [],
  favourited: false,
  favourites_count: 0,
  reblogged: false,
  reblogs_count: 0,
  bookmarked: false,
  poll: null,
  card: null,
  ...extra
});

const EMOJI_SVG = (c) => `data:image/svg+xml;utf8,${encodeURIComponent(`<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'><text x='12' y='18' font-size='18' text-anchor='middle'>${c}</text></svg>`)}`;

const S1 = status('1001', ME, '<p>ほうじ茶を、はじめて自分で焙じました。台所じゅうがいい匂いです。</p>', 35, {
  favourites_count: 4,
  reblogs_count: 1,
  reactions: [
    { name: '🍵', count: 3, me: false },
    { name: '☺️', count: 1, me: true }
  ],
  tags: [{ name: 'ochado', url: 'https://sukhi.f3liz.casa/tags/ochado' }]
});

const S2 = status('1002', NABI, '<p>영도에서 커피. 바다가 보이는 자리에 앉았어요.</p>', 120, {
  favourited: true,
  favourites_count: 2
});

const S3 = status('1003', HINA, '<p>みなさん、今日はあたたかいものに出会えましたか。</p>', 300, {
  reblogs_count: 3,
  poll: {
    id: 'p1', expires_at: null, expired: false, multiple: false, votes_count: 5, voters_count: 5, voted: false, own_votes: [],
    options: [{ title: 'お茶', votes_count: 3 }, { title: 'スープ', votes_count: 1 }, { title: 'ひなたぼっこ', votes_count: 1 }]
  }
});

// 引用と、たたまれたもの(CW)。どちらも画面の形が変わるので、一枚ずつ。
const S4 = status('1004', NABI, '<p>이 글, 좋았어요.</p>', 400, { quote: S1 });
const S5 = status('1005', ME, '<p>庭に、蜂がたくさん来ていました。</p>', 700, {
  spoiler_text: '虫の話',
  sensitive: true
});

// ブースト(包むほうの account がブーストした人)。
const S6 = status('1006', ME, '', 800, { reblog: S3 });

const ARTICLE = status(
  '2001',
  HINA,
  '<h2>板をつくるということ</h2><p>掲示板は、タイムライン とちがって「場所」があります。' +
    'その場所に、名前と、説明と、はじめの一枚が要ります。</p><p>ここでは、それをデコと呼んでいます。</p>',
  60 * 26,
  { title: '板をつくるということ' }
);

// 自分の記事。題は本文に折りこまれていない(自分で書いたものは、題を別に持つ)。
const ARTICLE_MINE = status(
  '2002',
  ME,
  '<p>台所じゅうがいい匂いになった。茶葉を乾いた鍋に広げて、弱い火で、ゆっくり混ぜる。</p>' +
    '<h2>火のこと</h2><p>強くすると、すぐ焦げる。弱いほうが、色が変わるのを待てる。</p>',
  90,
  { title: 'ほうじ茶を、はじめて自分で焙じた日' }
);

// 本文の字で、言語を付ける(Mastodon の status.language のかわり)。
for (const s of [S1, S2, S3, S4, S5, S6]) {
  const text = String(s.content ?? '');
  s.language = /[가-힣]/.test(text) ? 'ko' : /[ぁ-んァ-ン一-龠]/.test(text) ? 'ja' : 'en';
}
export const HOME = [S1, S2, S3, S4, S5, S6];
export const CONTEXT = {
  ancestors: [],
  descendants: [
    status('1101', HINA, '<p>いい匂いのする失敗なら、何度でもしたいですね。</p>', 20, {
      in_reply_to_id: '1002',
      in_reply_to_account_id: '2'
    }),
    status('1102', ME, '<p>볶는 정도는 어느 정도였어요?</p>', 8, {
      in_reply_to_id: '1002',
      in_reply_to_account_id: '2'
    })
  ]
};

// ── 通知・会話・その他 ────────────────────────────────────────────

export const NOTIFICATIONS = [
  { id: '9001', type: 'mention', created_at: ago(12), account: NABI, status: S2 },
  { id: '9002', type: 'favourite', created_at: ago(60), account: HINA, status: S1 },
  { id: '9003', type: 'follow', created_at: ago(200), account: NABI, status: null },
  { id: '9004', type: 'reblog', created_at: ago(400), account: HINA, status: S1 },
  { id: '9005', type: 'follow_request', created_at: ago(20), account: HINA, status: null }
];

const DM = (id, who, content, mins) =>
  status(id, who, content, mins, { visibility: 'direct' });

export const CONVERSATIONS = [
  {
    id: 'c1',
    unread: true,
    accounts: [NABI],
    last_status: DM('3002', NABI, '<p>내일 시간 괜찮으세요?</p>', 18)
  },
  {
    id: 'c2',
    unread: false,
    accounts: [HINA],
    last_status: DM('3010', HINA, '<p>ありがとうございました。</p>', 60 * 20)
  }
];

// gateway と同じ、新しい順。
export const CONVERSATION_STATUSES = [
  DM('3002', NABI, '<p>@kuro 내일 시간 괜찮으세요?</p>', 18),
  DM('3001', ME, '<p>@nabi こんばんは。あしたのこと、決めましょうか。</p>', 40)
];

// クリップ(自分あて DM)。ピンは既存のリアクション機構を借りている。
export const CLIP_CONVERSATIONS = [{ id: 'c0', unread: false, accounts: [], last_status: null }];

// クリップの、はじめの四件(古い順)。api-server が覚えて、書く・ピン・探す・もっと読む を、行って帰って試せるようにする。
// 頭の「@kuro」は、h-card の形のものと、むき出しの文字のものを一件ずつ ── どちらも外れるか、見るため。
const AT_ME = '<span class="h-card"><a href="https://sukhi.f3liz.casa/@kuro" class="u-url mention">@<span>kuro</span></a></span>';
const PICTURE = `data:image/svg+xml;utf8,${encodeURIComponent("<svg xmlns='http://www.w3.org/2000/svg' width='160' height='120' viewBox='0 0 160 120'><rect width='160' height='120' fill='#e8d9c4'/><circle cx='80' cy='64' r='34' fill='#b5651d'/><rect x='72' y='20' width='16' height='16' rx='4' fill='#7a4a1a'/></svg>")}`;

export const clipStatus = (id, content, mins, extra = {}) => status(id, ME, content, mins, { visibility: 'direct', ...extra });
export const CLIP_SEED = () => [
  clipStatus('4001', `<p>${AT_ME} https://example.com/tea-roasting あとで読む</p>`, 60 * 24 * 3),
  clipStatus('4002', '<p>@kuro ほうじ茶: 弱火で十分、色が変わるまで待つ</p>', 60 * 24 * 2, {
    reactions: [{ name: '📌', count: 1, me: true }]
  }),
  clipStatus('4003', `<p>${AT_ME} 急須の写真</p>`, 60 * 24, {
    media_attachments: [{ id: 'a1', type: 'image', url: PICTURE, preview_url: PICTURE, description: '湯気の立つ急須', filename: 'teapot.svg' }],
    reactions: [{ name: '☺️', count: 1, me: true }]
  }),
  clipStatus('4004', `<p>${AT_ME}</p>`, 180, {
    media_attachments: [{ id: 'a2', type: 'unknown', url: 'http://localhost/uploads/a2', preview_url: null, description: null, filename: 'recipe.pdf' }]
  })
];

export const LISTS = [
  {
    id: '1',
    title: 'お茶の人',
    replies_policy: 'list',
    exclusive: false,
    filter_only_media: false,
    filter_hide_boosts: false,
    filter_hide_sensitive: false,
    filter_keyword: '',
    filter_replies: 'all'
  },
  {
    id: '2',
    title: '조용한 사람들',
    replies_policy: 'followed',
    exclusive: true,
    filter_only_media: false,
    filter_hide_boosts: true,
    filter_hide_sensitive: false,
    filter_keyword: '',
    filter_replies: 'to_me'
  }
];

export const ANNOUNCEMENTS = [
  {
    id: 'a1',
    content: '<p>8/30(日)の午前に、しずかな時間をとってお手入れをします。少しのあいだ止まります。</p>',
    starts_at: null,
    ends_at: null,
    published_at: ago(60 * 5),
    read: false
  }
];

export const MAP = {
  at: NOW.toISOString(),
  streams: {
    outbox: { seq: 128_401, held: 0 },
    outbox_dlq: { seq: 12, held: 2 },
    events: { seq: 51_233, held: 0 }
  },
  notes_24h: { local: 34, remote: 1_208 },
  deliveries_24h: 892,
  peers: [
    { domain: 'natadeco.com', notes_24h: 210 },
    { domain: 'hackers.pub', notes_24h: 96 },
    { domain: 'mastodon.social', notes_24h: 61 },
    { domain: 'misskey.io', notes_24h: 24 }
  ]
};

const AUTH_STATE = {
  manageable: true,
  acct: ME.acct,
  email: 'kuro@example.com',
  email_verified: true,
  has_password: false,
  totp_enabled: true,
  totp_pending: false,
  passkeys: [
    { id: 1, nickname: 'MacBook', created_at: ago(60 * 24 * 40), last_used_at: ago(60 * 3) },
    { id: 2, nickname: null, created_at: ago(60 * 24 * 9), last_used_at: null }
  ]
};

const TERMS_HTML =
  '<h1>利用規約</h1><p>ここは、しずかに過ごすための場所です。' +
  '書いたものは、あなたのものです。</p><h2>やめてほしいこと</h2>' +
  '<p>だれかを傷つけること。</p>';

// ── 口ごとの返事 ──────────────────────────────────────────────────

const statusById = (id) => [...HOME, ARTICLE, ARTICLE_MINE].find((s) => s.id === id) ?? S1;

// 押したあとの姿。数も、ひとつ動かす。
const PRESS = {
  favourite: { favourited: true, favourites_count: +1 },
  unfavourite: { favourited: false, favourites_count: -1 },
  reblog: { reblogged: true, reblogs_count: +1 },
  unreblog: { reblogged: false, reblogs_count: -1 },
  bookmark: { bookmarked: true },
  unbookmark: { bookmarked: false },
  pin: { pinned: true },
  unpin: { pinned: false }
};

function pressed(s, verb) {
  const next = { ...s };
  for (const [key, to] of Object.entries(PRESS[verb])) {
    next[key] = typeof to === 'number' ? Math.max(0, (s[key] ?? 0) + to) : to;
  }
  return next;
}

const ROUTES = [
  ['/api/v1/accounts/verify_credentials', () => ({ ...ME, source: { note: 'お茶と、古い本。', fields: [] } })],
  ['/api/v1/accounts/migration', () => ({ aliases: ['https://old.example/users/kuro'], moved_to: null })],
  ['/api/v1/accounts/lookup', () => ME],
  ['/api/v1/accounts/search', () => [NABI, HINA]],
  [/^\/api\/v1\/accounts\/([^/]+)\/lists$/, () => [LISTS[0]]],
  ['/api/v1/accounts/relationships', () =>
    PEOPLE.map((p) => ({ id: p.id, following: p.id !== '1', followed_by: true, requested: false }))],
  [/^\/api\/v1\/accounts\/([^/]+)\/statuses$/, () => HOME.slice(0, 4)],
  [/^\/api\/v1\/accounts\/([^/]+)\/(followers|following)$/, () => PEOPLE],
  [/^\/api\/v1\/accounts\/([^/]+)$/, (m) => PEOPLE.find((p) => p.id === m[1]) ?? ME],
  ['/api/v1/announcements', () => ANNOUNCEMENTS],
  [/^\/api\/v1\/announcements\/[^/]+\/dismiss$/, () => ({})],
  ['/api/v1/feedback', () => ({ id: 'f1' })],
  ['/api/v1/custom_emojis', () => [
    { shortcode: 'tea', url: EMOJI_SVG('🍵'), static_url: EMOJI_SVG('🍵'), category: 'くらし', visible_in_picker: true, author: 'おちゃ工房', license: 'https://example.com/terms' },
    { shortcode: 'cat', url: EMOJI_SVG('🐈'), static_url: EMOJI_SVG('🐈'), category: 'くらし', visible_in_picker: true },
    { shortcode: 'quiet', url: EMOJI_SVG('🤫'), static_url: EMOJI_SVG('🤫'), category: null, visible_in_picker: false, author: 'かくれ工房', license: 'HTTPS://example.com/quiet' },
    { shortcode: 'star', url: EMOJI_SVG('⭐'), static_url: EMOJI_SVG('⭐'), category: null, visible_in_picker: true }
  ]],
  ['/api/v1/follow_invites', () => [{ code: 'warm-code' }]],
  ['/api/v1/follow_requests', () => [NABI]],
  [/^\/api\/v1\/follow_requests\/[^/]+\/(authorize|reject)$/, () => ({ id: '1', following: false, followed_by: true, requested: false })],
  [/^\/api\/v1\/notifications\/[^/]+\/dismiss$/, () => ({})],
  ['/api/v1/blocks', () => [NABI]],
  // ミュート・ブロックは、押した後の関係で返る(プロフィールの「…」が、その姿で組みなおされる)。
  [/^\/api\/v1\/accounts\/([^/]+)\/(mute|unmute|block|unblock)$/, (m) => ({
    id: m[1], following: false, followed_by: false, requested: false, muting: m[2] === 'mute', blocking: m[2] === 'block'
  })],
  ['/api/v1/mutes', () => [HINA]],
  ['/api/v1/bookmarks', () => [S1, S3]],
  ['/api/v1/favourites', () => [S2]],
  ['/api/v1/conversations', () => CONVERSATIONS],
  [/^\/api\/v1\/conversations\/([^/]+)\/statuses$/, () => CONVERSATION_STATUSES],
  [/^\/api\/v1\/polls\/([^/]+)\/votes$/, (m) => ({
    id: m[1], expires_at: null, expired: false, multiple: false, votes_count: 6, voters_count: 6, voted: true, own_votes: [1],
    options: [{ title: 'お茶', votes_count: 3 }, { title: 'スープ', votes_count: 2 }, { title: 'ひなたぼっこ', votes_count: 1 }]
  })],
  ['/api/v1/lists', () => LISTS],
  // 全員を入れると、どの投稿にもリストの札が付いて「そういう画面」に
  // 見えてしまう。一人だけ入れて、札が付く人と付かない人を並べる。
  [/^\/api\/v1\/lists\/([^/]+)\/accounts$/, () => [NABI]],
  [/^\/api\/v1\/lists\/([^/]+)$/, (m) => LISTS.find((l) => l.id === m[1]) ?? LISTS[0]],
  ['/api/v1/notifications', () => NOTIFICATIONS],
  [/^\/api\/v1\/timelines\/(home|public)$/, () => HOME],
  [/^\/api\/v1\/timelines\/(tag|list)\/[^/]+$/, () => HOME.slice(0, 3)],
  [/^\/api\/v1\/statuses\/([^/]+)\/context$/, () => CONTEXT],
  // ☆ や 🔁 を押したら、その投稿が「押した後の姿」で返る。
  // 返事が空だと、画面は押す前に戻ってしまい、壊れて見える。
  [/^\/api\/v1\/statuses\/([^/]+)\/(favourite|unfavourite|reblog|unreblog|bookmark|unbookmark|pin|unpin)$/, (m) =>
    pressed(statusById(m[1]), m[2])],
  [/^\/api\/v1\/statuses\/([^/]+)$/, (m) => statusById(m[1])],
  // 投稿は、書いたものではなく、決まった一件が返る(中身は見ない)。
  ['/api/v1/statuses', () => status('9100', ME, '<p>(mock) 投稿を受け取りました。</p>', 0)],
  ['/api/i/notes/drafts', () => NO_CONTENT],
  // 「読んだ」は、その会話そのものを返す ── ページはこの返り値を
  // 会話として持つので、空の {} を返すと相手の名前で落ちる。
  [/^\/api\/v1\/conversations\/([^/]+)\/read$/, (m) =>
    CONVERSATIONS.find((c) => c.id === m[1]) ?? CLIP_CONVERSATIONS[0]],
  ['/api/v1/push/subscription', () => null],
  ['/api/v2/search', () => ({ accounts: [NABI, HINA], hashtags: [{ name: 'ochado', url: '' }], statuses: [S1] })],
  ['/api/v2/instance', () => ({
    domain: 'sukhi.f3liz.casa',
    title: 'sukhi.f3liz.casa',
    description: 'しずかな星。',
    // 鍵は Web Push の仕様書にある見本(本物ではない)。鳴らす種類は gateway が決める(WebPush.direct_types/0)。
    configuration: {
      vapid: { public_key: 'BEl62iUYgUivxIkv69yViEuiBIa-Ib9-SkvMeAtA3LFgDzkrxZJjSgSnfckjBJuBkr3qBUYIHBQFLXYp5Nksh8U' },
      direct_types: ['mention', 'follow_request'],
      translation: { enabled: true }
    },
    registrations: { enabled: true, approval_required: true }
  })],
  ['/api/map', () => MAP],
  [/^\/api\/v1\/invite\/[^/]+$/, (m) => /\/dead$/.test(m[0]) ? ({ valid: false, reason: 'invalid' }) : ({
    valid: true,
    issuer_handle: '@hinata@natadeco.com',
    issuer_display_name: 'ひなた'
  })],
  ['/auth/state', () => AUTH_STATE],
  ['/settings/sessions', () => ({
    sessions: [
      { id: '1', current: true, user_agent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:130.0) Gecko/20100101 Firefox/130.0', ip: '203.0.113.7', last_seen_at: ago(2) },
      { id: '2', current: false, user_agent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1', ip: '203.0.113.9', last_seen_at: ago(60 * 30) }
    ]
  })],
  ['/login/email/request', () => ({ ok: true })],
  ['/login/email', () => ({ ok: true })],
  ['/login/passkey/options', () => ({ ref: 'r1', publicKey: { challenge: 'AAAA', rpId: 'localhost', userVerification: 'required', timeout: 60000 } })],
  ['/login/passkey', () => ({ ok: true })],
  ['/login', () => ({ ok: true })],
  ['/signup/email/request', () => ({ ok: true })],
  ['/signup/email/confirm', () => ({ email_proof: 'mock-proof' })],
  ['/signup/session', () => ({ ok: true })],
  ['/oauth/token', () => ({ access_token: 'mock', scope: 'read write push', created_at: 0 })],
  // アプリ登録(client.ts)と加入(POST /api/v1/accounts)。/check のあとで通る。
  ['/api/v1/apps', () => ({ client_id: 'mock', client_secret: 'mock' })],
  ['/api/v1/accounts', () => ({ access_token: 'mock', scope: 'read write push', created_at: 0 })]
];

// 「中身は無い」と答える印。`getServerDraft` は 204 を「下書きはまだ
// 無い」と読むので、空の配列を返すと `.text.trim()` で落ちる ── 空を
// 返すのと、無いと答えるのは、違うことだった(2026-08-28 に踏んだ)。
export const NO_CONTENT = Symbol('no-content');

// SSE / WebTransport。開きっぱなしの口は、絵が「まだ読み込み中」で
// 固まる原因になる ── `retry` を一日にして、ブラウザに繋ぎ直させない。
const STREAM_BODY = 'retry: 86400000\n\n';

export function isApiPath(pathname, method) {
  // `/login` と `/settings/password` は同じ綴りで二つある ── GET は
  // ページ(絵に撮る相手)、POST は口(返事を作る相手)。
  // `/settings/cleanup` も同じ ── ページはそれ自身、口は `/preview` `/execute`。
  if (pathname === '/login' || pathname === '/settings/password') return method === 'POST';
  return (
    pathname.startsWith('/api/') ||
    pathname === '/auth/state' ||
    pathname.startsWith('/oauth/') ||
    pathname.startsWith('/login/') ||
    pathname.startsWith('/signup/email/') ||
    pathname === '/signup/session' ||
    pathname.startsWith('/settings/sessions') ||
    pathname.startsWith('/settings/passkeys') ||
    pathname.startsWith('/settings/reauth') ||
    pathname.startsWith('/settings/cleanup/') ||
    pathname.startsWith('/terms') ||
    pathname.startsWith('/privacy')
  );
}

function answer(pathname) {
  for (const [pat, make] of ROUTES) {
    if (typeof pat === 'string') {
      if (pathname === pat) return make();
    } else {
      const m = pathname.match(pat);
      if (m) return make(m);
    }
  }
  return undefined;
}

// 返事を決めるのは、ここ一か所。Playwright の route(installMocks)も、
// 本物の HTTP サーバ(api-server.mjs)も、これを呼ぶ ── どちらにも
// 同じデータと同じ形の返事が出る。
//
//   null              … この口はモックのものではない(素通し / 404)
//   { status, contentType, body, keepOpen?, unknown? }
//     keepOpen = 開いたまま保つべき口(SSE)。unknown = 返事を用意していない口(空で返した)
export function respond(pathname, method) {
  if (!isApiPath(pathname, method)) return null;

  if (pathname.startsWith('/api/v1/streaming') || pathname === '/api/wt') {
    return { status: 200, contentType: 'text/event-stream', body: STREAM_BODY, keepOpen: true };
  }
  if (pathname.startsWith('/terms') || pathname.startsWith('/privacy')) {
    return { status: 200, contentType: 'text/html; charset=utf-8', body: TERMS_HTML };
  }

  const body = answer(pathname);
  if (body === NO_CONTENT) return { status: 204, contentType: undefined, body: '' };
  if (body === undefined) {
    return { status: 200, contentType: 'application/json', body: '[]', unknown: true };
  }
  return { status: 200, contentType: 'application/json', body: JSON.stringify(body) };
}

export async function installMocks(page, opts, unknown) {
  await page.clock.setFixedTime(NOW);

  await page.addInitScript(
    ({ locale, signedIn }) => {
      localStorage.setItem('sukhi.locale', locale);
      if (signedIn) {
        localStorage.setItem(
          'sf.token',
          JSON.stringify({ access_token: 'mock', scope: 'read write push', created_at: 0 })
        );
      } else {
        localStorage.removeItem('sf.token');
      }
    },
    { locale: opts.lang, signedIn: opts.signedIn !== false }
  );

  // 下書きなど、ページの手前で置いておくもの。
  if (opts.seed) {
    await page.addInitScript((seed) => {
      for (const [k, v] of Object.entries(seed)) sessionStorage.setItem(k, v);
    }, opts.seed);
  }

  // streaming は WebSocket なので `page.route` では拾えない(あちらは
  // HTTP だけ)。素通しにすると静的サーバが index.html を 200 で返して
  // handshake が壊れ、アプリが繋ぎ直しつづけて画面が落ち着かない
  // ── ここで受けて、開いたまま黙っている(いちばん静かな「繋がって
  // いる」)。
  await page.routeWebSocket(/\/api\/v1\/streaming/, () => {});

  await page.route(
    (url) => isApiPath(url.pathname, 'POST') || isApiPath(url.pathname, 'GET'),
    async (route) => {
      const req = route.request();
      const pathname = new URL(req.url()).pathname;
      const out = respond(pathname, req.method());
      if (!out) return route.continue();
      if (out.unknown) unknown?.add(`${req.method()} ${pathname}`);
      // route.fulfill は応答を閉じるしかない(開いたままの SSE は api-server.mjs のほう)。
      return route.fulfill({ status: out.status, contentType: out.contentType, body: out.body });
    }
  );
}
