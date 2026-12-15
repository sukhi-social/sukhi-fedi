<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<!-- 様子: 数字の羅列ではなく、「どこに届いていないか」「何が走っているか」「フォロー先の過去の投稿は取れたか」「Pull Federation で困っている相手はいるか」を。生の数字は /api/admin/pull_federation などにある。 -->
<script>
  import { reach, work, backfill, pullPeers, ApiError, sayError } from './api.js';
  import { ago, reachLine, etaText, backfillSummary, backfillLine, pullPeerTrouble, pullPeerLine } from './format.js';

  let { onexpired } = $props();
  let hosts = $state(null);
  let jobs = $state(null);
  let reachError = $state('');
  let workError = $state('');
  let catchup = $state(null);
  let catchupError = $state('');
  let peers = $state(null);
  let peersError = $state('');
  let copied = $state('');

  function failTo(set) {
    return (e) => {
      if (e instanceof ApiError && e.status === 401) return onexpired();
      set(e instanceof ApiError && e.status === 404 ? 'この画面には、サーバーの更新が要ります(まだ入っていません)。' : sayError(e));
    };
  }

  $effect(() => {
    reach().then((l) => (hosts = l)).catch(failTo((m) => (reachError = m)));
    work().then((w) => (jobs = w)).catch(failTo((m) => (workError = m)));
    backfill().then((b) => (catchup = b)).catch(failTo((m) => (catchupError = m)));
    pullPeers().then((l) => (peers = l)).catch(failTo((m) => (peersError = m)));
  });

  const failedOnes = $derived(catchup?.unfinished.filter((a) => a.state === 'failed') ?? []);
  const waitingOnes = $derived(catchup?.unfinished.filter((a) => a.state !== 'failed') ?? []);
  const troubled = $derived(peers?.filter((p) => pullPeerTrouble(p).length) ?? []);
  const calm = $derived(peers?.filter((p) => !pullPeerTrouble(p).length) ?? []);

  async function copy(cmd) {
    try {
      await navigator.clipboard.writeText(cmd);
      copied = cmd;
    } catch {
      copied = '';
    }
  }
</script>

