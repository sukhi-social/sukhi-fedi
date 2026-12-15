<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<script>
  import { relays, ApiError, sayError } from './api.js';
  import { ago, relayText } from './format.js';

  let { onexpired } = $props();
  let items = $state(null);
  let url = $state('');
  let error = $state('');
  let busy = $state(false);
  let done = $state('');

  function fail(e) {
    if (e instanceof ApiError && e.status === 401) return onexpired();
    error = sayError(e);
  }

  function load() {
    relays.list().then((l) => (items = l)).catch(fail);
  }
  load();

  async function follow(ev) {
    ev.preventDefault();
    if (busy || url.trim() === '') return;
    busy = true;
    error = '';
    try {
      await relays.follow(url.trim());
      done = 'リレーにフォローを送りました。返事が来ると、ここに出ます。';
      url = '';
      load();
    } catch (e) {
      fail(e);
    } finally {
      busy = false;
    }
  }

  async function leave(r) {
    if (busy) return;
    busy = true;
    error = '';
    try {
      await relays.leave(r.id);
      done = 'リレーから抜けました。';
      load();
    } catch (e) {
      fail(e);
    } finally {
      busy = false;
    }
  }
</script>

<p class="small muted">リレーをフォローすると、そのリレーに集まる公開の投稿が、ここにも届くようになります。ここの公開の投稿も、リレーに流れます。</p>
{#if done}<p class="note" role="status">{done}</p>{/if}
{#if error}<p class="err" role="alert">{error}</p>{/if}

{#if !items}
  {#if !error}<p class="muted">ひらいています…</p>{/if}
{:else if items.length === 0}
  <p class="muted">フォローしているリレーは、ありません。</p>
{:else}
  <ul class="apps">
    {#each items as r (r.id)}
      <li class="card row">
        <b>{r.actor_uri}</b>
        <span class="tag {r.state === 'accepted' ? '' : 'wait'}">{relayText(r.state)}</span>
        {#if r.created_at}<span class="small muted">{ago(r.created_at)}から</span>{/if}
        <button class="btn" disabled={busy} onclick={() => leave(r)}>抜ける</button>
      </li>
    {/each}
  </ul>
{/if}

<form class="card row" onsubmit={follow}>
  <label class="small muted" for="rurl">リレーのアドレス(actor の URL)</label>
  <input id="rurl" type="url" placeholder="https://relay.example/actor" bind:value={url} autocomplete="off" />
  <button class="btn" type="submit" disabled={busy || url.trim() === ''}>フォローする</button>
</form>
