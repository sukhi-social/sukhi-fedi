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
import { seatKey, switchTo } from '../session.ts';

// 同じ札(session)の切り替えは、一本ずつ。二つのタブで同時に押しても、ブラウザの cookie の先頭と、いまの人が食い違わない
// (あとから押したほうが、あとから答える)。
const turns = new Map<string, Promise<unknown>>();
function oneAtATime<T>(id: string, job: () => Promise<T>): Promise<T> {
  const prev = turns.get(id) ?? Promise.resolve();
  const next = prev.then(job, job);
  const done = next.catch(() => {});
  turns.set(id, done);
  void done.then(() => turns.get(id) === done && turns.delete(id));
  return next;
}

route('POST', '/account/switch', async (ctx) => {
  const s = ctx.session;
  if (!s?.token) return redirect('/login');
  const id = String((await ctx.form()).get('id') ?? '');
  return oneAtATime(s.id, async () => {
    if (!switchTo(s, id)) return redirect('/');
    // ブラウザの cookie が、この人に合わせられなかったら、切り替えない ── cookie で聞く設定(合言葉・ログインの要素)が、
    // 前の人に効いてしまうから。このブラウザに、その人のログインが残っていなければ、足しなおしてもらう。
    // 「自分」をまだ読めていない控えなら、ここで読む(読めなければ、合わせる名前も無い)。
    const me = await ctx.me().catch(() => null);
    if (!me || !(await alignBrowser(ctx, { primary: me.username }))) {
      const back = s.others?.[0];
      if (back) switchTo(s, seatKey(s, back));
      ctx.flash('error', ctx.t('accounts.switchFailed'));
      return redirect('/');
    }
    ctx.flash('notice', ctx.t('accounts.now', { acct: me.acct }));
    // 頁の中身(プロフィール・設定・通知…)はアカウントごとなので、おうちから。
    return redirect('/');
  });
});
