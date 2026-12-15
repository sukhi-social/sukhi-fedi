<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<script>
  import { feedback, ApiError, sayError } from './api.js';
  import { ago, oldestFirst } from './format.js';

  let { handled = false, onexpired } = $props();
  let items = $state(null);
  let total = $state(0);
  let error = $state('');
  let busy = $state('');

  function fail(e) {
    if (e instanceof ApiError && e.status === 401) return onexpired();
    error = sayError(e);
  }

  function load() {
    feedback
      .list(handled)
      .then((d) => {
        items = handled ? d.items : oldestFirst(d.items);
        total = d.pagination?.total ?? d.items.length;
      })
      .catch(fail);
  }

  $effect(() => {
    items = null;
    error = '';
    load();
  });

  // 読んだら、まだの列から外す。返事はここからは送らない(送った人は匿名のこともある)。
  async function read(item) {
    if (busy) return;
    busy = item.id;
    error = '';
    try {
      await feedback.handled(item.id);
      items = items.filter((i) => i.id !== item.id);
      total = Math.max(0, total - 1);
    } catch (e) {
      fail(e);
    } finally {
      busy = '';
    }
  }
</script>

<section>
  <h1>フィードバック</h1>
  <div class="row small">
    <a href="#/feedback" aria-current={!handled ? 'page' : undefined}>まだ読んでいないもの</a>
    <a href="#/feedback/handled" aria-current={handled ? 'page' : undefined}>読んだもの</a>
  </div>
  <p class="small muted">使う人が、アプリから「ここが困った」と送ってきたものです。返事は、ここからは送れません。</p>
  {#if error}<p class="err" role="alert">{error}</p>{/if}
  {#if !items}
    {#if !error}<p class="muted">ひらいています…</p>{/if}
  {:else if items.length === 0}
    <p class="muted">{handled ? '読んだフィードバックは、まだありません。' : 'いま、読んでいないフィードバックはありません。'}</p>
  {:else}
    <p class="muted">{handled ? `読んだもの ${total} 件。新しいものから。` : `まだ読んでいないもの ${total} 件。古いものから。`}</p>
    <ul class="apps">
      {#each items as i (i.id)}
        <li class="card">
          <p style="white-space:pre-wrap">{i.body}</p>
          <dl class="meta-list small muted">
            {#if i.screen}<div><dt>画面</dt><dd>{i.screen}</dd></div>{/if}
            {#if i.version}<div><dt>版</dt><dd>{i.version}</dd></div>{/if}
            <div><dt>送った人</dt><dd>{i.account_id ? 'ログインしている人' : 'ログインしていない人'}</dd></div>
            {#if i.created_at}<div><dt>いつ</dt><dd>{ago(i.created_at)}</dd></div>{/if}
          </dl>
          {#if !handled}
            <div class="row"><button class="btn" disabled={busy === i.id} onclick={() => read(i)}>読みました</button></div>
          {/if}
        </li>
      {/each}
    </ul>
  {/if}
</section>
