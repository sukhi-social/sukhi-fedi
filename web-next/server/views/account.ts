// SPDX-License-Identifier: AGPL-3.0-or-later
// 人の一行と、フォローのボタン。AccountRow.svelte / FollowButton.svelte の置き換え。
// フォロワーの数は、どこにも出さない。

import { html, raw, type SafeHtml } from '../html.ts';
import type { Ctx } from '../http.ts';
import type { Account, Relationship } from '../types.ts';
import { renderEmojis } from '../emoji.ts';
import { phrase } from '../phrase.ts';
import { avatar } from './parts.ts';

// 名前が無い人は、ハンドルで呼ぶ。リモートの人は user@host まで ── user だけだと、どこの誰か分からない。
export const nameOf = (a: Account) => a.display_name || a.acct || a.username;
export const nameHtml = (a: Account) => raw(renderEmojis(phrase(nameOf(a)), a.emojis));

// 押したところだけを差し替える。
export function followButton(ctx: Ctx, accountId: string, rel: Relationship): SafeHtml {
  const state = rel.following ? 'following' : rel.requested ? 'requested' : 'none';
  const label = state === 'following' ? ctx.t('follow.following') : state === 'requested' ? ctx.t('follow.requested') : ctx.t('follow.follow');
  const verb = rel.following || rel.requested ? 'unfollow' : 'follow';
  return html`<form id="follow-${accountId}" method="post" action="/accounts/${accountId}/${verb}" in-place>
    <button type="submit" class="follow-btn" data-state="${state}">${label}</button>
  </form>`;
}

// Group membership is deliberately separate from following: a follower reads,
// a member may post. The button says which one it changes.
export function groupButton(ctx: Ctx, account: Account, rel: Relationship): SafeHtml {
  const t = ctx.t;
  const member = rel.group?.member === true;
  const requested = !member && !!rel.group;
  // 閉じるのは、グループ自身が「招待だけ」「参加は受けない」と宣言したときだけ(言わなければ開いている)。
  const joinable = account.group_openness !== 'invite_only' && account.group_accepts_joins !== false;
  const state = member ? 'member' : requested ? 'requested' : joinable ? 'none' : 'closed';
  const label = state === 'member' ? t('group.leave') : state === 'requested' ? t('group.requested') : state === 'closed' ? t('group.closed') : t('group.join');
  const verb = member ? 'leave' : 'join';
  if (state === 'requested' || state === 'closed') {
    return html`<button type="button" class="follow-btn" data-state="${state}" disabled>${label}</button>`;
  }
  return html`<form method="post" action="/groups/${account.id}/${verb}" in-place up-target="#pf-actions">
    <button type="submit" class="follow-btn" data-state="${state}">${label}</button>
  </form>`;
}

// プロフィールの右上の一塊: グループなら参加、それからフォローと、「…」
// (ミュート・ブロック)。参加とフォローは別の行為なので、両方を別の字で出す。
export function profileActions(ctx: Ctx, account: Account, rel: Relationship): SafeHtml {
  const accountId = account.id;
  const t = ctx.t;
  const act = (verb: string, label: string, opts: { danger?: boolean; confirm?: string } = {}) => html`<form method="post" action="/accounts/${accountId}/${verb}" in-place up-target="#pf-actions" ${opts.confirm ? html`up-confirm="${opts.confirm}"` : ''}>
    <button type="submit" class="menu-item ${opts.danger ? 'danger' : ''}" role="menuitem">${label}</button>
  </form>`;
  return html`<div class="profile-actions" id="pf-actions">
    ${rel.blocking ? html`<span class="muted text-sm">${t('settings.blocking')}</span>` : rel.muting ? html`<span class="muted text-sm">${t('settings.muting')}</span>` : ''}
    ${!rel.blocking && account.group ? groupButton(ctx, account, rel) : ''}
    ${rel.blocking ? '' : followButton(ctx, accountId, rel)}
    <span class="boost-wrap" x-data="{ open: false }" @click.outside="open = false" @keydown.escape="open = false" @closemenus.document="open = false">
      <button type="button" class="chip" aria-haspopup="menu" :aria-expanded="open" aria-label="${t('status.more')}" @click="open = !open">…</button>
      <div class="menu boost-menu profile-menu" role="menu" x-show="open" x-cloak>
        <a class="menu-item" role="menuitem" href="/accounts/${accountId}/lists">${t('lists.addTo')}</a>
        ${act(rel.muting ? 'unmute' : 'mute', t(rel.muting ? 'profile.unmute' : 'profile.mute'))}
        ${act(rel.blocking ? 'unblock' : 'block', t(rel.blocking ? 'profile.unblock' : 'profile.block'), { danger: !rel.blocking, confirm: rel.blocking ? undefined : t('profile.confirmBlock') })}
      </div>
    </span>
  </div>`;
}

// 私的メモ。本名の下に、あなただけに見える呼び名をそっと(連合しない)。本名は上に残したまま、上書きはしない。
// 書く・直す・消すは、同じ一つの口 ── 空にして送ると、消える。長さの上限は gateway(AccountNote)と同じ。
export const NOTE_MAX = 2000;

export function noteBlock(ctx: Ctx, accountId: string, rel: Relationship): SafeHtml {
  const t = ctx.t;
  const note = rel.note?.trim() ?? '';
  return html`<div class="account-note" id="pf-note" x-data="{ open: false }">
    ${note
      ? html`<button type="button" class="account-note-line" x-show="!open" @click="open = true"><span class="account-note-tag">${t('profile.noteLabel')}</span> ${note}</button>`
      : html`<button type="button" class="account-note-add" x-show="!open" @click="open = true">${t('profile.noteAdd')}</button>`}
    <form class="account-note-edit" method="post" action="/accounts/${accountId}/note" in-place up-target="#pf-note" x-show="open" x-cloak>
      <label class="account-note-label" for="pf-note-input">${t('profile.noteLabel')}</label>
      <textarea id="pf-note-input" class="account-note-input" name="comment" rows="2" maxlength="${NOTE_MAX}" placeholder="${t('profile.notePlaceholder')}">${note}</textarea>
      <div class="account-note-actions">
        <button type="submit" class="chip">${t('profile.noteSave')}</button>
        <button type="button" class="chip" @click="open = false">${t('profile.noteCancel')}</button>
      </div>
    </form>
  </div>`;
}

// フォロー申請への答え。押したところ(通知の行、または申請の一行)だけを差し替える。
// 通知から来たときは、その通知の id も添える ── 答えたら通知は片づく(残すと、答えたボタンが出つづける)。
export function requestButtons(ctx: Ctx, accountId: string, notifId?: string): SafeHtml {
  const form = (verb: 'accept' | 'decline') => html`<form method="post" action="/requests/${accountId}/${verb}" in-place>
    ${notifId ? html`<input type="hidden" name="nf" value="${notifId}" />` : ''}
    <button type="submit" class="chip">${ctx.t(verb === 'accept' ? 'requests.approve' : 'requests.reject')}</button>
  </form>`;
  return html`<div class="request-actions">${form('accept')}${form('decline')}</div>`;
}

export function accountRow(ctx: Ctx, a: Account, rel: Relationship | null, me: Account | null): SafeHtml {
  return html`<article class="account-row">
    <a class="account-row-link" href="/@${a.acct}">
      ${avatar(a.avatar, nameOf(a))}
      <span class="stack-tight">
        <span class="display-name">${nameHtml(a)}</span>
        <span class="muted">@${a.acct}</span>
      </span>
    </a>
    ${rel && me && me.id !== a.id ? followButton(ctx, a.id, rel) : ''}
  </article>`;
}
