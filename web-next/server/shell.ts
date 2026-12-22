// SPDX-License-Identifier: AGPL-3.0-or-later
// sukhi のシェル(アプリ)から来た要求か。シェルは User-Agent の終わりに「SukhiShell/<版>」を添える。
// ふつうのブラウザの見た目は変えず、アプリのときだけ、下の帯と「きょう」を出すための目印。

import type { Ctx } from './http.ts';

export const isShell = (ctx: Pick<Ctx, 'req'>): boolean => /\bSukhiShell\/\d/.test(String(ctx.req.headers['user-agent'] ?? ''));
