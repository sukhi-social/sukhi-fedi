// SPDX-License-Identifier: AGPL-3.0-or-later
// 郵便局の、預かりもの。
//
// SPA では、アクセストークンをブラウザの localStorage に持っていた。MPA では、ブラウザには
// 乱数の札(sukhi_sid)だけを渡し、トークンはここ(サーバ)に置く。XSS があっても、盗めるのは札。
//
// 置き場は、メモリ + data/sessions.json(すこし待ってから書く)。再起動しても、入ったまま。

import { randomBytes } from 'node:crypto';
import { readFileSync, writeFileSync, mkdirSync, renameSync } from 'node:fs';
import { config } from './config.ts';
import type { Account, TokenSet } from './types.ts';

export type JoinDraft = { email: string; call_name: string; found: string; hope: string };

// 一つのアカウントの、預かりもの。いま使っているアカウントのぶんは Session の上に、そのほかは `others` に、同じ形で置く。
// 切り替えは、この二つを入れ替えるだけ(seatOf / sit)── 頁の側は、いつも `session.token` と `session.me` だけを見ればいい。
export type Seat = Pick<Session, 'token' | 'me' | 'meAt' | 'pending' | 'emailOk'> & { token: TokenSet };

// ひとつのブラウザで持てるアカウントの数。gateway の cookie(session_token と、ほか 7 つ)に合わせる。
export const MAX_ACCOUNTS = 8;

export type Session = {
  id: string;
  token?: TokenSet;
  // verify_credentials のひかえ。ナビのアバターと「これは自分の投稿か」、翻訳の設定などに使う。
  // 別の端末・別のタブ(= 別の session)で変えた設定が届くよう、meAt から config.meTtlMs を過ぎたら引きなおす(http.ts の ctx.me)。
  me?: Account;
  meAt?: number;
  oauthState?: string;
  // anubis の関所(/check)を通ったあとの行き先。ここに無い人が /check に来ても、何も始まらない。
  // メールのコードを送るのも、この関所の後(元の web の「メールは Anubis の後」)。
  check?:
    | { intent: 'login' }
    | { intent: 'login-email'; email: string }
    | { intent: 'signup'; username: string; email: string; invite: string; proof?: string }
    | { intent: 'join'; draft: JoinDraft };
  // 入会の申し込み(docs/JOIN.md)の、書きかけ。送る前の入力を、エラーで戻したとき埋めるため。
  joinDraft?: JoinDraft;
  // 送った申し込み。claim は、申し込んだこのブラウザだけが持つ鍵(「受け取りましたか」に答えられるのは、ここから)。
  join?: { claim: string; receipt: string; email: string; weekday: number; daysAfter: number; confirmed?: boolean };
  // 加入のやりかけ。/signup に戻ったとき、入力を埋めるため(同意は埋めない)。
  signupDraft?: { username: string; email: string; invite: string };
  // 迎えのメールの入場リンク(/welcome/:key)から来た人の鍵。URL には残さず、ここに預けて /signup で使う(一度きり・14日)。
  entry?: string;
  // 殻(Android アプリ)からのログイン受け渡し。/_app/login が置き、/_app/login/confirm が使う。
  handoff?: { challenge: string; state: string; nonce: string; at: number };
  // ログイン後に戻る先(/oauth/authorize から弾かれて来たとき)。
  next?: string;
  // 次の一枚の頁にだけ見せる、ひとこと。
  flash?: { kind: 'notice' | 'error'; text: string };
  // 預かっている予約投稿の「手元のひかえ」。gateway が一覧を返さないときの代わり。
  pending?: { id: string; text: string; at: string }[];
  // メールの確認が済んでいる、と一度わかったら立てる(nudge.ts)。済んだ人に、頁ごとに gateway へ聞かないため。
  emailOk?: true;
  // このブラウザで入っている、いま使っていないアカウント(マルチアカウント)。新しく入ったものが先。
  others?: Seat[];
};

const file = `${config.dataDir}sessions.json`;
const sessions = new Map<string, Session>();

try {
  const saved = JSON.parse(readFileSync(file, 'utf8')) as Session[];
  for (const s of saved) sessions.set(s.id, s);
} catch {
  // はじめて、または読めなかった。空から。
}

let timer: ReturnType<typeof setTimeout> | null = null;
function persist(): void {
  if (timer) return;
  timer = setTimeout(() => {
    timer = null;
    try {
      mkdirSync(config.dataDir, { recursive: true });
      const tmp = `${file}.tmp`;
      writeFileSync(tmp, JSON.stringify([...sessions.values()]), { mode: 0o600 });
      renameSync(tmp, file);
    } catch {
      // 書けなくても、メモリの中では続く。
    }
  }, 500);
  timer.unref();
}

export function getSession(id: string | undefined): Session | undefined {
  return id ? sessions.get(id) : undefined;
}

export function createSession(): Session {
  const s: Session = { id: randomBytes(24).toString('base64url') };
  sessions.set(s.id, s);
  persist();
  return s;
}

export function saveSession(s: Session): void {
  sessions.set(s.id, s);
  persist();
}

// 手元の「自分」を置きかえる。置く場所はここ一か所 ── 時刻を一緒に覚えるため。
// `forToken` は、引きはじめたときのトークン(呼び元が、送る前に取っておく)。引いているあいだにアカウントが替わっていたら、
// いまの人には置かない(その人が、まだ控えにいれば、そちらに置く)。トークンは refresh でも同じもの(replaceToken)。
export function setMe(s: Session, me: Account, forToken: TokenSet | undefined): void {
  if (!forToken) return;
  const seat = s.token === forToken ? s : s.others?.find((o) => o.token === forToken);
  if (!seat) return;
  seat.me = me;
  seat.meAt = Date.now();
  saveSession(s);
}

