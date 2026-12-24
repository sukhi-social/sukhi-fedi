# syntax=docker/dockerfile:1.7
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# A trial, for memory.sh only: a released combined image with its libhosi
# replaced by one that has the Rust khana (khana-rs) in place of khana-rkt.
ARG BASE
FROM elixir:1.20-alpine AS libhosi
ARG HOSIGRAPH_REF
RUN apk add --no-cache bash build-base curl git xz perl patchelf coreutils gmp-dev libffi-dev ncurses-dev zlib-dev lz4-dev rust cargo
RUN git clone -q https://github.com/sukhi-social/hosigraph.git /src && git -C /src checkout -q "$HOSIGRAPH_REF"
RUN cargo build --release --locked --manifest-path /src/khana-rs/Cargo.toml
RUN curl --proto '=https' --tlsv1.2 -sSf https://get-ghcup.haskell.org | BOOTSTRAP_HASKELL_NONINTERACTIVE=1 BOOTSTRAP_HASKELL_MINIMAL=1 BOOTSTRAP_HASKELL_ADJUST_BASHRC=0 sh \
 && export PATH=/root/.ghcup/bin:$PATH && ghcup install ghc 9.10.3 --set && ghcup install cabal 3.14.2.0 --set
RUN export PATH=/root/.ghcup/bin:$PATH && cd /src && sh scripts/khana-rs.sh && cabal update && cabal build hosigraph-abi:flib:hosi \
 && lib=$(find dist-newstyle -type f -name 'libhosi.so*' | head -n 1) && mkdir -p /opt/libhosi/lib /opt/libhosi/include \
 && bash hosigraph-ex/scripts/bundle-libhosi.sh "$lib" /opt/libhosi/lib && cp hosigraph-abi/gen/include/hosi.h /opt/libhosi/include/ && ls -l /opt/libhosi/lib
FROM ${BASE}
RUN rm -rf /opt/libhosi
COPY --from=libhosi /opt/libhosi /opt/libhosi
