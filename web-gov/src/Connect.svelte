<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<script>
  import Blocks from './Blocks.svelte';
  import Peers from './Peers.svelte';
  import Relays from './Relays.svelte';
  import { bubble, mapPeers } from './api.js';

  let { tab = 'blocks', onexpired } = $props();
</script>

<section>
  <h1>ほかのサーバー</h1>
  <div class="row small">
    <a href="#/connect/blocks" aria-current={tab === 'blocks' ? 'page' : undefined}>ブロック</a>
    <a href="#/connect/bubble" aria-current={tab === 'bubble' ? 'page' : undefined}>bubble</a>
    <a href="#/connect/relays" aria-current={tab === 'relays' ? 'page' : undefined}>リレー</a>
    <a href="#/connect/map" aria-current={tab === 'map' ? 'page' : undefined}>地図</a>
  </div>
  {#if tab === 'blocks'}
    <Blocks {onexpired} />
  {:else if tab === 'bubble'}
    {#key tab}
      <Peers
        api={bubble}
        {onexpired}
        what="bubble に入れたサーバーの投稿は、「近く」のタイムラインに一緒に並びます。"
        empty="bubble には、まだどこも入っていません。"
        addLabel="bubble に入れる"
        removeLabel="外す"
        added="bubble に入れました"
        removed="外しました"
      />
    {/key}
  {:else if tab === 'relays'}
    <Relays {onexpired} />
  {:else}
    {#key tab}
      <Peers
        api={mapPeers}
        {onexpired}
        what="地図に載せたサーバーは、公開の地図ページに「近くのサーバー」として出ます。"
        empty="地図には、まだどこも載っていません。"
        addLabel="地図に載せる"
        removeLabel="下ろす"
        added="地図に載せました"
        removed="地図から下ろしました"
      />
    {/key}
  {/if}
</section>
