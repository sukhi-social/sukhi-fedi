// SPDX-License-Identifier: AGPL-3.0-or-later
// 書く・押す頁: 書く(compose)、押す(お気に入り・ブースト・しおり…)、フォロー、通知。
//
// 投稿は、すぐには上がらない。gateway の scheduled_at を使って、約四半刻(POST_DELAY_MIN)あとに
// 上がる ── そのあいだは「お預かり」として、見直せて、とりやめられる。送信ボタンの前の、深呼吸。

import { config } from '../config.ts';
import { gw, gwJson, gwPage, GatewayError } from '../gateway.ts';
import { html, raw, type SafeHtml } from '../html.ts';
import { ok, redirect, route, type Ctx, type Reply } from '../http.ts';
import { DIRECT, dividerAfter, markerOf, pace } from '../notify.ts';
import { saveSession, setMe } from '../session.ts';
import { delayWords, timeWords } from '../time.ts';
import type { Account, Notification, Poll, Relationship, Status } from '../types.ts';
import { layout } from '../views/layout.ts';
import { avatar } from '../views/parts.ts';
import { mediaStrings } from '../views/media.ts';
import { followButton, nameHtml, nameOf, noteBlock, profileActions, requestButtons } from '../views/account.ts';
import { clipCard } from '../views/clips.ts';
import { pollBlock, statusCard } from '../views/status.ts';
import { byCategory, customEmojis } from '../customEmojis.ts';
import { attachedFiles, backOr, failText, needMe, replyAcctsFor, uploadAttached } from './shared.ts';
import { pruneDraft, readDraft } from './draft.ts';
import { FILTERS } from './read.ts';
import { renderEmojis } from '../emoji.ts';

// ── 押す ────────────────────────────────────────────────────────
const TOGGLES = new Set(['favourite', 'unfavourite', 'reblog', 'unreblog', 'bookmark', 'unbookmark']);

