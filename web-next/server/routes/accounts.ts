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
import { inTurn, seatKey, switchTo } from '../session.ts';

route('POST', '/account/switch', async (ctx) => {
  const s = ctx.session;
  if (!s?.token) return redirect('/login');
  const id = String((await ctx.form()).get('id') ?? '');
  return inTurn(s.id, async () => {
    // 合わせられなかったときに戻る先は、押したときのいまの人(トークンで見分ける)。
    // その人が、待つあいだに出ていたら、戻らない(戻る先は、控えの先頭ではない)。
    const prevToken = s.token;
    if (!switchTo(s, id)) return redirect('/');
    // ブラウザの cookie が、この人に合わせられなかったら、切り替えない ── cookie で聞く設定(合言葉・ログインの要素)が、
    // 前の人に効いてしまうから。このブラウザに、その人のログインが残っていなければ、足しなおしてもらう。
    // 「自分」をまだ読めていない控えなら、ここで読む(読めなければ、合わせる名前も無い)。
    const me = await ctx.me().catch(() => null);
    if (!me || !(await alignBrowser(ctx, { primary: me.username }))) {
      const back = prevToken ? s.others?.find((o) => o.token === prevToken) : undefined;
      if (back) switchTo(s, seatKey(s, back));
      ctx.flash('error', ctx.t('accounts.switchFailed'));
      return redirect('/');
    }
    ctx.flash('notice', ctx.t('accounts.now', { acct: me.acct }));
    // 頁の中身(プロフィール・設定・通知…)はアカウントごとなので、おうちから。
    return redirect('/');
  });
});
