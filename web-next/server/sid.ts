// SPDX-License-Identifier: AGPL-3.0-or-later
// 人に見せる住所の id。記録の id は UUIDv7 で、住所では、それを s1 の形で見せる
// (`sukhi_id_s1_section_draft.md`。計算だけで行き来でき、gateway はどちらの形でも開く)。
//
//   UUIDv7: 01a21aec-c46b-7226-b63c-5ab791b7584a
//   s1:     s1kon20261127T09z13b24vcf2tpy8vep2a   (人の見る URL では t を大文字に)

const ALPHABET = '0123456789abcdefghjkmnpqrstvwxyz';
const DAY_MS = 86_400_000n;
const UUID_V7 = /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function base32(n: bigint, width: number): string {
  let out = '';
  for (let i = 0; i < width; i++) {
    out = ALPHABET[Number(n & 31n)] + out;
    n >>= 5n;
  }
  return out;
}

/** UUIDv7 の s1 の形(`code` は種類: 投稿は `on`)。UUIDv7 でないものは、そのまま返す。 */
export function s1(id: string, code = 'on'): string {
  if (!UUID_V7.test(id)) return id;
  const v = BigInt(`0x${id.replaceAll('-', '')}`);
  const ms = v >> 80n;
  const rand = (((v >> 64n) & 0xfffn) << 62n) | (v & ((1n << 62n) - 1n));
  const date = new Date(Number(ms)).toISOString().slice(0, 10).replaceAll('-', '');
  return `s1k${code}${date}T${base32(ms % DAY_MS, 6)}${base32(rand, 15)}`;
}

/** 投稿の頁の住所。 */
export const postPath = (acct: string, id: string): string => `/@${acct}/${s1(id)}`;
