<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<!-- bubble と地図のピア: 載せているサーバーの一覧と、知っているサーバーから選んで足す。 -->
<script>
  import { ApiError, sayError } from './api.js';
  import { ago, reachText } from './format.js';

  let { api, what, empty, addLabel, removeLabel, added, removed, onexpired } = $props();
  let items = $state(null);
  let candidates = $state(null);
  let q = $state('');
  let error = $state('');
  let busy = $state(false);
  let done = $state('');

  function fail(e) {
    if (e instanceof ApiError && e.status === 401) return onexpired();
    error = sayError(e);
  }

  function load() {
    api.list().then((l) => (items = l)).catch(fail);
  }
  load();

  function search(ev) {
    ev.preventDefault();
    error = '';
    api.candidates(q).then((l) => (candidates = l)).catch(fail);
  }

  async function run(fn, d, msg) {
    if (busy) return;
    busy = true;
    error = '';
    try {
      await fn(d);
      done = msg;
      candidates = candidates?.filter((c) => c.domain !== d) ?? null;
      load();
    } catch (e) {
      fail(e);
    } finally {
      busy = false;
    }
  }
</script>

<p class="small muted">{what}</p>
{#if done}<p class="note" role="status">{done}</p>{/if}
{#if error}<p class="err" role="alert">{error}</p>{/if}

{#if !items}
  {#if !error}<p class="muted">ひらいています…</p>{/if}
{:else if items.length === 0}
  <p class="muted">{empty}</p>
{:else}
  <ul class="apps">
    {#each items as s (s.domain)}
      <li class="card row">
        <b>{s.domain}</b>
        <span class="small muted">{[s.software, s.version].filter(Boolean).join(' ')}</span>
        <span class="tag {s.reach === 'reachable' ? '' : 'wait'}">{reachText(s.reach)}</span>
        {#if s.created_at}<span class="small muted">{ago(s.created_at)}から</span>{/if}
        <button class="btn" disabled={busy} onclick={() => run(api.remove, s.domain, `${s.domain} を${removed}。`)}>{removeLabel}</button>
      </li>
    {/each}
  </ul>
{/if}

<div class="card">
  <form class="row" onsubmit={search}>
    <label class="small muted" for="pq">知っているサーバーから探す</label>
    <input id="pq" type="search" bind:value={q} autocomplete="off" />
    <button class="btn" type="submit">探す</button>
  </form>
  {#if candidates && candidates.length === 0}
    <p class="small muted">あてはまるサーバーは、ありません(まだ投稿が届いたことのないサーバーは、出ません)。</p>
  {:else if candidates}
    <ul class="apps">
      {#each candidates as c (c.domain)}
        <li class="row">
          <b>{c.domain}</b>
          {#if c.notes}<span class="small muted">{c.notes}</span>{/if}
          <button class="btn" disabled={busy} onclick={() => run(api.add, c.domain, `${c.domain} を${added}。`)}>{addLabel}</button>
        </li>
      {/each}
    </ul>
  {/if}
</div>
