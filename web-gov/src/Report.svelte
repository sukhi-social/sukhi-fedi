<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<script>
  import { reports, ApiError, sayError } from './api.js';
  import { actionText, ago, plain } from './format.js';

  let { id, onexpired } = $props();
  let report = $state(null);
  let error = $state('');
  let busy = $state(false);
  let reason = $state('');
  let done = $state('');

  function fail(e) {
    if (e instanceof ApiError && e.status === 401) return onexpired();
    error = sayError(e);
  }

  function load() {
    reports.show(id).then((r) => (report = r)).catch(fail);
  }

  $effect(() => {
    report = null;
    done = '';
    error = '';
    load();
  });

  async function resolve() {
    if (busy) return;
    busy = true;
    error = '';
    try {
      report = { ...(await reports.resolve(id)), context: report?.context ?? null };
      done = 'この通報を、解決にしました。';
    } catch (e) {
      fail(e);
    } finally {
      busy = false;
    }
  }

  // 止めるのは、理由を書いてから。だれがいつ止めたかと一緒に、記録に残る。
  async function suspend() {
    if (busy || !report?.target || reason.trim() === '') return;
    busy = true;
    error = '';
    try {
      const target = await reports.suspend(report.target.id, reason.trim());
      report = { ...report, target };
      done = 'このアカウントを止めました。通報を解決にするのは、別に選べます。';
      load();
    } catch (e) {
      fail(e);
    } finally {
      busy = false;
    }
  }

  const who = (a) => (a ? a.display_name || a.acct : '(いなくなった人)');
</script>

<section>
  <p class="small"><a href="#/reports">← 通報</a></p>
  {#if error && !report}
    <p class="err" role="alert">{error}</p>
  {:else if !report}
    <p class="muted">ひらいています…</p>
  {:else}
    <h1>{who(report.target)} への通報</h1>
    <p class="small muted">
      {#if report.target?.acct}@{report.target.acct} · {/if}{who(report.reporter)} から{#if report.created_at} · {ago(report.created_at)}{/if}
      {#if report.status === 'resolved'} · <span class="tag">解決しました{#if report.resolved_by}({who(report.resolved_by)}){/if}</span>{/if}
    </p>

    <dl class="words card">
      <div><dt>通報した人のことば</dt><dd>{report.comment || '(書いていません)'}</dd></div>
      {#if report.note}
        <div><dt>通報された投稿</dt><dd>{plain(report.note.content) || '(本文はありません)'}</dd></div>
      {/if}
    </dl>

    {#if report.context}
      <h2>この人について</h2>
      <div class="card">
        {#if report.context.reports.total === 0}
          <p class="small muted">この人への通報は、これがはじめてです。</p>
        {:else}
          <p class="small">ほかに {report.context.reports.total} 件の通報があります(まだのものが {report.context.reports.open} 件)。</p>
          <ul class="small">
            {#each report.context.reports.recent as r (r.id)}
              <li><a href={`#/reports/${encodeURIComponent(r.id)}`}>{r.comment || '(ことばなし)'}</a> <span class="muted">· {r.status === 'open' ? 'まだ' : '解決'}{#if r.created_at} · {ago(r.created_at)}{/if}</span></li>
            {/each}
          </ul>
        {/if}
        {#if report.context.actions.length === 0}
          <p class="small muted">この人にも、この人のサーバーにも、これまで処置はありません。</p>
        {:else}
          <p class="small">これまでの処置</p>
          <ul class="small">
            {#each report.context.actions as a, i (i)}
              <li>
                {actionText(a.action)}{#if a.target_domain}({a.target_domain}){/if}
                {#if a.reason}<span class="muted"> · 「{a.reason}」</span>{/if}
                {#if a.created_at}<span class="muted"> · {ago(a.created_at)}</span>{/if}
              </li>
            {/each}
          </ul>
        {/if}
      </div>
    {/if}

    {#if done}<p class="note" role="status">{done}</p>{/if}

    {#if report.status !== 'resolved'}
      <h2>どうするか</h2>
      <div class="card">
        <p class="small muted">見て、いまは何もしなくてよいと決めたときも、解決にします。</p>
        <div class="row"><button class="btn primary" disabled={busy} onclick={resolve}>解決にする</button></div>
      </div>
    {/if}
    {#if report.target && !report.target.suspended}
      <details>
        <summary>この人のアカウントを止める</summary>
        <div class="card" style="margin-top:.6rem">
          <p class="small muted">理由は、あとで見直す人のために書きます。だれがいつ止めたかと一緒に、記録に残ります。</p>
          <textarea aria-label="止める理由" bind:value={reason} maxlength="500"></textarea>
          <div class="row"><button class="btn" disabled={busy || reason.trim() === ''} onclick={suspend}>止める</button></div>
        </div>
      </details>
    {:else if report.target?.suspended}
      <p class="small muted">この人のアカウントは、止まっています。</p>
    {/if}
    {#if error}<p class="err" role="alert">{error}</p>{/if}
  {/if}
</section>
