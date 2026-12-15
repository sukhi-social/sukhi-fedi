<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<script>
  import { emojis, ApiError, sayError } from './api.js';
  import { byCategory, parseEmojiPack, emojiErrorText } from './format.js';

  let { onexpired } = $props();
  let items = $state(null);
  let error = $state('');
  let busy = $state(false);

  // 取り込み: 貼る → 確かめる(書かない)→ 取り込む。
  let pack = $state('');
  let checked = $state(null);
  let result = $state(null);

  function fail(e) {
    if (e instanceof ApiError && e.status === 401) return onexpired();
    error = sayError(e);
  }

  function load() {
    emojis.list().then((d) => (items = d.items)).catch(fail);
  }
  load();

  async function check() {
    error = '';
    result = null;
    checked = null;
    const list = parseEmojiPack(pack);
    if (!list) {
      error = 'JSON として読めませんでした。配列か、{"emojis": [...]} の形にしてください。';
      return;
    }
    busy = true;
    try {
      checked = { list, report: await emojis.import(list, true) };
    } catch (e) {
      fail(e);
    } finally {
      busy = false;
    }
  }

  async function importNow() {
    if (!checked || busy) return;
    busy = true;
    error = '';
    try {
      result = await emojis.import(checked.list, false);
      checked = null;
      pack = '';
      load();
    } catch (e) {
      fail(e);
    } finally {
      busy = false;
    }
  }

  const failures = (r) => r.results.filter((x) => x.status !== 'ok');
</script>

<section>
  <h1>絵文字</h1>
  {#if error}<p class="err" role="alert">{error}</p>{/if}

  <details class="card">
    <summary>まとめて取り込む</summary>
    <p class="small muted">
      shortcode・image_url・category・aliases を並べた JSON を貼ってください。同じ名前の絵文字は、画像とカテゴリーが上書きされます。まず書かずに確かめます。
    </p>
    <textarea aria-label="絵文字の JSON" rows="6" placeholder={'[{"shortcode": "blobcat", "image_url": "https://…/blobcat.png", "category": "Cats"}]'} bind:value={pack}></textarea>
    <div class="row"><button class="btn" disabled={busy || pack.trim() === ''} onclick={check}>確かめる</button></div>
    {#if checked}
      <p class="small">{checked.report.imported} 個を取り込めます{checked.report.failed ? `。${checked.report.failed} 個は取り込めません` : ''}。</p>
      {#if checked.report.failed}
        <ul class="small">{#each failures(checked.report) as f}<li>:{f.shortcode ?? `#${f.index + 1}`}: {emojiErrorText(f.error)}</li>{/each}</ul>
      {/if}
      {#if checked.report.imported > 0}
        <div class="row"><button class="btn" disabled={busy} onclick={importNow}>{checked.report.imported} 個を取り込む</button></div>
      {/if}
    {/if}
  </details>

  {#if result}
    <p class="note" role="status">{result.imported} 個を取り込みました{result.failed ? `(${result.failed} 個は取り込めませんでした)` : ''}。</p>
  {/if}

  {#if !items}
    {#if !error}<p class="muted">ひらいています…</p>{/if}
  {:else if items.length === 0}
    <p class="muted">このサーバーの絵文字は、まだありません。</p>
  {:else}
    <p class="muted">{items.length} 個。</p>
    {#each byCategory(items) as g (g.category)}
      <h2>{g.category || 'カテゴリーなし'}</h2>
      <ul class="emoji-grid">
        {#each g.emojis as e (e.shortcode)}
          <li title={e.aliases?.length ? `別名: ${e.aliases.join('、')}` : ''}>
            <img src={e.static_url} alt="" width="32" height="32" loading="lazy" referrerpolicy="no-referrer" />
            <span class="small">:{e.shortcode}:</span>
            {#if e.visible_in_picker === false}<span class="tag wait">選ぶ欄に出しません</span>{/if}
          </li>
        {/each}
      </ul>
    {/each}
  {/if}
</section>

<style>
  .emoji-grid {
    list-style: none;
    padding: 0;
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(9rem, 1fr));
    gap: 0.5rem;
  }
  .emoji-grid li {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 0.25rem;
    overflow-wrap: anywhere;
    text-align: center;
  }
</style>
