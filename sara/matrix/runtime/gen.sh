#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# serve.sara を sara2c で C にして、標準入出力の runtime(pn_io.h)をつなぐ。出力は gen/serve.c(リポジトリに置く生成物)。
#   COTTA=../cotta SARALIB_STD=../saralib-std sh sara/matrix/runtime/gen.sh [出力先]
# OCaml(cotta の sara2c)が要るのはここだけ。gen/serve.c からの実行ファイルは cc.sh で作れる。
set -eu
cd "$(dirname "$0")"
COTTA=${COTTA:-../../../../cotta}
STD=${SARALIB_STD:-../../../../saralib-std}
SARA2C=$COTTA/_build/default/sara2c/sara2c.exe
[ -x "$SARA2C" ] || { echo "sara2c がありません($SARA2C)。cotta で dune build してください" >&2; exit 2; }
OUT=${1:-gen/serve.c}
mkdir -p _build "$(dirname "$OUT")"
LIB=$(mktemp -d)
trap 'rm -rf "$LIB"' EXIT
ln -s "$(cd "$STD" && pwd)/std" "$LIB/std"
ln -s "$(cd .. && pwd)" "$LIB/matrix"
SARALIB=$LIB "$SARA2C" serve.sara -o "$LIB/serve.gen.c"
cotta_rev=$(git -C "$COTTA" rev-parse HEAD 2>/dev/null || echo unknown)
std_rev=$(git -C "$STD" rev-parse HEAD 2>/dev/null || echo unknown)
{
  echo "// SPDX-License-Identifier: AGPL-3.0-or-later"
  echo "// 生成物です。手で直さず、sara/matrix/runtime/gen.sh で作りなおしてください。"
  echo "// もと: sara/matrix/*.sara と runtime/serve.sara。sara2c: cotta $cotta_rev、saralib-std $std_rev"
  # main の値を表示する 3 行を、pn_io_serve(main の値) に差しかえる。int main の前で pn_io.h を読む
  awk '
    /^int main\(void\) \{$/ { print "#include \"pn_io.h\""; inmain = 1 }
    inmain && /^  fputs\("main = ", stdout\);$/ { next }
    inmain && /^  fputc\(.\\n., stdout\);$/ { next }
    inmain && /^  pn_show\(stdout, g[0-9]+\);$/ { sub(/pn_show\(stdout, /, "pn_io_serve("); hooked = 1 }
    { print }
    END { if (!hooked) { print "gen.sh: main の表示が見つかりません(sara2c の出力の形が変わった?)" > "/dev/stderr"; exit 1 } }
  ' "$LIB/serve.gen.c"
} > "$LIB/serve.c"
mv "$LIB/serve.c" "$OUT"
echo "$OUT"
