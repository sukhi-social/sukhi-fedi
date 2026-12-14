#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# serve.sara を sara2c で C にして、標準入出力の runtime(pn_io.h)をつなぎ、実行ファイルにする。
#   COTTA=../cotta SARALIB_STD=../saralib-std sh sara/matrix/runtime/build.sh [出力先]
# 出力先の既定は sara/matrix/runtime/_build/matrix-stateres。C23 のコンパイラ(gcc 13 以上 / clang 18 以上)が要る。
set -eu
cd "$(dirname "$0")"
COTTA=${COTTA:-../../../../cotta}
STD=${SARALIB_STD:-../../../../saralib-std}
CC=${CC:-cc}
SARA2C=$COTTA/_build/default/sara2c/sara2c.exe
[ -x "$SARA2C" ] || { echo "sara2c がありません($SARA2C)。cotta で dune build してください" >&2; exit 2; }
OUT=${1:-_build/matrix-stateres}
mkdir -p _build "$(dirname "$OUT")"
LIB=$(mktemp -d)
trap 'rm -rf "$LIB"' EXIT
ln -s "$(cd "$STD" && pwd)/std" "$LIB/std"
ln -s "$(cd .. && pwd)" "$LIB/matrix"
SARALIB=$LIB "$SARA2C" serve.sara -o _build/serve.gen.c
# main の値を表示する 3 行を、pn_io_serve(main の値) に差しかえる。int main の前で pn_io.h を読む
awk '
  /^int main\(void\) \{$/ { print "#include \"pn_io.h\""; inmain = 1 }
  inmain && /^  fputs\("main = ", stdout\);$/ { next }
  inmain && /^  fputc\(.\\n., stdout\);$/ { next }
  inmain && /^  pn_show\(stdout, g[0-9]+\);$/ { sub(/pn_show\(stdout, /, "pn_io_serve("); hooked = 1 }
  { print }
  END { if (!hooked) { print "build.sh: main の表示が見つかりません(sara2c の出力の形が変わった?)" > "/dev/stderr"; exit 1 } }
' _build/serve.gen.c > _build/serve.c
"$CC" -std=c2x -O2 -I. _build/serve.c -o "$OUT"
echo "$OUT"