// ── マルチアカウント ────────────────────────────────────────────
// 入れ替えは、ここ一か所。頁の側は、いつも上の段(token, me, …)だけを見る。

const SEAT_KEYS = ['token', 'me', 'meAt', 'pending', 'emailOk'] as const;

function seatOf(s: Session): Seat | undefined {
  if (!s.token) return undefined;
  return { token: s.token, me: s.me, meAt: s.meAt, pending: s.pending, emailOk: s.emailOk };
}

function sit(s: Session, seat: Seat | undefined): void {
  for (const k of SEAT_KEYS) delete s[k];
  if (seat) Object.assign(s, seat);
}

// 新しく入ったアカウントを、上の段に。いま使っているものがあれば、控えにまわす(消さない)。
export function seatNew(s: Session, token: TokenSet): void {
  const seat = seatOf(s);
  if (seat) s.others = [seat, ...(s.others ?? [])];
  sit(s, { token });
  saveSession(s);
}

// 上の段の人が控えにもいたら(同じアカウントで、もう一度入った)、控えのほうを外して返す ── 呼び元が、そのトークンを返す。
// 多すぎる控えも、古いほうから外す。上の段の「自分」が分かってから(ctx.me のあと)呼ぶ。
export function settle(s: Session): Seat[] {
  const others = s.others ?? [];
  const dup = s.me ? others.filter((o) => o.me?.id === s.me!.id) : [];
  let kept = others.filter((o) => !dup.includes(o));
  const over = kept.slice(MAX_ACCOUNTS - 1);
  kept = kept.slice(0, MAX_ACCOUNTS - 1);
  s.others = kept.length ? kept : undefined;
  saveSession(s);
  return [...dup, ...over];
}

// このセッションが持っているアカウント(いまの人が先)。メニューと、「どのアカウントで?」の自動の選びに。
export function heldAccounts(s: Session | undefined): Account[] {
  if (!s?.token) return [];
  return [s.me, ...(s.others ?? []).map((o) => o.me)].filter((a): a is Account => !!a);
}

// 控えの人を指す札。ふつうは me.id。「自分」をまだ読めていない控えは、並びの番号(seat:N)で。
export function seatKey(s: Session, seat: Seat): string {
  return seat.me?.id ?? `seat:${(s.others ?? []).indexOf(seat)}`;
}

// 同じ札(session)の入れ替え(切り替え・出る)は、一本ずつ。二つのタブで同時に押しても、
// ブラウザの cookie の先頭と、いまの人と、控えの並びが食い違わない(あとから押したほうが、あとから答える)。
const turns = new Map<string, Promise<unknown>>();
export function inTurn<T>(id: string, job: () => Promise<T>): Promise<T> {
  const prev = turns.get(id) ?? Promise.resolve();
  const next = prev.then(job, job);
  const done = next.catch(() => {});
  turns.set(id, done);
  void done.then(() => turns.get(id) === done && turns.delete(id));
  return next;
}

// 控えの人(seatKey)に切り替える。いまの人は、控えの先頭へ。見つからなければ何もしない(false)。
export function switchTo(s: Session, id: string): boolean {
  const i = (s.others ?? []).findIndex((o) => seatKey(s, o) === id);
  if (i < 0) return false;
  const next = s.others![i];
  const rest = s.others!.filter((_, j) => j !== i);
  const seat = seatOf(s);
  s.others = seat ? [seat, ...rest] : rest;
  if (!s.others.length) s.others = undefined;
  sit(s, next);
  saveSession(s);
  return true;
}

// いまの人を外す(出る・ログインが切れた)。控えがいれば、その先頭が上の段に。外した人を返す。
export function dropActive(s: Session): Seat | undefined {
  const gone = seatOf(s);
  const [next, ...rest] = s.others ?? [];
  s.others = rest.length ? rest : undefined;
  sit(s, next);
  saveSession(s);
  return gone;
}

// このトークンの人を外す(ログインが切れた)。いまの人なら dropActive と同じ。控えなら、控えから。
// 切れたと分かるまでに別のタブで切り替わっていても、外すのは切れた人だけ。外した人を返す。
export function dropSeat(s: Session, token: TokenSet | undefined): Seat | undefined {
  if (!token) return undefined;
  if (s.token === token) return dropActive(s);
  const gone = s.others?.find((o) => o.token === token);
  if (!gone) return undefined;
  const rest = s.others!.filter((o) => o !== gone);
  s.others = rest.length ? rest : undefined;
  saveSession(s);
  return gone;
}

// ぜんぶ外す(ぜんぶから出る)。外した人たちを返す。
export function dropAll(s: Session): Seat[] {
  const all = [seatOf(s), ...(s.others ?? [])].filter((x): x is Seat => !!x);
  s.others = undefined;
  sit(s, undefined);
  saveSession(s);
  return all;
}

// refresh で新しくなったトークンを、同じ入れ物に入れなおす。入れ物は同じままなので、引いているあいだに切り替わっても、
// 持ち主の段に残り、送る前に取っておいた呼び元(setMe の forToken・gw の再送・dropSeat)も、同じ人を指しつづける。
export function replaceToken(s: Session, old: TokenSet, fresh: TokenSet): void {
  for (const k of Object.keys(old) as (keyof TokenSet)[]) delete old[k];
  Object.assign(old, fresh);
  saveSession(s);
}

export function destroySession(id: string): void {
  sessions.delete(id);
  persist();
}
