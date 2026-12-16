# SPDX-License-Identifier: AGPL-3.0-or-later
#
# web-gov(gov の頁)を、build の結果だけ入った image にする。動かす image ではない。
# 中身は /gov に dist の中身があるだけ(FROM scratch)。箱では
# scripts/sukhi-gov-update.sh がこれを取ってきて、/srv/sukhi-gov に置き直す
# (config.json は残す)。nginx は今までどおり静的なファイルを返すだけ。
#
# 意図: サーバーの版を上げたら、gov も同じ commit の画面になってほしい。
#       release.yml と combined-sha.yml が、ほかの image と同じタグ・同じ署名で出す。
#
# build は arch に関係ない(ただのファイル)ので、build の段は動かす機械の arch で走らせる。
FROM --platform=$BUILDPLATFORM node:24.22.1-alpine AS build
WORKDIR /app
RUN corepack enable
COPY package.json pnpm-lock.yaml ./
RUN pnpm install --frozen-lockfile
COPY index.html vite.config.js ./
COPY src ./src
RUN pnpm build

FROM scratch
COPY --from=build /app/dist /gov
