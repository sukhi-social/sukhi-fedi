#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# libhosi for the release images, built from source on the Alpine the release runs on, with
# khana-rkt inside it (the cabal flag khana-racket), and the Racket bundle khana-rkt runs from.
#
#   build-libhosi-alpine.sh REF_FILE OUT_DIR BUNDLE_DIR
#
# REF_FILE holds the hosigraph commit (the one mix.lock pins for `hosi`); OUT_DIR gets
#   lib/       libhosi.so and every library it needs but musl, each looking for the others
#              next to itself (hosigraph-ex/scripts/bundle-libhosi.sh), so the directory can be
#              copied to the runtime image as it is
#   include/   hosi.h
# `hosi` compiles its NIF against these with HOSI_BUILD=source HOSI_LIB_DIR=OUT_DIR/lib
# HOSI_INCLUDE_DIR=OUT_DIR/include, and finds libhosi at run time through the NIF's rpath, so
# OUT_DIR has to be at the same path in the build and in the runtime image.
#
# BUNDLE_DIR gets khana-rkt's bundle (khana-rkt/scripts/bundle-racket.sh): Racket's boot files,
# the collects khana-rkt loads, and khana-rkt with its store. The store opens it with
# `khana: [racket: BUNDLE_DIR]` (HOSI_RACKET, SukhiFedi.Repo); it can be moved anywhere. This
# libhosi still runs a `dtlv` khana too, when HOSI_RACKET is not set.
#
# hosigraph has no prebuilt release for the commit mix.lock pins (hosi: "... is not in
# checksum.txt"), so a release image builds it, as .github/actions/libhosi does for the tests
# (those build it without khana-rkt). The steps are those of hosigraph's test.yml rkt-abi job:
# Racket CS built from source with -fPIC (khana-rkt/scripts/build-pic-racket.sh; there is no musl
# build of it to download), khana-rkt's store with cargo, then libhosi with the flag.
#
# The toolchains are thrown away at the end: only OUT_DIR and BUNDLE_DIR are meant to be kept.
set -euo pipefail

ref_file=${1:?usage: $0 REF_FILE OUT_DIR BUNDLE_DIR}
out=${2:?usage: $0 REF_FILE OUT_DIR BUNDLE_DIR}
bundle=${3:?usage: $0 REF_FILE OUT_DIR BUNDLE_DIR}
ref=$(tr -d '[:space:]' < "$ref_file")
[[ "$ref" =~ ^[0-9a-f]{40}$ ]] || { echo "$ref_file does not hold a commit: '$ref'" >&2; exit 1; }

# Keep these in step with .github/actions/libhosi/action.yml.
GHC_VERSION=9.10.3
CABAL_VERSION=3.14.2.0
# khana-rkt/scripts/build-pic-racket.sh's own default
RACKET_VERSION=9.3

apk add --no-cache build-base curl git xz perl patchelf coreutils \
  gmp-dev libffi-dev ncurses-dev zlib-dev lz4-dev rust cargo >/dev/null

src=/hosigraph-src
git init -q "$src"
git -C "$src" fetch -q --depth 1 https://github.com/sukhi-social/hosigraph.git "$ref"
git -C "$src" checkout -q FETCH_HEAD
test "$(git -C "$src" rev-parse HEAD)" = "$ref"

# Racket CS with -fPIC, so that libracketcs.a goes into libhosi
racket=/pic-racket
echo "== racket"
bash "$src/khana-rkt/scripts/build-pic-racket.sh" "$racket" "$RACKET_VERSION"
"$racket/bin/racket" -e '(printf "Racket ~a, ~a ~a\n" (version) (system-type (quote os*)) (system-type (quote arch)))'

echo "== khana store"
cargo build --release --manifest-path "$src/khana-rkt/store/Cargo.toml"

echo "== ghc"
export PATH="/root/.ghcup/bin:/root/.cabal/bin:$PATH"
curl --proto '=https' --tlsv1.2 -sSf https://get-ghcup.haskell.org |
  BOOTSTRAP_HASKELL_NONINTERACTIVE=1 BOOTSTRAP_HASKELL_MINIMAL=1 BOOTSTRAP_HASKELL_ADJUST_BASHRC=0 sh
ghcup install ghc "$GHC_VERSION" --set
ghcup install cabal "$CABAL_VERSION" --set

echo "== libhosi"
cd "$src"
cabal update
cabal build -f khana-racket --extra-include-dirs="$racket/include/racket" \
  --extra-lib-dirs="$racket/lib" hosigraph-abi:flib:hosi

lib=$(find dist-newstyle -type f -name 'libhosi.so*' | head -n 1)
test -n "$lib" || { echo "libhosi was not built" >&2; exit 1; }
echo "library: $lib"

mkdir -p "$out/lib" "$out/include"
bash hosigraph-ex/scripts/bundle-libhosi.sh "$lib" "$out/lib"
cp hosigraph-abi/gen/include/hosi.h "$out/include/"

echo "== bundle"
bash khana-rkt/scripts/bundle-racket.sh "$racket" "$bundle"

cd /
rm -rf "$src" "$racket" /root/.ghcup /root/.cabal /root/.cargo
ls -l "$out/lib" "$out/include"
du -sh "$bundle"