<section>
  <h1>サーバーの様子</h1>

  <h2>投稿が届いていない先</h2>
  {#if reachError}
    <p class="err" role="alert">{reachError}</p>
  {:else if !hosts}
    <p class="muted">ひらいています…</p>
  {:else if hosts.length === 0}
    <p>どこにも、遅れはありません。</p>
  {:else}
    <p class="small muted">長く困っているところから。送り直しは自動です。あきらめた分は、もう送りません。</p>
    <ul class="apps">
      {#each hosts as r (r.host)}
        <li class="card">
          <span class="row"><b>{r.host}</b>{#if r.inboxes > 1}<span class="small muted">受け取り口 {r.inboxes} か所</span>{/if}</span>
          <span class="small">{reachLine(r)}</span>
          {#if r.last_error}
            <details><summary class="small">くわしく</summary><code class="small">{r.last_error}</code></details>
          {/if}
        </li>
      {/each}
    </ul>
  {/if}

  <h2>走っている作業</h2>
  {#if workError}
    <p class="err" role="alert">{workError}</p>
  {:else if !jobs}
    <p class="muted">ひらいています…</p>
  {:else}
    {#if jobs.running.length === 0}
      <p>いま走っている作業は、ありません。</p>
    {:else}
      <ul class="apps">
        {#each jobs.running as j (j.id)}
          <li class="card">
            <span class="row">
              <b>{j.name}</b>
              {#if j.stage}<span class="small muted">{j.stage}</span>{/if}
              {#if j.stale}<span class="tag wait">しばらく便りがありません。止まっているかもしれません</span>{/if}
            </span>
            {#if j.percent != null}<progress max="100" value={j.percent}>{j.percent}%</progress>{/if}
            <span class="meta small muted">
              {#if j.total}<span>{j.done} / {j.total}</span>{/if}
              {#if j.failed}<span>うまくいかなかった {j.failed} 件</span>{/if}
              {#if etaText(j.eta_s)}<span>{etaText(j.eta_s)}</span>{/if}
              {#if j.started_at}<span>{ago(j.started_at)}に開始</span>{/if}
            </span>
          </li>
        {/each}
      </ul>
    {/if}
    {#if jobs.ended.length}
      <h3>きのうから終わったもの</h3>
      <ul class="apps">
        {#each jobs.ended as j (j.id)}
          <li class="card">
            <span class="row">
              <b>{j.name}</b>
              <span class="tag {j.state === 'done' ? '' : 'wait'}">{j.state === 'done' ? '終わりました' : 'うまくいきませんでした'}</span>
              {#if j.finished_at}<span class="small muted">{ago(j.finished_at)}</span>{/if}
            </span>
            <span class="meta small muted"><span>{j.done} 件</span>{#if j.failed}<span>うまくいかなかった {j.failed} 件</span>{/if}</span>
            {#if j.last_error}<details><summary class="small">くわしく</summary><code class="small">{j.last_error}</code></details>{/if}
            {#if j.rerun_command}
              <p class="small muted">もう一度走らせるには、サーバーで:</p>
              <p class="row"><code class="small">{j.rerun_command}</code> <button class="btn" onclick={() => copy(j.rerun_command)}>{copied === j.rerun_command ? 'コピーしました' : 'コピー'}</button></p>
            {/if}
          </li>
        {/each}
      </ul>
    {/if}
  {/if}
  <h2>フォロー先の過去の投稿</h2>
  {#if catchupError}
    <p class="err" role="alert">{catchupError}</p>
  {:else if !catchup}
    <p class="muted">ひらいています…</p>
  {:else}
    <p class="small muted">ほかのサーバーの人をフォローしたとき、その人の最近の公開投稿をこちらにも取ってきます。次の投稿が来るまで、タイムラインが空のままにならないように。</p>
    <p>{backfillSummary(catchup.counts)}</p>
    {#if failedOnes.length}
      <ul class="apps">
        {#each failedOnes as a (a.actor_uri)}
          <li class="card">
            <span class="row"><b>@{a.username}@{a.domain}</b></span>
            <span class="small">{backfillLine(a)}</span>
            {#if a.error}<details><summary class="small">くわしく</summary><code class="small">{a.error}</code></details>{/if}
          </li>
        {/each}
      </ul>
    {/if}
    {#if waitingOnes.length}
      <details>
        <summary class="small">まだ取り終えていない人({waitingOnes.length} 人)</summary>
        <ul class="apps">
          {#each waitingOnes as a (a.actor_uri)}
            <li class="card">
              <span class="row"><b>@{a.username}@{a.domain}</b></span>
              <span class="small">{backfillLine(a)}</span>
            </li>
          {/each}
        </ul>
      </details>
    {/if}
  {/if}

  <h2>Pull Federation の相手</h2>
  {#if peersError}
    <p class="err" role="alert">{peersError}</p>
  {:else if !peers}
    <p class="muted">ひらいています…</p>
  {:else if peers.length === 0}
    <p>まだ、どの相手ともやりとりしていません。</p>
  {:else}
    <p class="small muted">投稿を一件ずつ送るかわりに「新しいのがあります」とだけ知らせ、相手の都合で取りに来てもらうしくみです。やりとりの多い相手から。</p>
    {#if troubled.length === 0}
      <p>困っている相手は、いません。</p>
    {:else}
      <ul class="apps">
        {#each troubled as p (p.host)}
          <li class="card">
            <span class="row"><b>{p.host}</b><span class="tag wait">困っています</span></span>
            {#each pullPeerTrouble(p) as t}<span class="small">{t}</span>{/each}
            <span class="small muted">{pullPeerLine(p)}</span>
            {#if p.notify?.last_error || p.pull?.last_error}
              <details><summary class="small">くわしく</summary>
                {#if p.notify?.last_error}<code class="small">{p.notify.last_error}</code>{/if}
                {#if p.pull?.last_error}<code class="small">{p.pull.last_error}</code>{/if}
              </details>
            {/if}
          </li>
        {/each}
      </ul>
    {/if}
    {#if calm.length}
      <details>
        <summary class="small">ほかの相手({calm.length} か所)</summary>
        <ul class="apps">
          {#each calm as p (p.host)}
            <li class="card">
              <span class="row"><b>{p.host}</b>{#if !p.capable}<span class="small muted">このしくみには対応していません</span>{/if}</span>
              <span class="small">{pullPeerLine(p)}</span>
            </li>
          {/each}
        </ul>
      </details>
    {/if}
  {/if}
</section>
