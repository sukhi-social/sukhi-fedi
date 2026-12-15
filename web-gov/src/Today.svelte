<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<script>
  import { today, ApiError, sayError } from './api.js';
  import { config } from './config.js';
  import { todayItem } from './format.js';

  let { onexpired } = $props();
  let items = $state(null);
  let error = $state('');

  $effect(() => {
    today()
      .then((list) => (items = list.map((i) => todayItem(i, config().apiBase))))
      .catch((e) => {
        if (e instanceof ApiError && e.status === 401) return onexpired();
        error = sayError(e);
      });
  });
</script>

<section>
  <h1>きょうのこと</h1>
  {#if error}
    <p class="err" role="alert">{error}</p>
  {:else if !items}
    <p class="muted">ひらいています…</p>
  {:else if items.length === 0}
    <p>いま、することはありません。</p>
  {:else}
    <p class="muted">待っていることです。古いものから見てください。</p>
    <ul class="apps">
      {#each items as i (i.kind)}
        <li>
          {#if i.href}
            <a class="app" href={i.href} target={i.external ? '_blank' : undefined} rel={i.external ? 'noopener' : undefined}>
              <span class="row"><b>{i.label} {i.count} 件</b>{#if i.oldest}<span class="tag wait">いちばん古いのは{i.oldest}</span>{/if}</span>
              {#if i.external}<span class="meta">いまは /admin の頁で見ます</span>{/if}
            </a>
          {:else}
            <div class="app">
              <span class="row"><b>{i.label} {i.count} 件</b>{#if i.oldest}<span class="tag wait">いちばん古いのは{i.oldest}</span>{/if}</span>
              <span class="meta">見る画面は、これから作ります</span>
            </div>
          {/if}
        </li>
      {/each}
    </ul>
  {/if}
</section>
