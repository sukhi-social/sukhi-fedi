<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<!-- 様子: 数字の羅列ではなく、「どこに届いていないか」「何が走っているか」を。生の数字は /api/admin/pull_federation などにある。 -->
<script>
  import { reach, work, ApiError, sayError } from './api.js';
  import { ago, reachLine, etaText } from './format.js';

  let { onexpired } = $props();
  let hosts = $state(null);
  let jobs = $state(null);
  let reachError = $state('');
  let workError = $state('');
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
  });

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
</section>
