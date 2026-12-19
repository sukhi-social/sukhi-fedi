#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# gen/serve.c が、いまの sara のソースから作ったものと同じかを確かめる(sara を直して gen.sh を忘れていないか)。
# TOOLCHAIN に書いた cotta と saralib-std のコミットで比べること(1 行目のコメントにコミットが入るので)。
#   COTTA=../cotta SARALIB_STD=../saralib-std sh sara/matrix/runtime/check-gen.sh
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
sh gen.sh "$tmp" >/dev/null
if cmp -s gen/serve.c "$tmp"; then
  echo "ok   gen/serve.c はいまのソースから作ったものと同じ"
else
  echo "FAIL gen/serve.c が古い。sh sara/matrix/runtime/gen.sh で作りなおしてください"
  exit 1
fi
