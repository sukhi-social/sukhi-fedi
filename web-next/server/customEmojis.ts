// SPDX-License-Identifier: AGPL-3.0-or-later
// このサーバのカスタム絵文字。めったに変わらないので、五分、手元に置く(押すたびに gateway へ行かない)。
// 取れなかったら、空(絵文字の欄が出ないだけで、何も壊れない)。

import { gwJson } from './gateway.ts';
import type { Ctx } from './http.ts';
import type { Emoji } from './types.ts';

const TTL = 5 * 60_000;
let cached: { at: number; list: Emoji[] } | null = null;

/** 選び口に並べるぶん。 */
export async function customEmojis(ctx: Ctx): Promise<Emoji[]> {
  return (await allCustomEmojis(ctx)).filter((e) => e.visible_in_picker !== false);
}

/** 選び口に出さないものも含めた全部。本文には書けるので、作者の頁にはこちら。 */
export async function allCustomEmojis(ctx: Ctx): Promise<Emoji[]> {
  if (cached && Date.now() - cached.at < TTL) return cached.list;
  try {
    const all = await gwJson<Emoji[]>(ctx, 'GET', '/api/v1/custom_emojis', { auth: false });
    const list = (Array.isArray(all) ? all : []).filter((e) => /^[\w-]{1,64}$/.test(e.shortcode));
    cached = { at: Date.now(), list };
    return list;
  } catch {
    return cached?.list ?? [];
  }
}

/** カテゴリごとに、見出しの順(無いものは「ほか」)で。 */
export function byCategory(list: Emoji[]): [string | null, Emoji[]][] {
  const groups = new Map<string | null, Emoji[]>();
  for (const e of list) {
    const k = e.category?.trim() || null;
    groups.set(k, [...(groups.get(k) ?? []), e]);
  }
  return [...groups.entries()].sort((a, b) => (a[0] === null ? 1 : b[0] === null ? -1 : a[0].localeCompare(b[0])));
}

/** 作者と利用条件が同じものを、ひとまとまりに。どちらも分からないものは、最後。 */
export function byCredit(list: Emoji[]): { author: string | null; license: string | null; list: Emoji[] }[] {
  const groups = new Map<string, { author: string | null; license: string | null; list: Emoji[] }>();
  for (const e of list) {
    const author = e.author?.trim() || null;
    const license = e.license?.trim() || null;
    const key = JSON.stringify([author, license]);
    const g = groups.get(key) ?? { author, license, list: [] };
    g.list.push(e);
    groups.set(key, g);
  }
  const unknown = (g: { author: string | null; license: string | null }) => !g.author && !g.license;
  return [...groups.values()].sort((a, b) => Number(unknown(a)) - Number(unknown(b)) || (a.author ?? '').localeCompare(b.author ?? ''));
}
