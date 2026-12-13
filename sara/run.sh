#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# sara/ のテスト。cotta(sara の処理系)と saralib-std(さらり)を横に置いて:
#   COTTA=../cotta SARALIB_STD=../saralib-std sh sara/run.sh
# 各テストの 1 行目の (* 出力: … *) と、stage0(isara)の出力が同じことを確かめる。
# さらりの std/ と core/ に、このリポジトリの fedi/ を足した場所を SARALIB にする(use fedi.json; で読める)。
cd "$(dirname "$0")" || exit 2
COTTA=${COTTA:-../../cotta}
STD=${SARALIB_STD:-../../saralib-std}
ISARA=$COTTA/_build/default/stage0/isara.exe
[ -x "$ISARA" ] || { echo "isara がありません($ISARA)。cotta で dune build してください"; exit 2; }
LIB=$(mktemp -d)
trap 'rm -rf "$LIB"' EXIT
ln -s "$(cd "$STD" && pwd)/std" "$LIB/std"
ln -s "$(cd "$STD" && pwd)/core" "$LIB/core"
ln -s "$PWD/fedi" "$LIB/fedi"
export SARALIB=$LIB
ok=0; bad=0
for f in tests/*.sara; do
  name=$(basename "$f" .sara)
  want=$(head -1 "$f" | sed -n 's/^(\* 出力: \(.*\) \*)$/\1/p')
  got=$("$ISARA" "$f" 2>&1)
  if [ "$got" != "$want" ]; then
    bad=$((bad+1)); echo "FAIL $name"; echo "   期待: $want"; echo "   実際: $got"; continue
  fi
  ok=$((ok+1)); echo "ok   $name"
done
echo "$ok passed, $bad failed"
[ "$bad" = 0 ]
