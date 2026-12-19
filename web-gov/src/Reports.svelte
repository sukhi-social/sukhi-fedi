<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<script>
  import { reports, ApiError, sayError } from './api.js';
  import { ago, oldestFirst, plain } from './format.js';

  let { status = 'open', onexpired } = $props();
  let items = $state(null);
  let total = $state(0);
  let error = $state('');

  $effect(() => {
    items = null;
    error = '';
    reports
      .list(status)
      .then((d) => {
        items = status === 'open' ? oldestFirst(d.items) : d.items;
        total = d.pagination?.total ?? d.items.length;
      })
      .catch((e) => {
        if (e instanceof ApiError && e.status === 401) return onexpired();
        error = sayError(e);
      });
  });

  const who = (a) => (a ? a.display_name || a.acct : '(いなくなった人)');
</script>

<section>
  <h1>通報</h1>
  <div class="row small">
    <a href="#/reports" aria-current={status === 'open' ? 'page' : undefined}>まだのもの</a>
    <a href="#/reports/resolved" aria-current={status === 'resolved' ? 'page' : undefined}>解決したもの</a>
  </div>
  {#if error}
    <p class="err" role="alert">{error}</p>
  {:else if !items}
    <p class="muted">ひらいています…</p>
  {:else if items.length === 0}
    <p class="muted">{status === 'open' ? 'いま、まだの通報はありません。' : '解決した通報は、まだありません。'}</p>
  {:else}
    <p class="muted">
      {#if status === 'open'}まだの通報 {total} 件。古いものから並べています。{:else}解決した通報 {total} 件。新しいものから。{/if}
    </p>
    <ul class="apps">
      {#each items as r (r.id)}
        <li>
          <a class="app" href={`#/reports/${encodeURIComponent(r.id)}`}>
            <span class="row"><b>{who(r.target)}</b>{#if r.target?.acct}<span class="small muted">@{r.target.acct}</span>{/if}</span>
            {#if r.comment}<span class="snip">{r.comment}</span>{:else if r.note}<span class="snip">{plain(r.note.content)}</span>{/if}
            <span class="meta"><span>{who(r.reporter)} から</span>{#if r.created_at}<span>{ago(r.created_at)}</span>{/if}</span>
          </a>
        </li>
      {/each}
    </ul>
  {/if}
</section>
