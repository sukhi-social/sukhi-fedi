<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<script>
  import { invites, ApiError, sayError } from './api.js';
  import { config } from './config.js';
  import { ago, until, inviteLink, inviteState, endOfDay } from './format.js';

  let { onexpired } = $props();
  let items = $state(null);
  let error = $state('');
  let busy = $state(false);
  let made = $state(null);
  let copied = $state('');

  let maxUses = $state(1);
  let onBehalf = $state('');
  let note = $state('');
  let expires = $state('');

  function fail(e) {
    if (e instanceof ApiError && e.status === 401) return onexpired();
    error = sayError(e);
  }

  function load() {
    invites.list().then((l) => (items = l)).catch(fail);
  }
  load();

  async function create(ev) {
    ev.preventDefault();
    if (busy) return;
    busy = true;
    error = '';
    made = null;
    const opts = { max_uses: Math.max(1, Math.floor(Number(maxUses) || 1)) };
    if (onBehalf.trim()) opts.on_behalf = onBehalf.trim();
    if (note.trim()) opts.note = note.trim();
    const at = endOfDay(expires);
    if (at) opts.expires_at = at;
    try {
      made = await invites.create(opts);
      note = '';
      onBehalf = '';
      expires = '';
      maxUses = 1;
      load();
    } catch (e) {
      if (e instanceof ApiError && e.code === 'validation_failed') {
        error = opts.on_behalf
          ? `@${opts.on_behalf.replace(/^@/, '')} という人が、ここに見つかりませんでした。名前を確かめてください。`
          : '人数か期限が、受け付けられませんでした(期限は、あした以降にしてください)。';
      } else fail(e);
    } finally {
      busy = false;
    }
  }

  const link = (code) => inviteLink(config().apiBase, code);

  async function copy(code) {
    try {
      await navigator.clipboard.writeText(link(code));
      copied = code;
    } catch {
      copied = '';
    }
  }
</script>

<section>
  <h1>招待コード</h1>
  <p class="small muted">招待のリンクを渡すと、その人は申し込みを待たずに、ここに入れます。</p>

  <form class="card" onsubmit={create}>
    <div class="row">
      <label class="small muted" for="imax">使える人数</label>
      <input id="imax" type="number" min="1" step="1" bind:value={maxUses} style="width:5em" />
      <label class="small muted" for="iexp">期限(なしでもよい)</label>
      <input id="iexp" type="date" bind:value={expires} />
    </div>
    <div class="row">
      <label class="small muted" for="iwho">だれの名前で迎えるか(なしなら、あなた)</label>
      <input id="iwho" type="text" placeholder="@username" bind:value={onBehalf} autocomplete="off" />
    </div>
    <input aria-label="メモ(自分たち用、相手には見えません)" placeholder="メモ(自分たち用、相手には見えません)" type="text" bind:value={note} maxlength="200" />
    <div class="row"><button class="btn" type="submit" disabled={busy}>招待コードを作る</button></div>
  </form>

  {#if made}
    <div class="note" role="status">
      <p>作りました。このリンクを渡してください。</p>
      <p class="row"><code>{link(made.code)}</code> <button class="btn" onclick={() => copy(made.code)}>{copied === made.code ? 'コピーしました' : 'コピー'}</button></p>
    </div>
  {/if}
  {#if error}<p class="err" role="alert">{error}</p>{/if}

  {#if !items}
    {#if !error}<p class="muted">ひらいています…</p>{/if}
  {:else if items.length === 0}
    <p class="muted">招待コードは、まだありません。</p>
  {:else}
    <ul class="apps">
      {#each items as c (c.id)}
        <li class="card">
          <span class="row">
            <code>{c.code}</code>
            <span class="tag {c.state === 'open' ? '' : 'wait'}">{inviteState(c.state)}</span>
            <span class="small muted">{c.uses_count} / {c.max_uses} 人</span>
            {#if c.state === 'open'}<button class="btn" onclick={() => copy(c.code)}>{copied === c.code ? 'コピーしました' : 'リンクをコピー'}</button>{/if}
          </span>
          <span class="meta small muted">
            {#if c.created_at}<span>作成: {ago(c.created_at)}{c.issued_by ? `(@${c.issued_by.username})` : ''}</span>{/if}
            {#if c.on_behalf_of}<span>@{c.on_behalf_of.username} の名前で</span>{/if}
            {#if c.expires_at && c.state === 'open'}<span>期限: {until(c.expires_at)}</span>{/if}
            {#if c.note}<span>{c.note}</span>{/if}
          </span>
          {#if c.used_by?.length}
            <span class="small muted">使った人: {c.used_by.map((u) => (u.account ? '@' + u.account.username : '(消えた人)')).join('、')}</span>
          {/if}
        </li>
      {/each}
    </ul>
  {/if}
</section>
