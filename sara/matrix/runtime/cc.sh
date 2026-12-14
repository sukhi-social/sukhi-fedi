#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# gen/serve.c(sara2c の生成物、リポジトリにある)を C だけでコンパイルする。OCaml は要らない。
#   sh sara/matrix/runtime/cc.sh [出力先]     # 既定は sara/matrix/runtime/_build/matrix-stateres
# C23 のコンパイラ(gcc 13 以上 / clang 18 以上)が要る。
set -eu
cd "$(dirname "$0")"
CC=${CC:-cc}
OUT=${1:-_build/matrix-stateres}
mkdir -p "$(dirname "$OUT")"
"$CC" -std=c2x -O2 -I. gen/serve.c -o "$OUT"
echo "$OUT"
