<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<script>
  import { announcements, ApiError, sayError } from './api.js';
  import { ago, localToIso, isoToLocal, announcementState } from './format.js';

  let { onexpired } = $props();
  let items = $state(null);
  let error = $state('');
  let busy = $state(false);
  let done = $state('');

  // 書く欄。editing が null なら新しく作る、id なら直す。
  let editing = $state(null);
  let content = $state('');
  let startsAt = $state('');
  let endsAt = $state('');
  let publish = $state(true);

  function fail(e) {
    if (e instanceof ApiError && e.status === 401) return onexpired();
    error =
      e instanceof ApiError && e.code === 'validation_failed'
        ? '本文が空か、長すぎます(5000 字まで)。期間は、始まりが終わりより前になるように。'
        : sayError(e);
  }

  function load() {
    announcements
      .list()
      .then((l) => (items = [...l].sort((a, b) => (b.updated_at ?? '').localeCompare(a.updated_at ?? ''))))
      .catch(fail);
  }
  load();

  function reset() {
    editing = null;
    content = '';
    startsAt = '';
    endsAt = '';
    publish = true;
  }

  function edit(a) {
    editing = a.id;
    content = a.content;
    startsAt = isoToLocal(a.starts_at);
    endsAt = isoToLocal(a.ends_at);
    publish = a.published;
    done = '';
    window.scrollTo?.({ top: 0 });
  }

  async function run(fn, msg) {
    if (busy) return;
    busy = true;
    error = '';
    done = '';
    try {
      await fn();
      done = msg;
      load();
      return true;
    } catch (e) {
      fail(e);
      return false;
    } finally {
      busy = false;
    }
  }

  async function save(ev) {
    ev.preventDefault();
    if (content.trim() === '') return;
    const attrs = { content: content.trim(), published: publish, starts_at: localToIso(startsAt), ends_at: localToIso(endsAt) };
    const ok = editing
      ? await run(() => announcements.update(editing, attrs), 'お知らせを直しました。')
      : await run(() => announcements.create(attrs), publish ? 'お知らせを出しました。' : '下書きにしました。');
    if (ok) reset();
  }
</script>

<section>
  <h1>お知らせ</h1>
  <p class="small muted">お知らせは、ここのみんなのホームの上に出ます。期間を決めると、その間だけ出ます。</p>

  <form class="card" onsubmit={save}>
    {#if editing}<p class="small muted">お知らせを直しています。<button type="button" class="btn" onclick={reset}>やめる</button></p>{/if}
    <textarea aria-label="お知らせの本文" placeholder="例: 6/30 の夜、すこしの間メンテナンスをします。" bind:value={content} maxlength="5000"></textarea>
    <div class="row small">
      <label for="as">出しはじめ</label><input id="as" type="datetime-local" bind:value={startsAt} />
      <label for="ae">出しおわり</label><input id="ae" type="datetime-local" bind:value={endsAt} />
    </div>
    <label class="row small"><input type="checkbox" bind:checked={publish} /> すぐ出す(外すと下書き)</label>
    <div class="row"><button class="btn" type="submit" disabled={busy || content.trim() === ''}>{editing ? '直す' : publish ? '出す' : '下書きにする'}</button></div>
  </form>

  {#if done}<p class="note" role="status">{done}</p>{/if}
  {#if error}<p class="err" role="alert">{error}</p>{/if}

  {#if !items}
    {#if !error}<p class="muted">ひらいています…</p>{/if}
  {:else if items.length === 0}
    <p class="muted">お知らせは、まだありません。</p>
  {:else}
    <ul class="apps">
      {#each items as a (a.id)}
        {@const state = announcementState(a)}
        <li class="card">
          <span class="row"><span class="tag {state === '出ています' ? '' : 'wait'}">{state}</span>{#if a.updated_at}<span class="small muted">{ago(a.updated_at)}に更新</span>{/if}</span>
          <p style="white-space:pre-wrap">{a.content}</p>
          <div class="row">
            <button class="btn" disabled={busy} onclick={() => edit(a)}>直す</button>
            {#if a.published}
              <button class="btn" disabled={busy} onclick={() => run(() => announcements.update(a.id, { published: false }), '下書きに戻しました。')}>下書きに戻す</button>
            {:else}
              <button class="btn" disabled={busy} onclick={() => run(() => announcements.update(a.id, { published: true }), 'お知らせを出しました。')}>出す</button>
            {/if}
            <details>
              <summary class="small">消す</summary>
              <p class="small muted">消すと、戻せません。読んだ人の画面からも消えます。</p>
              <button class="btn" disabled={busy} onclick={() => run(() => announcements.remove(a.id), 'お知らせを消しました。')}>消す</button>
            </details>
          </div>
        </li>
      {/each}
    </ul>
  {/if}
</section>