async function cardFor(ctx: Ctx, me: Account, s: Status, note?: string): Promise<SafeHtml> {
  // reblog / unreblog が、包んだ側を返しても、押したのは元の投稿。
  const shown = s.reblog ?? s;
  // クリップの一枚のなかで押されたなら、返すのは、その一枚の姿(投稿のカードではなく)。
  if (/#clip-[\w-]+/.test(ctx.upTarget ?? '')) return clipCard(ctx, me, shown);
  const replyAccts = await replyAcctsFor(ctx, [shown]);
  // ブーストの行のなかで押されたなら、差し替え先はその行の id。
  // 同じ投稿が単独の行にも居ても、押した行だけが変わる。
  const m = /#(bst-[\w-]+-inner)\b/.exec(ctx.upTarget ?? '');
  return statusCard(ctx, shown, { me, replyAccts, note, domId: m ? m[1] : undefined });
}

route('POST', '/statuses/:id/:verb', async (ctx) => {
  const me = await needMe(ctx);
  const id = encodeURIComponent(ctx.params.id);
  const verb = ctx.params.verb;

  if (TOGGLES.has(verb)) {
    const s = await gwJson<Status>(ctx, 'POST', `/api/v1/statuses/${id}/${verb}`, { json: {} });
    return backOr(ctx, await cardFor(ctx, me, s));
  }
  if (verb === 'delete') {
    await gw(ctx, 'DELETE', `/api/v1/statuses/${id}`);
    // 消えたところには、空の印だけが残る(Unpoly が差し替える先)。
    return backOr(ctx, html`<div id="st-${ctx.params.id}"></div>`);
  }
  if (verb === 'report') {
    const f = await ctx.form();
    await gw(ctx, 'POST', '/api/v1/reports', { json: { account_id: String(f.get('account_id') ?? ''), status_ids: [ctx.params.id] } });
    const s = await gwJson<Status>(ctx, 'GET', `/api/v1/statuses/${id}`, { auth: 'optional' });
    return backOr(ctx, await cardFor(ctx, me, s, ctx.t('status.reported')));
  }
  if (verb === 'react') {
    const f = await ctx.form();
    const emoji = encodeURIComponent(String(f.get('emoji') ?? ''));
    const s = await gwJson<Status>(ctx, f.get('on') === '1' ? 'PUT' : 'DELETE', `/api/v1/sukhi/statuses/${id}/react/${emoji}`);
    return backOr(ctx, await cardFor(ctx, me, s));
  }
  return redirect('/');
});

// ── ホームのデフォルトの絞りこみ ─────────────────────────────────
// フィルターの窓の「これをデフォルトにする」。フォームに出ている絞りこみを、そのまま gateway の
// home_filter に置く(`reset=1` なら外す)。ホームを開いたとき、最初にかかるのがこれ。
// 値を確かめる(知らない名前を捨てる)のは gateway。ここは、フォームの形を写すだけ。
route('POST', '/timeline/default', async (ctx) => {
  const t = ctx.t;
  await needMe(ctx);
  const f = await ctx.form();
  const clear = f.get('reset') === '1';
  const value = clear ? '' : FILTERS.filter((k) => f.get(k) === '1').join(',');
  const fd = new FormData();
  fd.set('home_filter', value);
  try {
    const updated = await gwJson<Account>(ctx, 'PATCH', '/api/v1/accounts/update_credentials', { form: fd });
    setMe(ctx.sess(), updated);
    ctx.flash('notice', t(clear || !value ? 'timeline.defaultCleared' : 'timeline.defaultSaved'));
  } catch (e) {
    if (!(e instanceof GatewayError || e instanceof TypeError)) throw e;
    ctx.flash('error', failText(ctx, e));
  }
  return redirect('/timeline?kind=home');
});

// 私的メモ(プロフィールの、本名の下)。連合しない、あなただけの呼び名。空にして送ると、消える。
// 下の `/accounts/:id/:verb` より先に置く(あちらは、どんな名前も受けてしまう)。
route('POST', '/accounts/:id/note', async (ctx) => {
  await needMe(ctx);
  const comment = String((await ctx.form()).get('comment') ?? '').trim();
  try {
    const rel = await gwJson<Relationship>(ctx, 'POST', `/api/v1/accounts/${encodeURIComponent(ctx.params.id)}/note`, { json: { comment } });
    return backOr(ctx, noteBlock(ctx, ctx.params.id, rel));
  } catch (e) {
    if (!(e instanceof GatewayError || e instanceof TypeError)) throw e;
    ctx.flash('error', failText(ctx, e));
    return backOr(ctx, null);
  }
});

// フォロー・ミュート・ブロック。ミュートとブロックは、プロフィールの「…」と、設定の一覧から来る。
//  ・プロフィールからなら、フォローの状態も変わりうる(ブロックはフォローを外す)ので、右上の一塊を返す。
//  ・一覧からなら(`row` に、その行の id)、解いた行を空にして返す。
const MODERATION = new Set(['mute', 'unmute', 'block', 'unblock']);

route('POST', '/groups/:id/:verb', async (ctx) => {
  await needMe(ctx);
  const verb = ctx.params.verb;
  if (verb !== 'join' && verb !== 'leave') return redirect('/');
  const id = encodeURIComponent(ctx.params.id);
  await gwJson<Relationship>(ctx, 'POST', `/api/v1-bonfire/groups/${id}/${verb}`, { json: {} });
  const [account, rels] = await Promise.all([
    gwJson<Account>(ctx, 'GET', `/api/v1/accounts/${id}`),
    gwJson<Relationship[]>(ctx, 'GET', '/api/v1/accounts/relationships', { query: { 'id[]': ctx.params.id } })
  ]);
  return backOr(ctx, profileActions(ctx, account, rels[0]));
});

route('POST', '/accounts/:id/:verb', async (ctx) => {
  await needMe(ctx);
  const verb = ctx.params.verb;
  const isFollow = verb === 'follow' || verb === 'unfollow';
  if (!isFollow && !MODERATION.has(verb)) return redirect('/');
  const rel = await gwJson<Relationship>(ctx, 'POST', `/api/v1/accounts/${encodeURIComponent(ctx.params.id)}/${verb}`, { json: {} });
  if (isFollow) return backOr(ctx, followButton(ctx, ctx.params.id, rel));
  const row = String((await ctx.form()).get('row') ?? '').replace(/[^\w-]/g, '');
  if (row) return backOr(ctx, html`<article class="account-row" id="${row}"></article>`);
  const account = await gwJson<Account>(ctx, 'GET', `/api/v1/accounts/${encodeURIComponent(ctx.params.id)}`);
  return backOr(ctx, profileActions(ctx, account, rel));
});

// ── 書く(compose) ──────────────────────────────────────────────
// failed: gateway が上げられなかった(本文が断られた)とき、その短い理由。Mastodon には無い欄。
type Scheduled = { id: string; scheduled_at: string; params?: { text?: string }; failed?: string | null };
type Held = { id: string; text: string; at: string; failed?: boolean };

// 題の上限。gateway(`Notes.Create` の @title_max)と同じ数。
const ARTICLE_TITLE_MAX = 120;

const POLL_EXPIRES: [number, 'compose.pollH1' | 'compose.pollD1' | 'compose.pollD3' | 'compose.pollD7'][] = [
  [3600, 'compose.pollH1'],
  [86400, 'compose.pollD1'],
  [259200, 'compose.pollD3'],
  [604800, 'compose.pollD7']
];

type ComposeView = {
  values?: {
    status?: string; spoiler?: string; sensitive?: boolean; visibility?: string; poll?: string[]; pollExpires?: string; pollMultiple?: boolean;
    title?: string; asArticle?: boolean;
  };
  // 'article' のとき、題つきの長い文章を書く形。返信・引用のなかでは、ひとこと。
  kind?: 'note' | 'article';
  replyId?: string;
  quoteId?: string;
  groupId?: string;
  error?: string;
};

// お預かりの一覧。gateway が一覧の口を持っていればそれを、無ければ手元のひかえ(未来のものだけ)を。
async function heldList(ctx: Ctx): Promise<Held[]> {
  try {
    const list = await gwJson<Scheduled[]>(ctx, 'GET', '/api/v1/scheduled_statuses');
    if (Array.isArray(list)) return list.map((s) => ({ id: s.id, text: s.params?.text ?? '', at: s.scheduled_at, failed: !!s.failed }));
  } catch {
    // 一覧の口が無い(または落ちている)。手元のひかえへ。
  }
  const now = Date.now();
  return (ctx.session?.pending ?? []).filter((p) => Date.parse(p.at) > now);
}

async function composePage(ctx: Ctx, me: Account, v: ComposeView = {}, status = 200): Promise<Reply> {
  const t = ctx.t;
  const q = ctx.url.searchParams;
  const replyId = v.replyId ?? q.get('reply_to') ?? undefined;
  const quoteId = v.quoteId ?? q.get('quote') ?? undefined;
  const groupId = v.groupId ?? q.get('group') ?? q.get('group_id') ?? undefined;

  const fetchOne = (id?: string) =>
    id ? gwJson<Status>(ctx, 'GET', `/api/v1/statuses/${encodeURIComponent(id)}`, { auth: 'optional' }).catch(() => null) : Promise.resolve(null);
  // 記事は、返信でも引用でもない、はじめの文章だけ。
  const kind: 'note' | 'article' = !replyId && !quoteId && (v.kind ?? q.get('kind')) === 'article' ? 'article' : 'note';
  const article = kind === 'article';
  // 他のアプリの「共有」から来たとき(manifest の share_target)は、題・本文・URL を、重ならないように置く。
  const shared = [...new Set(['title', 'text', 'url'].map((k) => (q.get(k) ?? '').trim()).filter(Boolean))].join('\n');
  // 書きかけが戻るのは、はじめの一通(返信でも引用でも記事でも、共有からでも、失敗して返ってきた頁でもない)だけ。
  const note = !replyId && !quoteId && !article;
  const [replyTo, quoteOf, held, emojis, draft, group] = await Promise.all([
    fetchOne(replyId), fetchOne(quoteId), heldList(ctx), customEmojis(ctx),
    note && !shared && !v.values ? readDraft(ctx) : Promise.resolve(null),
    groupId ? gwJson<Account>(ctx, 'GET', `/api/v1/accounts/${encodeURIComponent(groupId)}`).catch(() => null) : Promise.resolve(null)
  ]);
  if (draft) v = { ...v, values: draft };
  const emojiGroups = byCategory(emojis);

  // 返信は、相手の @ を頭に置いて始める(自分への返信は、置かない)。
  const text = v.values?.status ?? (replyTo && replyTo.account.acct !== me.acct ? `@${replyTo.account.acct} ` : shared);
  const vis = v.values?.visibility ?? 'public';
  const visLabels: [string, string][] = [
    ['public', t('compose.visPublic')],
    ['unlisted', t('compose.visUnlisted')],
    ['private', t('compose.visPrivate')],
    ['direct', t('compose.visDirect')]
  ];
  const when = delayWords(config.postDelayMin, ctx.locale);

  const body = html`<header class="timeline page-head"><h1>${t('nav.compose')}</h1></header>
    <div class="timeline stack">
      ${!replyId && !quoteId
        ? html`<nav class="tabs" aria-label="${t('compose.kindLabel')}">
            <a class="tab" href="/compose" aria-current="${article ? null : 'true'}">${t('compose.kindNote')}</a>
            <a class="tab" href="/compose?kind=article" aria-current="${article ? 'true' : null}">${t('compose.kindArticle')}</a>
          </nav>`
        : ''}
      <form class="composer composer-page ${article ? 'composer-article' : ''}" method="post" action="/compose" enctype="multipart/form-data" x-data="composeAssist({ cw: ${String(!!v.values?.spoiler)}, draft: '${article ? 'article' : ''}', note: ${String(note)}, restored: ${String(!!draft)}, s: ${JSON.stringify(mediaStrings(t))} })" @paste.document="onPaste($event)" @dragover.window="onDragOver($event)" @drop.window="onDrop($event)" ${article ? raw('@input.debounce.400ms="save()" @submit="sent()"') : note ? raw('@input.debounce.600ms="saveNote()" @submit="holdSave()"') : ''}>
        ${article ? html`<input type="hidden" name="kind" value="article" />` : ''}
        ${replyId ? html`<input type="hidden" name="in_reply_to_id" value="${replyId}" />` : ''}
        ${quoteId ? html`<input type="hidden" name="quote_id" value="${quoteId}" />` : ''}
        ${groupId && group ? html`<input type="hidden" name="group_id" value="${groupId}" />` : ''}
        ${quoteOf
          ? html`<p class="composer-reply"><span>${t('compose.quoting', { acct: quoteOf.account.acct })}</span><a class="chip" href="/compose">${t('compose.cancel')}</a></p>
              <div class="quote-card"><div class="quote-head">${avatar(quoteOf.account.avatar, nameOf(quoteOf.account), 'quote-avatar')}<span class="quote-name">${nameHtml(quoteOf.account)}</span><span class="quote-acct">@${quoteOf.account.acct}</span></div>
              <div class="quote-content">${raw(renderEmojis(quoteOf.content, quoteOf.emojis))}</div></div>`
          : replyTo
            ? html`<p class="composer-reply"><span>${t('compose.replyTo', { acct: replyTo.account.acct })}</span><a class="chip" href="/compose">${t('compose.cancel')}</a></p>`
            : ''}
        ${group ? html`<p class="composer-reply"><span>${t('group.writingIn', { acct: group.acct })}</span><a class="chip" href="/compose">${t('compose.cancel')}</a></p>` : ''}
        ${v.error ? html`<p class="error" role="alert">${v.error}</p>` : ''}

        <p class="composer-reply" x-show="restored" x-cloak>
          <span>${t('compose.draftRestored')}</span><button type="button" class="chip" @click="discard()">${t('compose.discardDraft')}</button>
        </p>
        ${article
          ? html`<label class="stack-tight title-field">
                <span class="visually-hidden">${t('compose.titleLabel')}</span>
                <input type="text" name="title" x-ref="title" value="${v.values?.title ?? ''}" maxlength="${ARTICLE_TITLE_MAX}" required autofocus placeholder="${t('compose.titlePlaceholder')}" />
              </label>`
          : html`<label class="stack-tight" x-show="cw" x-cloak>
              <span>${t('compose.spoilerLabel')}</span>
              <input type="text" name="spoiler_text" value="${v.values?.spoiler ?? ''}" placeholder="${t('compose.spoilerPlaceholder')}" maxlength="80" />
            </label>`}

        <label class="stack-tight ${article ? 'article-body' : ''}">
          <span class="visually-hidden">${t('compose.bodyLabel')}</span>
          <textarea name="status" class="grows" rows="${article ? 14 : 6}" required ${article ? '' : raw('autofocus :required="items.length === 0"')} x-ref="body" @input.debounce.250ms="suggest()" placeholder="${article ? t('compose.articlePlaceholder') : replyTo ? t('compose.placeholderReply') : t('compose.placeholderNew')}">${text}</textarea>
        </label>
        ${article ? html`<p class="composer-hint">${t('compose.articleHint')}</p>` : ''}
        <div class="suggest-host" x-show="hits" x-cloak x-html="hits" @click="pick($event)"></div>
        ${emojiGroups.length
          ? html`<details class="composer-more">
              <summary>${t('compose.emoji')}</summary>
              ${emojiGroups.map(
                ([cat, list]) => html`<p class="muted text-sm">${cat ?? t('emojiPicker.uncategorized')}</p>
                  <div class="emoji-grid">${list.map((e) => html`<button type="button" class="emoji-btn" title=":${e.shortcode}:" aria-label=":${e.shortcode}:" @click="ins(':${e.shortcode}:')"><img class="emoji" src="${e.static_url ?? e.url}" alt="" loading="lazy" /></button>`)}</div>`
              )}
            </details>`
          : ''}

        ${article
          ? html`<fieldset class="wire">
              <legend>${t('compose.wireLegend')}</legend>
              <label>
                <input type="radio" name="as_article" value="1" ${v.values?.asArticle === false ? '' : raw('checked')} />
                <b>${t('compose.wireArticle')}</b>
                <small>${t('compose.wireArticleNote')}</small>
              </label>
              <label>
                <input type="radio" name="as_article" value="0" ${v.values?.asArticle === false ? raw('checked') : ''} />
                <b>${t('compose.wireNote')}</b>
                <small>${t('compose.wireNoteNote')}</small>
              </label>
            </fieldset>`
          : html`<details class="composer-more">
          <summary>${t('compose.more')}</summary>
          <div class="composer-more-row">
            <label class="stack-tight"><input type="checkbox" x-model="cw" /><span>${t('compose.fold')}</span></label>
            <label class="stack-tight"><input type="checkbox" name="sensitive" value="1" ${v.values?.sensitive ? raw('checked') : ''} /><span>${t('compose.sensitive')}</span></label>
          </div>
        </details>

        <details class="composer-more" ${v.values?.poll?.some((x) => x) ? raw('open') : ''}>
          <summary>${t('compose.poll')}</summary>
          <div class="stack-tight">
            ${[0, 1, 2, 3].map((i) => html`<label class="stack-tight"><span class="visually-hidden">${t('compose.pollOption', { n: i + 1 })}</span>
              <input type="text" name="poll_option" maxlength="50" value="${v.values?.poll?.[i] ?? ''}" placeholder="${t('compose.pollOption', { n: i + 1 })}" /></label>`)}
            <label class="stack-tight"><span>${t('compose.pollDuration')}</span>
              <select name="poll_expires">${POLL_EXPIRES.map(([sec, key]) => html`<option value="${sec}" ${String(sec) === (v.values?.pollExpires ?? '86400') ? raw('selected') : ''}>${t(key)}</option>`)}</select>
            </label>
            <label class="stack-tight"><input type="checkbox" name="poll_multiple" value="1" ${v.values?.pollMultiple ? raw('checked') : ''} /><span>${t('compose.pollMultiple')}</span></label>
          </div>
        </details>`}

        <div class="composer-row">
          <label class="chip">${t('compose.addImage')}
            <input type="file" name="files" x-ref="files" accept="image/*,video/*,audio/*" multiple hidden @change="onFiles($event)" />
          </label>
          <label class="stack-tight">
            <span class="visually-hidden">${t('compose.visLabel')}</span>
            <select name="visibility">${visLabels.filter(([val]) => (group ? val === 'public' : !(article && val === 'direct'))).map(([val, label]) => html`<option value="${val}" ${val === vis ? raw('selected') : ''}>${label}</option>`)}</select>
          </label>
          <button type="submit" class="btn primary px-6 py-2" :disabled="notReady()">${article ? t('compose.submitArticle') : t('compose.submit')}</button>
        </div>
        <p class="composer-hint paste-hint">${t('compose.pasteHint')}</p>
        <p class="composer-hint" x-show="busy > 0" x-cloak>${t('compose.preparing')}</p>
        <p class="composer-hint" role="status" aria-live="polite" x-show="note" x-cloak x-text="note"></p>
        <ul class="media-cards" x-show="items.length" x-cloak>
          <template x-for="(it, i) in items" :key="it.id">
            <li class="media-card" :class="{ 'media-over': it.over }">
              <img class="media-thumb" x-show="it.thumb" :src="it.thumb" alt="" />
              <span class="media-thumb media-thumb-file muted text-sm" x-show="!it.thumb" x-text="it.name"></span>
              <div class="media-card-body stack-tight">
                <p class="muted text-sm" x-text="it.label"></p>
                <p class="media-over-note" role="alert" x-show="it.over" x-cloak>${t('settings.fileTooLarge')}</p>
                <label class="stack-tight">
                  <span class="visually-hidden">${t('compose.altLabel')}</span>
                  <input type="text" name="alt" x-model="it.alt" maxlength="1500" placeholder="${t('compose.altPlaceholder')}" />
                </label>
                <div class="media-actions">
                  <button type="button" class="chip" x-show="it.editable" @click="rotate(i, -1)" aria-label="${t('compose.rotateL')}" title="${t('compose.rotateL')}">↺</button>
                  <button type="button" class="chip" x-show="it.editable" @click="rotate(i, 1)" aria-label="${t('compose.rotateR')}" title="${t('compose.rotateR')}">↻</button>
                  <button type="button" class="chip" x-show="it.editable" @click="cropItem(i)">${t('compose.crop')}</button>
                  <button type="button" class="chip" @click="remove(i)">${t('compose.removeMedia')}</button>
                </div>
              </div>
            </li>
          </template>
        </ul>
        <p class="composer-hint">${config.postDelayMin > 0 ? t('compose.queuedHint', { when }) : ''}</p>
      </form>

      ${held.length
        ? html`<section class="held" aria-label="${t('compose.holding')}">
            <h2 class="muted">${t('compose.holding')}</h2>
            ${held.map(
              (h) => html`<article class="held-item">
                <p class="held-text">${[...h.text].length > 140 ? `${[...h.text].slice(0, 140).join('')}…` : h.text}</p>
                <p class="muted">${h.failed
                  ? t('compose.holdingFailed')
                  : t('compose.holdingUntil', { when: timeWords(h.at, ctx.locale, new Date(), ctx.tz) })}</p>
                <form method="post" action="/compose/withdraw">
                  <input type="hidden" name="id" value="${h.id}" />
                  <button type="submit" class="chip">${t('compose.withdraw')}</button>
                </form>
              </article>`
            )}
          </section>`
        : ''}
    </div>`;
  return ok(layout(ctx, { title: t('nav.compose'), me, body }), status);
}

route('GET', '/compose', async (ctx) => composePage(ctx, await needMe(ctx)));

route('POST', '/compose', async (ctx) => {
  const t = ctx.t;
  const me = await needMe(ctx);
  const f = await ctx.form();
  const str = (k: string) => String(f.get(k) ?? '');
  const text = str('status').trim();
  const pollOptions = f.getAll('poll_option').map((x) => String(x).trim());
  // 記事(題つきの長い文章)。返信・引用のなかでは書けない ── 画面にも出さない。
  const article = str('kind') === 'article' && !str('in_reply_to_id') && !str('quote_id');
  const title = article ? str('title').trim() : '';
  const values = {
    status: str('status'), spoiler: str('spoiler_text'), sensitive: f.get('sensitive') === '1', visibility: str('visibility') || 'public',
    poll: pollOptions, pollExpires: str('poll_expires'), pollMultiple: f.get('poll_multiple') === '1',
    title, asArticle: str('as_article') !== '0'
  };
  const view = (error: string): Promise<Reply> =>
    composePage(ctx, me, { values, kind: article ? 'article' : 'note', replyId: str('in_reply_to_id') || undefined, quoteId: str('quote_id') || undefined, groupId: str('group_id') || undefined, error }, 422);

  const files = attachedFiles(f);
  // 画像があれば、本文は空でもいい(記事は、文章がすべてなので別)。
  if (!text && (article || !files.length)) return view(t('feedback.empty'));
  if (article && !title) return view(t('compose.needTitle'));
  // 記事は、指名だけの形(direct)にしない ── それは「ふたりの部屋」の道。画面には出さないので、来たら断る
  // (黙って公開に替えると、閉じたつもりの文章が開いてしまう)。
  if (article && values.visibility === 'direct') return view(t('compose.postFailed'));
  if (article && [...title].length > ARTICLE_TITLE_MAX) return view(t('compose.titleTooLong', { max: ARTICLE_TITLE_MAX }));
  // 投票は、選択肢が二つ以上あるときだけ。一つだけ書いてあるのは、まだ途中。
  // (記事には投票も折りたたみもない。送られてきても、読まない。)
  const filled = article ? [] : pollOptions.filter(Boolean);
  if (filled.length === 1) return view(t('compose.pollNeedTwo'));

  try {
    // 画像は、先に gateway へ(四枚まで)。alt があれば description として添える。
    const mediaIds = await uploadAttached(ctx, files);

    const body: Record<string, unknown> = { status: text, visibility: values.visibility };
    if (article) {
      body.title = title;
      body.as_article = values.asArticle;
    } else {
      if (values.spoiler) body.spoiler_text = values.spoiler;
      if (values.sensitive || values.spoiler) body.sensitive = true;
    }
    if (str('in_reply_to_id')) body.in_reply_to_id = str('in_reply_to_id');
    if (str('quote_id')) body.quote_id = str('quote_id');
    if (str('group_id')) body.group_id = str('group_id');
    if (mediaIds.length) body.media_ids = mediaIds;
    if (filled.length >= 2) {
      const sec = Number(values.pollExpires);
      body.poll = { options: filled, expires_in: POLL_EXPIRES.some(([n]) => n === sec) ? sec : 86400, multiple: values.pollMultiple };
    }
    // 四半刻の余白。0 にすれば、すぐ上がる。
    const delayed = config.postDelayMin > 0;
    if (delayed) body.scheduled_at = new Date(Date.now() + config.postDelayMin * 60_000).toISOString();

    const res = await gwJson<Status | Scheduled>(ctx, 'POST', '/api/v1/statuses', { json: body });
    // 送れた(お預かりも含む)。はじめの一通なら、書きかけは、もう要らない。返信・引用・記事は、書きかけにふれない。
    if (!article && !str('in_reply_to_id') && !str('quote_id')) await pruneDraft(ctx);

    if (delayed && res && 'scheduled_at' in res) {
      // gateway が一覧の口を持たないときのために、手元にもひかえておく。
      const s = ctx.sess();
      s.pending = [...(s.pending ?? []).filter((p) => Date.parse(p.at) > Date.now()), { id: res.id, text, at: res.scheduled_at }];
      saveSession(s);
      ctx.flash('notice', t('compose.queued', { when: delayWords(config.postDelayMin, ctx.locale) }));
      return redirect('/compose');
    }
    ctx.flash('notice', t('compose.posted'));
    return redirect('/');
  } catch (e) {
    if (e instanceof GatewayError || e instanceof TypeError) return view(failText(ctx, e));
    throw e;
  }
});

// 投票する。返ってきた最新の投票で、この枠だけを入れ替える。
route('POST', '/polls/:id/vote', async (ctx) => {
  await needMe(ctx);
  const f = await ctx.form();
  const choices = f.getAll('choice').map(String).filter((c) => /^\d{1,3}$/.test(c));
  if (choices.length === 0) return backOr(ctx, null);
  const id = encodeURIComponent(ctx.params.id);
  const poll = await gwJson<Poll>(ctx, 'POST', `/api/v1/polls/${id}/votes`, { json: { choices } });
  return backOr(ctx, pollBlock(ctx, poll, { href: '#', remote: false, canVote: true }));
});

route('POST', '/compose/withdraw', async (ctx) => {
  await needMe(ctx);
  const f = await ctx.form();
  const id = String(f.get('id') ?? '');
  try {
    await gw(ctx, 'DELETE', `/api/v1/scheduled_statuses/${encodeURIComponent(id)}`);
    const s = ctx.sess();
    s.pending = (s.pending ?? []).filter((p) => p.id !== id);
    saveSession(s);
    ctx.flash('notice', ctx.t('compose.withdrawn'));
  } catch (e) {
    if (!(e instanceof GatewayError)) throw e;
    ctx.flash('error', ctx.t('compose.withdrawFailed'));
  }
  return redirect('/compose');
});

// ── 通知 ────────────────────────────────────────────────────────
// 二つの層(server/notify.ts と同じ割り方)。
//   あなたへ  返信・フォロー申請。会話で、相手が待っている。だからすぐ出す。
//   反応      お気に入り・ブースト・フォローなど。うれしいけれど、急がない。
//             だから NOTIFY_HOLD_MIN(既定 一刻)ほど置いてから、ポツポツ出す。
//             置くのも、同じ投稿への反応を一つにまとめるのも、gateway がやる(アカウントごとの
//             設定と、同じ規則。docs/MASTODON_API.md の「Pace」)。ここは、設定にかかわらず
//             いつも hold_minutes と grouping を添えて、より遅く・まとめる側に寄せるだけ。
// 未見の数・かたち(ナビ)と、「新しい通知は、ここまで」の境い目は、gateway の印(marker)から引く。
// この頁を描くだけでは、何も書き換えない(ナビのリンクは先読みされる)。見たことにするのは、
// 頁が開いたときに、頁の中の [data-mark-seen] を見つけたブラウザが POST /notifications/seen するとき。
// 来たときの印は、タブを替えても・もっと読んでも、同じものを使う(?since=)── 境いが動かないように。

route('GET', '/notifications', async (ctx) => {
  const t = ctx.t;
  const me = await needMe(ctx);
  const q = ctx.url.searchParams;
  const tier = q.get('tier') === 'ambient' ? 'ambient' : 'direct';
  const maxId = q.get('max_id') ?? undefined;

  const query: Record<string, string | string[] | undefined> = { limit: '30', max_id: maxId, ...pace() };
  if (tier === 'direct') query['types[]'] = DIRECT;
  else query['exclude_types[]'] = DIRECT;

  // 来たときの「ここまで見た」。URL に引き継がれていればそれを、なければ、いまの印を読む。
  const carried = q.get('since');
  const [page, since] = await Promise.all([
    gwPage<Notification>(ctx, '/api/v1/notifications', { query }),
    // 印が読めなくても、頁は開く(境いの線が、引かれないだけ)。
    carried && /^\d{1,30}$/.test(carried) ? carried : markerOf(ctx).catch(() => null)
  ]);

  // 置く時間が過ぎたものだけが、gateway から来る。道の途中のものがあるかは、こちらからは見えない。
  const arrived = page.items;

  const summary = (n: Notification): string => {
    switch (n.type) {
      case 'favourite': return t('notif.favourited');
      case 'reblog': return t('notif.reblogged');
      case 'follow': return t('notif.followed');
      case 'follow_request': return t('notif.followRequest');
      case 'mention': return t('notif.mentioned');
      case 'status': return t('notif.posted');
      case 'poll': return t('notif.pollEnded');
      case 'update': return t('notif.updated');
      case 'reaction': return t('notif.reacted');
      default: return t('notif.generic');
    }
  };

  // まとめた行は、名前だけを並べる(数は言わない)。三人まで、あとは「ほか」。
  const NAMED = 3;
  const who = (n: Notification) => {
    const rest = (n.group?.accounts ?? []).slice(1);
    if (rest.length === 0) return '';
    const shown = rest.slice(0, NAMED - 1);
    const more = rest.length > NAMED - 1;
    // 区切りは言語ごと(「、」/ ", " / 最後だけ " and ")。
    return html`${shown.map(
      (a, i) => html`<span class="notif-also">${i === shown.length - 1 && !more ? t('notif.groupLastSep') : t('notif.groupSep')}<a href="/@${a.acct}">${nameHtml(a)}</a></span>`
    )}${more ? html`<span class="notif-also">${t('notif.groupOthers')}</span>` : ''}`;
  };

  const replyAccts = await replyAcctsFor(ctx, arrived.flatMap((n) => (n.status ? [n.status] : [])));
  // フォロー申請には、その場で答えられる(承認・断る)。答えたら、この通知は片づく。
  const row = (n: Notification) => html`<article class="notif" id="nf-${n.id}">
    <header class="notif-head">
      <a class="notif-who" href="/@${n.account.acct}">${avatar(n.account.avatar, nameOf(n.account), 'avatar avatar-sm')}<span class="display-name">${nameHtml(n.account)}</span>${n.account.acct.includes('@') ? html`<span class="notif-handle">@${n.account.acct}</span>` : ''}</a>${who(n)}
      <span class="notif-summary">${summary(n)}</span>
      <form class="notif-dismiss" method="post" action="/notifications/${n.id}/dismiss" in-place>
        <button type="submit" class="chip" aria-label="${t('notif.dismiss')}">×</button>
      </form>
    </header>
    ${n.type === 'follow_request' ? requestButtons(ctx, n.account.id, n.id) : ''}
    ${n.status ? statusCard(ctx, n.status, { me, replyAccts }) : ''}
  </article>`;

  // 来たときの印は、タブにも「もっと読む」にも引き継ぐ。
  const keep = since ? `&since=${since}` : '';
  const moreHref = page.nextMaxId ? `/notifications?tier=${tier}&max_id=${encodeURIComponent(page.nextMaxId)}${keep}` : null;
  const tabLink = (k: string, label: string) => html`<a class="tab" href="/notifications?tier=${k}${keep}" aria-current="${tier === k ? 'true' : null}">${label}</a>`;

  // 新着の境い目。ここまでが、前に見てから来たぶん。
  const cut = dividerAfter(arrived, since, maxId ?? null, page.nextMaxId !== null);
  const divider = html`<div class="notif-divider" role="separator">${t('notif.newUpToHere')}</div>`;
  const rows = html`${cut === -1 ? divider : ''}${arrived.map((n, i) => html`${row(n)}${i === cut ? divider : ''}`)}`;

  const body = html`<header class="timeline page-head">
      <h1>${t('notif.title')}</h1>
      ${arrived.length
        ? html`<span class="page-nav"><form method="post" action="/notifications/clear" up-confirm="${t('notif.confirmClear')}"><button class="chip" type="submit">${t('notif.clearAll')}</button></form></span>`
        : ''}
    </header>
    <nav class="tabs timeline" aria-label="${t('notif.tabsLabel')}">${tabLink('direct', t('notif.tabToYou'))}${tabLink('ambient', t('notif.tabReactions'))}</nav>
    <section class="timeline" id="nf-section">
      ${tier === 'ambient' ? html`<p class="prose-small">${t('notif.holdNote')}</p>` : ''}
      ${arrived.length === 0 ? html`<p class="prose-small">${tier === 'direct' ? t('notif.emptyToYou') : t('notif.emptyReactions')}</p>` : ''}
      <div id="nf-items">
        ${rows}
      </div>
      <div id="nf-more">${moreHref
        ? html`<a class="load-more" href="${moreHref}" up-target="#nf-items:after, #nf-more" up-history="false" up-scroll="false">${t('common.loadMore')}</a>`
        : arrived.length ? html`<p class="the-end" role="note">${t('end.here')}</p>` : ''}</div>
    </section>
    <div hidden data-mark-seen="/notifications/seen"></div>`;

  // 「もっと読む」で続きの断片だけを要求されたときは、外側の枠を省いて返す。
  if (ctx.isUp && ctx.upTarget && ctx.upTarget.includes('nf-items:after')) {
    return ok(html`
      <div id="nf-items">
        ${rows}
      </div>
      <div id="nf-more">${moreHref
        ? html`<a class="load-more" href="${moreHref}" up-target="#nf-items:after, #nf-more" up-history="false" up-scroll="false">${t('common.loadMore')}</a>`
        : arrived.length ? html`<p class="the-end" role="note">${t('end.here')}</p>` : ''}</div>
    `);
  }

  return ok(layout(ctx, { title: t('notif.title'), me, body }));
});

route('POST', '/notifications/clear', async (ctx) => {
  await needMe(ctx);
  await gw(ctx, 'POST', '/api/v1/notifications/clear', { json: {}, query: pace() });
  return redirect('/notifications');
});

route('POST', '/notifications/:id/dismiss', async (ctx) => {
  await needMe(ctx);
  await gw(ctx, 'POST', `/api/v1/notifications/${encodeURIComponent(ctx.params.id)}/dismiss`, { json: {}, query: pace() });
  return backOr(ctx, html`<div class="notif notif-dismissed" id="nf-${ctx.params.id}"></div>`);
});

