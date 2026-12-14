#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# runtime を作り、tests/requests.jsonl の 1 行ずつの頼みに、tests/requests.out と同じ答えを返すかを確かめる。
# 確保したものがすべて解放されること(PN_STATS の live=0)も見る。
#   COTTA=../cotta SARALIB_STD=../saralib-std sh sara/matrix/runtime/test.sh
set -eu
cd "$(dirname "$0")"
BIN=$(sh build.sh)
got=$(mktemp)
trap 'rm -f "$got"' EXIT
PN_STATS=1 "./$BIN" < tests/requests.jsonl > "$got" 2> "$got.err" || { cat "$got.err"; echo "FAIL: 終了コードが 0 でない(live が 0 でない?)"; rm -f "$got.err"; exit 1; }
rm -f "$got.err"
if diff -u tests/requests.out "$got"; then
  echo "ok   runtime($(wc -l < tests/requests.out) 行)"
else
  echo "FAIL runtime"
  exit 1
fi
