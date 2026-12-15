// SPDX-License-Identifier: AGPL-3.0-or-later
// 同意の頁。/oauth/authorize ── 外のアプリ(Mastodon のクライアントなど)が、人をここへ連れてくる。
//
// 決めるのは、gateway の api(GET/POST /api/v1/sukhi/oauth/authorize)。ここは、その決定を絵にして、
// ブラウザの cookie(session_token / session_tokens)をそのまま添えて聞くだけ:
//
//   login    入っていない → /login へ。入れたら、この問いに戻る(session.next)
//   pick     いくつも入っている → 「どのアカウントで?」(選ぶと choose=<id> で、同じ問いにもどる)
//   consent  外のアプリ → 「許可しますか?」(自分の web への戻りは、頁なしで通る)
//   redirect その場所へ(コードはもう作ってある)
//
// 自分(web-next)が入るときの OAuth も、ここを通る。戻り先が自分の host のとき、api は頁を出さずに redirect を返す。

import { config } from '../config.ts';
import { gwBrowser } from '../gateway.ts';
import { ok, redirect, route, type Ctx, type Reply } from '../http.ts';
import { heldAccounts, saveSession } from '../session.ts';
import { consentPage, CONSENT_CSP, deniedPage, pickPage, problemPage, type Asked } from '../views/oauth.ts';

const API = '/api/v1/sukhi/oauth/authorize';
// api に渡す問いの名前。これ以外は、渡さない。
// code_challenge(+method) は PKCE(静的な頁のアプリが、secret なしで入るため)。そのまま、同意の form にも運ぶ。
const ASKED = ['client_id', 'redirect_uri', 'scope', 'state', 'response_type', 'choose', 'code_challenge', 'code_challenge_method', 'response_mode'] as const;

type Decision =
  | { decision: 'login' }
  | { decision: 'pick'; accounts: { id: number; username: string }[] }
  | { decision: 'consent'; app: { name: string }; scopes: string[]; account?: { username: string } }
  | { decision: 'denied'; reason: string; account: { username: string } }
  | { decision: 'redirect'; location: string };
type Problem = { error?: string; error_description?: string };

// 入りなおして、この問いに戻る。web-next の札(token)が残っていると /login は「もう入っている」と
// トップへ返してしまう ── 札はあっても、ブラウザの session cookie は無い。札を外して、入りなおす。
// 戻る先(session.next)を置くのは、外のアプリの問いだけ。自分(この郵便局)が入るときの問いは、
// 入ったあとの /check が、新しい state でやりなおす ── 古い state の問いに戻ると、戻りで食いちがう。
// マルチアカウント: この郵便局でもう入っている人は、外さずに「もうひとつのアカウントで入る」へ(/login?add=true)。
// 入ったあとは、その人がいまの人になり、前の人は控えに残る(戻りの /app/callback)。
function toLogin(ctx: Ctx, asked: URLSearchParams): Reply {
  const s = ctx.sess();
  if (!ownHost(asked.get('redirect_uri'))) s.next = `/oauth/authorize?${asked}`;
  saveSession(s);
  return redirect(s.token ? '/login?add=true' : '/login?again=true');
}

// 自分(この郵便局)が入るときに「どのアカウントで?」と聞かれたら: もう持っている人を除いて、一人だけ残るなら、その人
// (いま足した人)。迷うとき(残りが無い・二人以上)は、頁で選んでもらう。
function newcomer(ctx: Ctx, accounts: { id: number | string; username: string }[]): string | null {
  const held = new Set(heldAccounts(ctx.session).map((a) => a.username));
  const fresh = accounts.filter((a) => !held.has(a.username));
  return fresh.length === 1 ? String(fresh[0].id) : null;
}

function ownHost(uri: string | null): boolean {
  try {
    return new URL(uri ?? '').host === new URL(config.publicOrigin).host;
  } catch {
    return false;
  }
}

function problem(ctx: Ctx, status: number, body: Problem): Reply {
  if (body.error === 'admin_required') return ok(deniedPage(ctx, '', ''), 403);
  return ok(problemPage(ctx, body.error ?? 'error', body.error_description ?? '', status === 503), status);
}

// api の Set-Cookie(選んだアカウントを先頭に並べかえた cookie)を、ブラウザへ ── この応答だけが、運べる。
function relay(ctx: Ctx, setCookies: string[]): void {
  for (const c of setCookies) ctx.cookies.push(c);
}

route('GET', '/oauth/authorize', async (ctx) => {
  const asked = new URLSearchParams();
  for (const k of ASKED) {
    const v = ctx.url.searchParams.get(k);
    if (v !== null) asked.set(k, v);
  }
  // 「別のアカウントで入る」。同じ問いに戻れるよう置いて、入りなおしへ。
  if (ctx.url.searchParams.get('relogin') === '1') return toLogin(ctx, asked);

  const r = await gwBrowser<Decision & Problem>(ctx, 'GET', `${API}?${asked}`);
  if (r.status !== 200 || !('decision' in r.body)) return problem(ctx, r.status, r.body);
  relay(ctx, r.setCookies);
  const d = r.body as Decision;

  switch (d.decision) {
    case 'login':
      return toLogin(ctx, asked);
    case 'pick': {
      const id = ownHost(asked.get('redirect_uri')) && !asked.has('choose') ? newcomer(ctx, d.accounts) : null;
      if (id) return redirect(`/oauth/authorize?${new URLSearchParams([...asked, ['choose', id]])}`);
      return ok(pickPage(ctx, d.accounts, withoutChoose(asked)));
    }
    case 'consent': {
      const q = (k: string) => asked.get(k) ?? '';
      const form: Asked = { client_id: q('client_id'), redirect_uri: q('redirect_uri'), scope: q('scope') || 'read', state: q('state'), code_challenge: q('code_challenge'), code_challenge_method: q('code_challenge_method'), response_mode: q('response_mode') };
      return ok(consentPage(ctx, d.app, d.scopes, form, d.account?.username, reloginHref(asked)), 200, { 'content-security-policy': CONSENT_CSP });
    }
    case 'denied':
      return ok(deniedPage(ctx, d.account.username, reloginHref(asked)), 403);
    case 'redirect':
      return redirect(d.location);
  }
});

route('POST', '/oauth/authorize', async (ctx) => {
  const f = await ctx.form();
  const str = (k: string) => String(f.get(k) ?? '');
  const sent: Record<string, string> = { client_id: str('client_id'), redirect_uri: str('redirect_uri'), scope: str('scope') || 'read', state: str('state') };
  for (const k of ['code_challenge', 'code_challenge_method', 'response_mode']) if (str(k)) sent[k] = str(k);
  const r = await gwBrowser<Decision & Problem>(ctx, 'POST', API, sent);
  if (r.status === 401) {
    // 同意を押すまでのあいだに、入っていたのが切れた。もういちど入って、同じ問いから。
    return toLogin(ctx, new URLSearchParams({ ...sent, response_type: 'code' }));
  }
  if (r.status !== 200 || !('decision' in r.body) || r.body.decision !== 'redirect') return problem(ctx, r.status, r.body);
  return redirect(r.body.location);
});

// 同じ問いに relogin=1 を足したリンク。
function reloginHref(asked: URLSearchParams): string {
  return `/oauth/authorize?${new URLSearchParams([...asked, ['relogin', '1']])}`;
}

function withoutChoose(q: URLSearchParams): URLSearchParams {
  const out = new URLSearchParams(q);
  out.delete('choose');
  return out;
}
