<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<script>
  import { blocks, ApiError, sayError } from './api.js';
  import { ago, impactLines, SEVERITY, severityText } from './format.js';

  let { onexpired } = $props();
  let items = $state(null);
  let error = $state('');
  let busy = $state(false);
  let done = $state('');

  // ブロックする前に: ドメイン → 影響を読む → 重さと理由 → ブロック。
  let domain = $state('');
  let impact = $state(null);
  let impactNote = $state('');
  let severity = $state('suspend');
  let reason = $state('');

  function fail(e) {
    if (e instanceof ApiError && e.status === 401) return onexpired();
    error = sayError(e);
  }

  function load() {
    blocks
      .list()
      .then((d) => (items = d.items ?? d))
      .catch(fail);
  }
  load();

  async function check(ev) {
    ev.preventDefault();
    const d = domain.trim().toLowerCase();
    if (!d || busy) return;
    busy = true;
    error = '';
    done = '';
    impact = null;
    impactNote = '';
    try {
      impact = await blocks.impact(d);
    } catch (e) {
      // 影響を読めないときも、ブロックはできる(読めなかったことは言う)。
      if (e instanceof ApiError && e.status === 401) return onexpired();
      impact = { domain: d, unknown: true };
      impactNote = '何が切れるかは、いま読めませんでした。';
    } finally {
      busy = false;
    }
  }

  async function block() {
    if (!impact || busy) return;
    busy = true;
    error = '';
    try {
      await blocks.add(impact.domain, severity, reason.trim() || null);
      done = `${impact.domain} を「${severityText(severity)}」にしました。`;
      domain = '';
      reason = '';
      impact = null;
      load();
    } catch (e) {
      fail(e);
    } finally {
      busy = false;
    }
  }

  async function unblock(d) {
    if (busy) return;
    busy = true;
    error = '';
    try {
      await blocks.remove(d);
      done = `${d} のブロックを、やめました。`;
      load();
    } catch (e) {
      fail(e);
    } finally {
      busy = false;
    }
  }
</script>

<div class="card">
  <form class="row" onsubmit={check}>
    <label class="small muted" for="bdomain">ブロックするサーバー</label>
    <input id="bdomain" type="text" placeholder="example.social" bind:value={domain} autocomplete="off" />
    <button class="btn" type="submit" disabled={busy || domain.trim() === ''}>何が切れるか見る</button>
  </form>
  {#if impact}
    <h2>{impact.domain}</h2>
    {#if impactNote}<p class="small muted">{impactNote}</p>{/if}
    <ul class="small">
      {#each impactLines(impact) as line}<li>{line}</li>{/each}
    </ul>
    <fieldset>
      <legend class="small muted">どこまで止めるか</legend>
      {#each Object.entries(SEVERITY) as [key, s]}
        <label class="row small"><input type="radio" name="severity" value={key} bind:group={severity} /> <b>{s.label}</b> <span class="muted">{s.what}</span></label>
      {/each}
    </fieldset>
    <textarea aria-label="理由(あとで見直す人のために)" placeholder="理由(あとで見直す人のために)" bind:value={reason} maxlength="500"></textarea>
    <div class="row"><button class="btn" disabled={busy} onclick={block}>{severityText(severity)}</button></div>
  {/if}
</div>

{#if done}<p class="note" role="status">{done}</p>{/if}
{#if error}<p class="err" role="alert">{error}</p>{/if}

{#if !items}
  {#if !error}<p class="muted">ひらいています…</p>{/if}
{:else if items.length === 0}
  <p class="muted">ブロックしているサーバーは、ありません。</p>
{:else}
  <ul class="apps">
    {#each items as b (b.domain)}
      <li class="card">
        <span class="row"><b>{b.domain}</b><span class="tag">{severityText(b.severity)}</span></span>
        <span class="meta small muted">
          {#if b.created_at}<span>{ago(b.created_at)}から</span>{/if}
          <span>{b.reason || '(理由は書いていません)'}</span>
        </span>
        <details>
          <summary class="small">ブロックをやめる</summary>
          <p class="small muted">やめると、また投稿やフォローが届くようになります。外れたフォローは、戻りません。</p>
          <button class="btn" disabled={busy} onclick={() => unblock(b.domain)}>やめる</button>
        </details>
      </li>
    {/each}
  </ul>
{/if}
