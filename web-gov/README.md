<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
# web-gov

迎える人の道具(静的な Svelte 5 の頁)。申し込みを読み、迎える・見送る。
仕組みと、置き方は [`docs/JOIN.md`](../docs/JOIN.md)(web-gov の節)。

```bash
pnpm install
pnpm test    # vitest
pnpm dev     # VITE_API_BASE に、api の origin
pnpm build   # どのサーバーにも同じ dist
```

どこの API か・client_id は、ビルドに焼かず、置いた先の `/config.json` から起動のたびに読む
(形は `config.example.json`)。無ければ `VITE_API_BASE` / `VITE_CLIENT_ID` に戻る。

ログインは OAuth(PKCE)。登録した `redirect_uri` は、この頁のトップ(`origin/`)。
