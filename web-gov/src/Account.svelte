<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<script>
  import { accounts, ApiError, sayError } from './api.js';
  import { ago } from './format.js';

  let { id, onexpired } = $props();
  let account = $state(null);
  let error = $state('');
  let busy = $state(false);
  let reason = $state('');
  let done = $state('');

  function fail(e) {
    if (e instanceof ApiError && e.status === 401) return onexpired();
    error = sayError(e);
  }

  $effect(() => {
    account = null;
    done = '';
    error = '';
    accounts.show(id).then((a) => (account = a)).catch(fail);
  });

  async function act(kind) {
    if (busy) return;
    if (kind === 'suspend' && reason.trim() === '') return;
    busy = true;
    error = '';
    try {
      account =
        kind === 'suspend'
          ? await accounts.suspend(id, reason.trim())
          : kind === 'unsuspend'
            ? await accounts.unsuspend(id)
            : kind === 'promote'
              ? await accounts.promote(id)
              : await accounts.demote(id);
      done = {
        suspend: 'このアカウントを止めました。',
        unsuspend: '止めるのをやめました。',
        promote: '管理する人にしました。',
        demote: '管理する人から外しました。'
      }[kind];
      reason = '';
    } catch (e) {
      fail(e);
    } finally {
      busy = false;
    }
  }
</script>

<section>
  <p class="small"><a href="#/accounts">← 利用者</a></p>
  {#if error && !account}
    <p class="err" role="alert">{error}</p>
  {:else if !account}
    <p class="muted">ひらいています…</p>
  {:else}
    <h1>{account.display_name || account.username}</h1>
    <p class="small muted">
      @{account.acct}{#if account.created_at} · {ago(account.created_at)}から{/if}
      {#if account.url} · <a href={account.url} rel="noopener noreferrer nofollow" target="_blank">プロフィール</a>{/if}
    </p>
    <div class="row">
      {#if account.suspended}<span class="tag wait">止めています</span>{/if}
      {#if account.is_admin}<span class="tag">管理する人</span>{/if}
      {#if account.is_bot}<span class="tag">bot</span>{/if}
    </div>
    {#if account.suspended}
      <dl class="meta-list small muted card">
        {#if account.suspended_at}<div><dt>止めた日</dt><dd>{ago(account.suspended_at)}</dd></div>{/if}
        <div><dt>理由</dt><dd>{account.suspension_reason || '(書いていません)'}</dd></div>
      </dl>
    {/if}

    {#if done}<p class="note" role="status">{done}</p>{/if}

    {#if account.suspended}
      <div class="card">
        <p class="small muted">止めるのをやめると、この人は、また書いたり読んだりできます。</p>
        <div class="row"><button class="btn" disabled={busy} onclick={() => act('unsuspend')}>止めるのをやめる</button></div>
      </div>
    {:else}
      <details>
        <summary>このアカウントを止める</summary>
        <div class="card" style="margin-top:.6rem">
          <p class="small muted">理由は、あとで見直す人のために書きます。だれがいつ止めたかと一緒に、記録に残ります。</p>
          <textarea aria-label="止める理由" bind:value={reason} maxlength="500"></textarea>
          <div class="row"><button class="btn" disabled={busy || reason.trim() === ''} onclick={() => act('suspend')}>止める</button></div>
        </div>
      </details>
    {/if}

    <details>
      <summary>{account.is_admin ? '管理する人から外す' : '管理する人にする'}</summary>
      <div class="card" style="margin-top:.6rem">
        <p class="small muted">
          {account.is_admin
            ? '外すと、この人は gov と /admin に入れなくなります。'
            : '管理する人は、通報・申し込み・ブロックなど、ここにあるすべてを扱えます。信頼している人だけにしてください。'}
        </p>
        <div class="row">
          <button class="btn" disabled={busy} onclick={() => act(account.is_admin ? 'demote' : 'promote')}>
            {account.is_admin ? '外す' : '管理する人にする'}
          </button>
        </div>
      </div>
    </details>
    {#if error}<p class="err" role="alert">{error}</p>{/if}
  {/if}
</section>
