#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Where does a combined node's memory go? Boots the release image the way
# production does (one container, its limits and flags), seeds a store, loads
# it in fixed steps and probes the process after each.
#
#   export IMAGE=ghcr.io/…/sukhi-fedi-combined:sha-…
#   scripts/load/memory/memory.sh seed STORE.tar                      # once
#   scripts/load/memory/memory.sh measure STORE.tar LABEL [ENV=VALUE …]
#   OTHER=image scripts/load/memory/memory.sh switch STORE.tar LABEL [ENV=VALUE …]
#
# `switch` checks instead of measuring: the store of IMAGE opened by OTHER and
# back, the same answers from both, and OTHER killed while it writes.
#
# ENV=VALUE go to the measured container (KHANA_CACHE_MB=32, ERL_FLAGS=…).
# Every label starts from the same store. Needs docker, node, openssl and the
# aws cli. Writes $OUT/LABEL.jsonl. The numbers of two labels compare; they
# are not production's.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CMD="${1:?seed, measure or switch}"; STORE="$(realpath -m "${2:?store tar}")"; shift 2
if [ "$CMD" != seed ]; then LABEL="${1:?label}"; shift; else LABEL=seed; fi
IMAGE="${IMAGE:?image}"
OUT="${OUT:-$HERE/out}"; mkdir -p "$OUT"
RES="$OUT/$LABEL.jsonl"; : >"$RES"
export BENCH_DIR="${BENCH_DIR:-/tmp/sukhi-memory}" STUB_PORT="${STUB_PORT:-8099}" SEED_HOSTS="${SEED_HOSTS:-300}" BENCH_DOMAIN=bench.test
rm -rf "$BENCH_DIR"; mkdir -p "$BENCH_DIR"; chmod 777 "$BENCH_DIR"
cp "$HERE"/*.exs "$BENCH_DIR/"
if [ "$CMD" = seed ]; then
  echo '{"site_name":"bench","frontends":{"relay":{"type":"builtin"}},"routes":[{"pattern":"/**","frontend":"relay"}]}' >"$BENCH_DIR/instance.json"
  openssl genrsa -out "$BENCH_DIR/actor.key.pem" 2048 2>/dev/null
  openssl rsa -in "$BENCH_DIR/actor.key.pem" -pubout -out "$BENCH_DIR/actor.pub.pem" 2>/dev/null
fi

docker network create bench >/dev/null 2>&1 || true
docker rm -f b-pg b-nats b-s3 b-node >/dev/null 2>&1 || true
docker volume rm -f b-data b-pgdata >/dev/null 2>&1 || true
vols=(-v b-data:/s/data -v b-pgdata:/s/pg -v "$BENCH_DIR:/s/bench" -v "$(dirname "$STORE"):/tar")
if [ "$CMD" != seed ]; then docker run --rm "${vols[@]}" alpine tar -C /s -xf "/tar/$(basename "$STORE")"; cp "$HERE"/*.exs "$BENCH_DIR/"; fi
docker run -d --name b-pg --network bench --memory=512m -v b-pgdata:/var/lib/postgresql -e POSTGRES_USER=sukhi -e POSTGRES_DB=sukhi_fedi -e POSTGRES_PASSWORD=pw \
  "${PG_IMAGE:-postgres:18-alpine}" postgres -c shared_buffers=64MB -c max_connections=60 >/dev/null
docker run -d --name b-nats --network bench nats:2-alpine -js >/dev/null
docker run -d --name b-s3 --network bench -p 9000:9000 -e RUSTFS_ACCESS_KEY=bench -e RUSTFS_SECRET_KEY=benchsecret rustfs/rustfs:1.0.0-beta.5 >/dev/null
node "$HERE/client.mjs" stub & stub=$!
trap 'kill $stub 2>/dev/null || true' EXIT
sleep 8
for b in media inbound outbound; do
  AWS_ACCESS_KEY_ID=bench AWS_SECRET_ACCESS_KEY=benchsecret AWS_DEFAULT_REGION=us-east-1 aws --endpoint-url http://127.0.0.1:9000 s3 mb "s3://$b" || true
done

hosts=(); for i in $(seq 0 $((SEED_HOSTS - 1))); do hosts+=(--add-host "r$i.test:host-gateway"); done
# as sukhi-infra's prod overlay has it
start() { # limits… -- ENV…
  local limits=(); while [ "$1" != -- ]; do limits+=("$1"); shift; done; shift
  local envs=(); for e in "$@"; do envs+=(-e "$e"); done
  docker rm -f b-node >/dev/null 2>&1 || true
  docker run -d --name b-node --network bench -p 4000:4000 "${limits[@]}" "${hosts[@]}" -v b-data:/var/lib/sukhi -v "$BENCH_DIR:/bench" \
    -e RELEASE_DISTRIBUTION=name -e RELEASE_NODE=combined@127.0.0.1 -e DOMAIN=$BENCH_DOMAIN -e SECRET_KEY_BASE="$(printf 'k%.0s' {1..64})" -e ERLANG_COOKIE=bench-cookie -e LEGAL_FLAVOR=sukhi \
    -e DB_HOST=b-pg -e DB_USER=sukhi -e DB_PASS=pw -e DB_NAME=sukhi_fedi -e NATS_HOST=b-nats -e NATS_PORT=4222 \
    -e DATALEVIN_DIR=/var/lib/sukhi/datalevin -e SUKHI_INSTANCE_CONFIG=/bench/instance.json -e DISABLE_ADDONS=nodeinfo_monitor \
    -e S3_ENDPOINT=http://b-s3:9000 -e S3_ACCESS_KEY_ID=bench -e S3_SECRET_ACCESS_KEY=benchsecret -e S3_BUCKET=media \
    -e METRICS_PORT=4001 -e OBAN_DELIVERY_CONCURRENCY=6 -e OBAN_FEDERATION_CONCURRENCY=3 -e FINCH_POOL_SIZE=25 -e FINCH_POOL_COUNT=2 \
    -e ERL_FULLSWEEP_AFTER=10 -e "ERL_FLAGS=+S 2:2 +SDcpu 1:1 +SDio 4 +sbwt none +sbwtdcpu none +sbwtdio none +MBas aobf +MHas aobf" \
    -e NO_VERIFY -e SEED_HOSTS -e STUB_PORT -e SEED_LOCALS -e SEED_REMOTES -e SEED_NOTES \
    "${envs[@]}" "$IMAGE" >/dev/null
  local t0; t0=$(date +%s)
  for _ in $(seq 1 300); do curl -fs http://127.0.0.1:4000/up >/dev/null && break; sleep 1; done
  curl -fs http://127.0.0.1:4000/up >/dev/null || { docker logs --tail 60 b-node; docker inspect -f '{{json .State}}' b-node; exit 1; }
  up_s=$(($(date +%s) - t0))
  # the stub is on a private address over http: only this bench node may talk to it
  docker exec b-node /app/bin/combined rpc 'Application.put_env(:sukhi_shared, :disable_url_guard, true)'
}
probe() {
  docker exec b-node /app/bin/combined rpc "System.put_env(\"PROBE_LABEL\", \"$1\"); Code.eval_file(\"/bench/probe.exs\")" | sed -n 's/^PROBE //p' | tee -a "$RES"
  { echo "{\"label\":\"$1\",\"pg_mem\":\"$(docker stats --no-stream --format '{{.MemUsage}}' b-pg)\",\"node_mem\":\"$(docker stats --no-stream --format '{{.MemUsage}}' b-node)\",\"oom\":\"$(docker inspect -f '{{.State.OOMKilled}} restarts={{.RestartCount}}' b-node)\"}"; } | tee -a "$RES"
}
load() { node "$HERE/client.mjs" "$@" | tee /dev/stderr | sed -n 's/^LOAD //p' >>"$RES"; }
sql() { docker exec b-pg psql -U sukhi -d sukhi_fedi -Atc "$1"; }
drain() { # until no job is left to run now
  for _ in $(seq 1 240); do
    left=$(sql "select count(*) from oban_jobs where state in ('available','executing')")
    [ "$left" = 0 ] && break; sleep 3
  done; echo "left: $left"
}

if [ "$CMD" = seed ]; then
  start --memory=6g -- KHANA_CACHE_MB=512
  docker exec b-node /app/bin/combined rpc 'Code.eval_file("/bench/seed.exs")'
  drain
  docker stop -t 90 b-node >/dev/null; docker stop -t 60 b-pg >/dev/null
  docker run --rm "${vols[@]}" alpine sh -c 'du -sm /s/data /s/pg; find /s/data -type f -size +512k | xargs ls -l'
  docker run --rm "${vols[@]}" alpine tar -C /s -cf "/tar/$(basename "$STORE")" .
  exit 0
fi

check() {
  { echo "{\"check\":\"$1\",\"up_s\":$up_s}"; docker exec b-node /app/bin/combined rpc "System.put_env(\"CHECK_LABEL\", \"${1// /-}\"); Code.eval_file(\"/bench/check.exs\")" | sed -n 's/^CHECK //p'; } | tee -a "$RES"
}
if [ "$CMD" = hunt ]; then # kill, then ask OTHER, OTHER again and IMAGE for the same answers
  main_image="$IMAGE"; export NO_VERIFY=1
  IMAGE="$OTHER"; start --memory=1g --cpus=3 -- "$@"
  for n in 1 2 3 4 5; do
    node "$HERE/client.mjs" write 1500 >/dev/null 2>&1 & w=$!
    sleep 9; docker kill -s KILL b-node >/dev/null; wait $w || true
    IMAGE="$OTHER"; start --memory=1g --cpus=3 -- "$@"; check "a$n"; docker stop -t 90 b-node >/dev/null
    start --memory=1g --cpus=3 -- "$@"; check "b$n"; docker stop -t 90 b-node >/dev/null
    IMAGE="$main_image"; start --memory=2g --cpus=3 -- "$@"; check "c$n"; docker stop -t 90 b-node >/dev/null
    echo "DIFF $n ab"; diff "$BENCH_DIR/newest-a$n" "$BENCH_DIR/newest-b$n" | cut -c1-600 | head -20 || true
    echo "DIFF $n bc"; diff "$BENCH_DIR/newest-b$n" "$BENCH_DIR/newest-c$n" | cut -c1-600 | head -20 || true
    IMAGE="$OTHER"; start --memory=1g --cpus=3 -- "$@"
  done
  exit 0
fi
if [ "$CMD" = switch ]; then
  main_image="$IMAGE"
  start --memory=2g --cpus=2 -- "$@"; check before; docker stop -t 90 b-node >/dev/null
  IMAGE="$OTHER"; start --memory=1g --cpus=2 -- "$@"; check other
  for n in 1 2 3; do
    node "$HERE/client.mjs" write 2000 >/dev/null 2>&1 & w=$!
    sleep $((6 + n * 3)); docker kill -s KILL b-node >/dev/null; wait $w || true
    start --memory=1g --cpus=2 -- "$@"; check "killed $n"
  done
  sleep 20; check "killed 3"
  docker stop -t 90 b-node >/dev/null
  IMAGE="$main_image"; start --memory=2g --cpus=2 -- "$@"; check back
  diff "$BENCH_DIR/newest-killed-3" "$BENCH_DIR/newest-back" | head -40 || true
  docker logs b-node >"$OUT/$LABEL.log" 2>&1
  exit 0
fi

echo "== measured: $LABEL $*"
# shellcheck disable=SC2086
start ${LIMITS:---memory=1g --cpus=1} -- "$@"
sleep 45; probe boot
load read "${READS:-4000}"; probe read
load inbound "${INBOUND:-1500}"; drain; probe inbound
t=$(date +%s); load post "${POSTS:-15}"; sleep 5; drain; echo "{\"label\":\"delivery\",\"seconds\":$(($(date +%s) - t)),\"delivered\":$(curl -s http://127.0.0.1:$STUB_PORT/count),\"oban_jobs_mb\":$(sql "select pg_total_relation_size('oban_jobs')/1048576")}" | tee -a "$RES"; probe delivery
sleep 120; probe settled
docker exec b-node /app/bin/combined rpc 'Enum.each(Process.list(), &:erlang.garbage_collect/1)'; sleep 5; probe settled_gc
docker logs b-node >"$OUT/$LABEL.log" 2>&1
grep -c -i "error" "$OUT/$LABEL.log" || true
