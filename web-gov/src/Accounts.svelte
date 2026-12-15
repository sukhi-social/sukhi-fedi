<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<script>
  import { accounts, ApiError, sayError } from './api.js';
  import { ago } from './format.js';

  let { filter = 'all', onexpired } = $props();
  let items = $state(null);
  let total = $state(0);
  let error = $state('');
  let username = $state('');

  function load() {
    items = null;
    error = '';
    accounts
      .list(filter, username)
      .then((d) => {
        items = d.items;
        total = d.pagination?.total ?? d.items.length;
      })
      .catch((e) => {
        if (e instanceof ApiError && e.status === 401) return onexpired();
        error = sayError(e);
      });
  }

  $effect(() => {
    filter;
    load();
  });

  function search(ev) {
    ev.preventDefault();
    load();
  }
</script>

<section>
  <h1>利用者</h1>
  <div class="row small">
    <a href="#/accounts" aria-current={filter === 'all' ? 'page' : undefined}>みんな</a>
    <a href="#/accounts/suspended" aria-current={filter === 'suspended' ? 'page' : undefined}>止めている人</a>
    <a href="#/accounts/admins" aria-current={filter === 'admins' ? 'page' : undefined}>管理する人</a>
  </div>
  <form class="row" onsubmit={search}>
    <label class="small muted" for="uname">ユーザー名の頭で探す</label>
    <input id="uname" type="search" bind:value={username} autocomplete="off" />
    <button class="btn" type="submit">探す</button>
  </form>
  {#if error}
    <p class="err" role="alert">{error}</p>
  {:else if !items}
    <p class="muted">ひらいています…</p>
  {:else if items.length === 0}
    <p class="muted">あてはまる人は、いません。</p>
  {:else}
    <p class="muted">{total} 人{total > items.length ? `(はじめの ${items.length} 人を出しています)` : ''}。</p>
    <ul class="apps">
      {#each items as a (a.id)}
        <li>
          <a class="app" href={`#/accounts/id/${encodeURIComponent(a.id)}`}>
            <span class="row">
              <b>{a.display_name || a.username}</b><span class="small muted">@{a.acct}</span>
              {#if a.suspended}<span class="tag wait">止めています</span>{/if}
              {#if a.is_admin}<span class="tag">管理する人</span>{/if}
              {#if a.is_bot}<span class="tag">bot</span>{/if}
            </span>
            {#if a.created_at}<span class="meta"><span>{ago(a.created_at)}から</span></span>{/if}
          </a>
        </li>
      {/each}
    </ul>
  {/if}
</section>
