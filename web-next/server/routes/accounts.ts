// SPDX-License-Identifier: AGPL-3.0-or-later
// マルチアカウント: アカウントを切り替える。
//
//   足す       GET /login?add=true(入口は auth.ts。入ったあと、その人がいまの人になり、前の人は控えに残る)
//   切り替え   POST /account/switch(ここ)── 控えの人を、いまの人に
//   出る       POST /logout(auth.ts)── いまの人だけ。all=1 なら、ぜんぶ
//
// 預かりもの(トークン・手元の「自分」・お預かりの投稿)は、アカウントごとに session.ts の Seat に置き、
// 入れ替えは session.ts 一か所。頁の側は、いつも session.token と session.me だけを見る。
// ブラウザの session cookie(gateway のもの)も、いまの人を先頭に並べかえる ── ログインと安全の設定が、
// いまの人に効くように(gateway の POST /auth/sessions/primary)。

import { alignBrowser } from '../gateway.ts';
import { redirect, route } from '../http.ts';
import { switchTo } from '../session.ts';

route('POST', '/account/switch', async (ctx) => {
  const s = ctx.session;
  if (!s?.token) return redirect('/login');
  const id = String((await ctx.form()).get('id') ?? '');
  if (switchTo(s, id)) {
    await alignBrowser(ctx, { primary: s.me?.username });
    if (s.me) ctx.flash('notice', ctx.t('accounts.now', { acct: s.me.acct }));
  }
  // 頁の中身(プロフィール・設定・通知…)はアカウントごとなので、おうちから。
  return redirect('/');
});
