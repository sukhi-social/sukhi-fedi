<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<script>
  import { token } from './api.js';
  import { begin, finish } from './login.js';
  import { parse } from './format.js';
  import Public from './Public.svelte';
  import List from './List.svelte';
  import Read from './Read.svelte';
  import Suspensions from './Suspensions.svelte';
  import Today from './Today.svelte';
  import Reports from './Reports.svelte';
  import Report from './Report.svelte';
  import Feedback from './Feedback.svelte';
  import Accounts from './Accounts.svelte';
  import Account from './Account.svelte';
  import Connect from './Connect.svelte';
  import Invites from './Invites.svelte';
  import Announcements from './Announcements.svelte';
  import Emojis from './Emojis.svelte';
  import Health from './Health.svelte';

  let hash = $state(location.hash);
  let auth = $state(token.get());
  let count = $state(null);
  let notice = $state('');
  const route = $derived(parse(hash));
  // 道具の棚が出るのは、トークンがあるときだけ。トークンが無いのに道具の頁を開いたら、窓口に戻す。
  const inTools = $derived(route.name !== 'public' && auth !== '');

  $effect(() => {
    const on = () => (hash = location.hash);
    addEventListener('hashchange', on);
    return () => removeEventListener('hashchange', on);
  });

  // ログインから戻ってきたとき(?code=…)。トークンに替えて、きょうのことへ。
  $effect(() => {
    finish().then((r) => {
      if (r === true) {
        auth = token.get();
        location.hash = '#/today';
      } else if (r === false) notice = 'ログインが、うまくいきませんでした。もう一度、ためしてください。';
    });
  });
  function login() {
    notice = '';
    begin().catch(() => (notice = 'ログインを始められませんでした。'));
  }
  function close(why) {
    notice = typeof why === 'string' ? why : '';
    token.set('');
    auth = '';
    count = null;
    location.hash = '';
  }
</script>

<header class="bar">
  <a class="name" href="#/">gov<small>sukhi.social の窓口</small></a>
  {#if auth}
    <span class="who">管理する人として、ひらいています <button class="btn" onclick={() => close()}>閉じる</button></span>
  {/if}
</header>

<div class="frame" class:with-shelf={auth}>
  {#if auth}
    <nav class="shelf" aria-label="道具">
      <a href="#/today" aria-current={route.name === 'today' ? 'page' : undefined}>きょうのこと</a>
      <span class="label">迎える</span>
      <a href="#/applications" aria-current={route.name === 'list' || route.name === 'read' ? 'page' : undefined}>
        申し込み {#if count !== null}<span class="count">{count}</span>{/if}
      </a>
      <a href="#/invites" aria-current={route.name === 'invites' ? 'page' : undefined}>招待コード</a>
      <span class="label">見守る</span>
      <a href="#/reports" aria-current={route.name === 'reports' || route.name === 'report' ? 'page' : undefined}>通報</a>
      <a href="#/accounts" aria-current={route.name === 'accounts' || route.name === 'account' ? 'page' : undefined}>利用者</a>
      <a href="#/feedback" aria-current={route.name === 'feedback' ? 'page' : undefined}>フィードバック</a>
      <span class="label">告げる</span>
      <a href="#/announcements" aria-current={route.name === 'announcements' ? 'page' : undefined}>お知らせ</a>
      <a href="#/emojis" aria-current={route.name === 'emojis' ? 'page' : undefined}>絵文字</a>
      <span class="label">つながる</span>
      <a href="#/connect" aria-current={route.name === 'connect' ? 'page' : undefined}>ほかのサーバー</a>
      <a href="#/suspensions" aria-current={route.name === 'suspensions' ? 'page' : undefined}>配送のお休み</a>
      <span class="label">様子</span>
      <a href="#/health" aria-current={route.name === 'health' ? 'page' : undefined}>届かない先・作業</a>
    </nav>
  {/if}
  <main class="main">
    {#if route.name === 'public' || !inTools}
      <Public {auth} {notice} onlogin={login} />
    {:else if route.name === 'today'}
      <Today onexpired={() => close('ログインが、切れました。もう一度、ひらいてください。')} />
    {:else if route.name === 'reports'}
      <Reports status={route.status} onexpired={() => close('ログインが、切れました。もう一度、ひらいてください。')} />
    {:else if route.name === 'report'}
      <Report id={route.id} onexpired={() => close('ログインが、切れました。もう一度、ひらいてください。')} />
    {:else if route.name === 'health'}
      <Health onexpired={() => close('ログインが、切れました。もう一度、ひらいてください。')} />
    {:else if route.name === 'announcements'}
      <Announcements onexpired={() => close('ログインが、切れました。もう一度、ひらいてください。')} />
    {:else if route.name === 'emojis'}
      <Emojis onexpired={() => close('ログインが、切れました。もう一度、ひらいてください。')} />
    {:else if route.name === 'invites'}
      <Invites onexpired={() => close('ログインが、切れました。もう一度、ひらいてください。')} />
    {:else if route.name === 'connect'}
      <Connect tab={route.tab} onexpired={() => close('ログインが、切れました。もう一度、ひらいてください。')} />
    {:else if route.name === 'accounts'}
      <Accounts filter={route.filter} onexpired={() => close('ログインが、切れました。もう一度、ひらいてください。')} />
    {:else if route.name === 'account'}
      <Account id={route.id} onexpired={() => close('ログインが、切れました。もう一度、ひらいてください。')} />
    {:else if route.name === 'feedback'}
      <Feedback handled={route.handled} onexpired={() => close('ログインが、切れました。もう一度、ひらいてください。')} />
    {:else if route.name === 'suspensions'}
      <Suspensions onexpired={() => close('ログインが、切れました。もう一度、ひらいてください。')} />
    {:else if route.name === 'list'}
      <List oncount={(n) => (count = n)} onexpired={() => close('ログインが、切れました。もう一度、ひらいてください。')} />
    {:else}
      <Read receipt={route.receipt} onexpired={() => close('ログインが、切れました。もう一度、ひらいてください。')} ondone={() => (count = count === null ? null : Math.max(0, count - 1))} />
    {/if}
  </main>
</div>
