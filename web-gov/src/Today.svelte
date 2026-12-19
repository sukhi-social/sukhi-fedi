<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<script>
  import { today, reach, work, ApiError, sayError } from './api.js';
  import { config } from './config.js';
  import { todayItem, healthSymptoms } from './format.js';

  let { onexpired } = $props();
  let items = $state(null);
  let error = $state('');
  let symptoms = $state([]);

  $effect(() => {
    today()
      .then((list) => (items = list.map((i) => todayItem(i, config().apiBase))))
      .catch((e) => {
        if (e instanceof ApiError && e.status === 401) return onexpired();
        error = sayError(e);
      });
    // サーバーの様子は、おまけ。読めなければ黙って出さない。
    Promise.all([reach().catch(() => null), work().catch(() => null)]).then(([r, w]) => (symptoms = healthSymptoms(r, w)));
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
              <span class="row"><b>{i.label} {i.count} 件</b>{#if i.oldest}<span class="tag wait">{i.oldestWord ?? 'いちばん古いのは'}{i.oldest}</span>{/if}</span>
              {#if i.external}<span class="meta">いまは /admin の頁で見ます</span>{/if}
              {#if i.note}<span class="meta">{i.note}</span>{/if}
            </a>
          {:else}
            <div class="app">
              <span class="row"><b>{i.label}{#if i.count != null} {i.count} 件{/if}</b>{#if i.oldest}<span class="tag wait">いちばん古いのは{i.oldest}</span>{/if}</span>
              <span class="meta">{i.note ?? '見る画面は、これから作ります'}</span>
            </div>
          {/if}
        </li>
      {/each}
    </ul>
  {/if}
  {#if symptoms.length}
    <h2>サーバーの様子</h2>
    <a class="app" href="#/health">
      {#each symptoms as s}<span>{s}</span>{/each}
      <span class="meta">くわしく見る</span>
    </a>
  {/if}
</section>
