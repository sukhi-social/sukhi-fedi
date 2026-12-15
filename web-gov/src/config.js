// SPDX-License-Identifier: AGPL-3.0-or-later
// どこの API に、どの client_id で入るか。ビルドに焼き込まず、起動のたびに
// 同じ置き場の /config.json から読む。だから dist は一つで、どのサーバーにも置ける。
//
//   /config.json  {"api_base": "https://sukhi.social", "client_id": "…"}
//
// /config.json が無い・読めない・形が違うときは、ビルド時の VITE_API_BASE と
// VITE_CLIENT_ID(開発用)に戻る。

const env = import.meta.env ?? {};

const fallback = () => ({ apiBase: apiBaseOf(env.VITE_API_BASE) ?? '', clientId: clientIdOf(env.VITE_CLIENT_ID) ?? '' });

let current = fallback();

// いま使う設定。読む前は、ビルド時の値。
export const config = () => current;

// http(s) の URL だけを受け取り、末尾の / を落とす。空は「この頁と同じ origin」。
export function apiBaseOf(v) {
  if (v === '') return '';
  if (typeof v !== 'string') return null;
  let u;
  try {
    u = new URL(v);
  } catch {
    return null;
  }
  if (u.protocol !== 'https:' && u.protocol !== 'http:') return null;
  if (u.search || u.hash || u.username || u.password) return null;
  return (u.origin + u.pathname).replace(/\/+$/, '');
}

export function clientIdOf(v) {
  return typeof v === 'string' && v.trim() !== '' ? v.trim() : null;
}

// 起動時に一度。読めた値だけ上書きし、残りはビルド時の値のまま。
export async function loadConfig(fetcher = fetch) {
  const next = fallback();
  try {
    const res = await fetcher('/config.json', { cache: 'no-store' });
    if (res.ok) {
      const data = await res.json();
      if (data && typeof data === 'object') {
        const apiBase = apiBaseOf(data.api_base);
        const clientId = clientIdOf(data.client_id);
        if (apiBase !== null) next.apiBase = apiBase;
        if (clientId !== null) next.clientId = clientId;
      }
    }
  } catch {
    // 無い・JSON でない(nginx が index.html を返した、など)ときは、ビルド時の値で。
  }
  current = next;
  return current;
}
