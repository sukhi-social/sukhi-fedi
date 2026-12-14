#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# gen.sh で gen/serve.c を作りなおし、cc.sh で実行ファイルにする。
#   COTTA=../cotta SARALIB_STD=../saralib-std sh sara/matrix/runtime/build.sh [出力先]
set -eu
cd "$(dirname "$0")"
sh gen.sh >/dev/null
sh cc.sh "$@"
