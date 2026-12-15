#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Move a 0.4 server (a6253f7, v0.4.14, the PostgreSQL store) to this version. The host-side
# door to SukhiFedi.Release.export_legacy_pg/3, import_legacy/1 and reset_legacy_import/1
# (docs/OPS_MIGRATE_FROM_0_4.ja.md): each step runs the NEW image once (`podman run --rm …
# bin/combined eval`, or docker), with the new server's settings and data volume. Nothing here decides
# anything; the checks live in the app.
#
#   sukhi-migrate-0.4.sh check           # count the old rows and unfinished work; writes nothing
#   sukhi-migrate-0.4.sh backup          # pg_dump of the old database into the work directory
#   sukhi-migrate-0.4.sh export          # rows.edn + rows.manifest.json from the old database
#   sukhi-migrate-0.4.sh import          # into the new, empty server (its unit stopped)
#   sukhi-migrate-0.4.sh reset --confirm "erase the new server's data"
#                                        # undo a stopped import on the NEW server only
#
# The old database is only ever read (the export runs in a READ ONLY transaction), so every
# step can be run again. `import` only fills an empty server; after a stop, `reset`, then
# `import` again.
#
# Settings (environment):
#   OLD_DATABASE_URL  the 0.4 server's database, ecto://USER:PASS@HOST:PORT/NAME   (required)
#   SUKHI_IMAGE       the new combined image (required; the one the new unit runs)
#   SUKHI_ENV_FILE    the new server's variables (required): DB_*, LEGAL_FLAVOR, DATALEVIN_DIR, …
#                     the same file its unit reads. Secrets must be in it, not in files.
#   SUKHI_VOLUME      the new data volume, at /var/lib/sukhi        (sukhi-data)
#   SUKHI_INSTANCE    the new instance.json, read-only at /etc/sukhi/instance.json (unset: none)
#   SUKHI_PODMAN_ARGS more `run` options, e.g. "--network sukhi_default" to reach the old
#                     compose's postgres                                (none)
#   SUKHI_CLI         podman | docker                               (podman if found, else docker)
#   SUKHI_WORK_DIR    where the dump, rows.edn and the reports go   (./sukhi-migrate-0.4)
#   SUKHI_UNIT        the new gateway's unit, which must be stopped (sukhi-gateway)
#   SUKHI_ASSUME_STOPPED=1  the new gateway is not that unit (or runs as another user): you say it is stopped
#   SUKHI_SCOPE       user | system                                 (user)
#   SUKHI_PG_IMAGE    for pg_dump when the host has none            (docker.io/library/postgres:16)
#   SUKHI_ALLOW_PENDING=1  export even with an undelivered outbox or due jobs (they are dropped)
#
# Exit status: 0 ok · 1 usage or settings · 2 the app said no · 3 a check after the step failed.
# The app side is rehearsed in CI (.github/workflows/migrate-0.4.yml); this script is not yet
# run on a real box.

set -euo pipefail

WORK="${SUKHI_WORK_DIR:-./sukhi-migrate-0.4}"
VOLUME="${SUKHI_VOLUME:-sukhi-data}"
UNIT="${SUKHI_UNIT:-sukhi-gateway}"
SCOPE="${SUKHI_SCOPE:-user}"
PG_IMAGE="${SUKHI_PG_IMAGE:-docker.io/library/postgres:16}"
RESET_WORDS="erase the new server's data"
CLI="${SUKHI_CLI:-$(command -v podman >/dev/null && echo podman || echo docker)}"

case "$SCOPE" in
  user)   SCTL=(systemctl --user) ;;
  system) SCTL=(systemctl) ;;
  *) echo "error: SUKHI_SCOPE must be user or system" >&2; exit 1 ;;
esac

die() { echo "error: $1" >&2; exit "${2:-1}"; }
say() { echo "→ $*"; }

need() {
  local name
  for name in "$@"; do
    [ -n "${!name:-}" ] || die "set $name (see the top of this script)"
  done
}

# ecto://user:pass@host:port/name → "host port name"
url_parts() {
  local rest="${1#*://}"
  rest="${rest#*@}"
  local hostport="${rest%%/*}" name="${rest#*/}"
  name="${name%%\?*}"
  local host="${hostport%%:*}" port=5432
  [ "$hostport" != "$host" ] && port="${hostport#*:}"
  echo "$host $port $name"
}

# ecto://USER:PASS@HOST:PORT/NAME → postgresql://USER@HOST:PORT/NAME, and the percent-decoded PASS
# alone, so the password goes to pg_dump in PGPASSWORD and not in its command line (`ps`).
pg_url() {
  local rest="${OLD_DATABASE_URL#*://}"
  case "$rest" in
    *@*) local user="${rest%%@*}"; echo "postgresql://${user%%:*}@${rest#*@}" ;;
    *) echo "postgresql://$rest" ;;
  esac
}

pg_pass() {
  local rest="${OLD_DATABASE_URL#*://}" userinfo pass
  case "$rest" in *@*) ;; *) return 0 ;; esac
  userinfo="${rest%%@*}"
  case "$userinfo" in *:*) ;; *) return 0 ;; esac
  pass="${userinfo#*:}"
  printf '%b' "${pass//%/\\x}"
}

env_value() { sed -n "s/^$1=//p" "$SUKHI_ENV_FILE" | tail -n 1 | tr -d '"'"'"; }

# The import and the reset write the NEW database: refuse if it is the old one.
not_the_old_db() {
  read -r ohost oport oname <<<"$(url_parts "$OLD_DATABASE_URL")"
  local nhost nport nname
  nhost="$(env_value DB_HOST)"; nhost="${nhost:-localhost}"
  nport="$(env_value DB_PORT)"; nport="${nport:-5432}"
  nname="$(env_value DB_NAME)"; nname="${nname:-sukhi_fedi}"
  if [ "$oname" = "$nname" ] && [ "$oport" = "$nport" ]; then
    case "$ohost:$nhost" in
      "$nhost:$ohost"|localhost:127.0.0.1|127.0.0.1:localhost)
        die "the new server's DB_NAME ($nname) is the old database. Give the new server its own (e.g. sukhi_fedi_v1); the old one stays as it is." ;;
    esac
  fi
}

# Only "inactive" or "failed" says stopped. An answer that is not one of those (no user bus when
# run as another user or root, a unit of another name) is not "stopped": the reset empties tables,
# so say so by hand with SUKHI_ASSUME_STOPPED=1 (the new gateway runs some other way and is stopped).
unit_stopped() {
  [ "${SUKHI_ASSUME_STOPPED:-0}" = 1 ] && return 0
  local state
  state="$("${SCTL[@]}" is-active "$UNIT" 2>&1 || true)"
  case "$state" in
    inactive|failed) ;;
    active|activating|reloading|deactivating)
      die "$UNIT is running. The import opens the store itself: ${SCTL[*]} stop $UNIT" ;;
    *)
      die "cannot tell whether $UNIT is stopped (${SCTL[*]} says: ${state:-nothing}). Run this as the user of the unit (SUKHI_SCOPE), or stop the new gateway yourself and set SUKHI_ASSUME_STOPPED=1" ;;
  esac
}

# One run of the new image: `bin/combined eval CODE`, with the new server's settings.
new_eval() {
  local args=(--rm --env-file "$SUKHI_ENV_FILE" -e OLD_DATABASE_URL
              -v "$VOLUME:/var/lib/sukhi" -v "$(cd "$WORK" && pwd):/import:Z")
  [ -n "${SUKHI_INSTANCE:-}" ] && args+=(-v "$SUKHI_INSTANCE:/etc/sukhi/instance.json:ro,Z")
  # shellcheck disable=SC2206 # word-split on purpose: extra options as written
  [ -n "${SUKHI_PODMAN_ARGS:-}" ] && args+=($SUKHI_PODMAN_ARGS)
  "$CLI" run "${args[@]}" "$SUKHI_IMAGE" /app/bin/combined eval "$1"
}

pending_opt() { [ "${SUKHI_ALLOW_PENDING:-0}" = 1 ] && echo ", allow_pending: true" || true; }

cmd_check() {
  need OLD_DATABASE_URL SUKHI_IMAGE SUKHI_ENV_FILE
  mkdir -p "$WORK"
  say "counting the old rows (nothing is written)"
  new_eval "SukhiFedi.Release.export_legacy_pg(System.fetch_env!(\"OLD_DATABASE_URL\"), \"/import/rows.edn\", dry_run: true$(pending_opt))" \
    || die "the export check stopped: read the last lines above" 2
}

cmd_backup() {
  need OLD_DATABASE_URL
  mkdir -p "$WORK"
  read -r host port name <<<"$(url_parts "$OLD_DATABASE_URL")"
  local out
  out="$WORK/old-$name-$(date -u +%Y%m%dT%H%M%SZ).dump"
  local pgurl
  pgurl="$(pg_url)"
  export PGPASSWORD
  PGPASSWORD="$(pg_pass)"
  say "pg_dump $name → $out"
  if command -v pg_dump >/dev/null; then
    pg_dump --format=custom --file="$out" "$pgurl"
    pg_restore --list "$out" >/dev/null || die "the dump's table of contents does not read: $out" 3
  else
    # shellcheck disable=SC2206
    "$CLI" run --rm -e PGPASSWORD ${SUKHI_PODMAN_ARGS:-} -v "$(cd "$WORK" && pwd):/dump:Z" "$PG_IMAGE" \
      sh -c "pg_dump --format=custom --file=/dump/$(basename "$out") '$pgurl' && pg_restore --list /dump/$(basename "$out") >/dev/null" \
      || die "pg_dump failed (or the dump's table of contents does not read)" 3
  fi
  say "backup: $out ($(du -h "$out" | cut -f1))"
}

cmd_export() {
  need OLD_DATABASE_URL SUKHI_IMAGE SUKHI_ENV_FILE
  mkdir -p "$WORK"
  say "writing $WORK/rows.edn from the old database (read only)"
  new_eval "SukhiFedi.Release.export_legacy_pg(System.fetch_env!(\"OLD_DATABASE_URL\"), \"/import/rows.edn\"$(pending_opt))" \
    | tee "$WORK/export.log"
  [ "${PIPESTATUS[0]}" = 0 ] || die "the export stopped: read $WORK/export.log" 2
  check_sha
}

check_sha() {
  local want got
  want="$(sed -n 's/.*"sha256": *"\([0-9a-f]*\)".*/\1/p' "$WORK/rows.manifest.json")"
  got="$(sha256sum "$WORK/rows.edn" | cut -d' ' -f1)"
  [ -n "$want" ] && [ "$want" = "$got" ] \
    || die "rows.edn does not match its manifest (sha256 $got, manifest $want): export again" 3
  say "rows.edn matches its manifest (sha256 $got)"
}

cmd_import() {
  need OLD_DATABASE_URL SUKHI_IMAGE SUKHI_ENV_FILE
  [ -f "$WORK/rows.edn" ] || die "no $WORK/rows.edn: run export first"
  not_the_old_db
  unit_stopped
  check_sha
  say "bringing the new database's tables up to date, then importing"
  new_eval 'Ecto.Migrator.with_repo(SukhiFedi.AccountRepo, &Ecto.Migrator.run(&1, :up, all: true)); SukhiFedi.Release.import_legacy("/import/rows.edn")' \
    | tee "$WORK/import.log"
  [ "${PIPESTATUS[0]}" = 0 ] || die "the import stopped: read $WORK/import.log, then reset and import again" 2
  compare
}

# Every table the export wrote and the import knows: rows read == rows written by the export.
compare() {
  command -v jq >/dev/null || { say "jq not found: compare $WORK/rows.manifest.json with $WORK/import.log by hand"; return 0; }
  local bad=0 table n line
  while read -r table n; do
    line="$(grep -E "^$table: " "$WORK/import.log" || true)"
    [ -z "$line" ] && continue   # left out by the import (see its list)
    if ! grep -qE "read: $n[,}]" <<<"$line"; then
      echo "  $table: exported $n, import says: ${line#*: }" >&2
      bad=1
    fi
  done < <(jq -r '.written | to_entries[] | select(.value > 0) | "\(.key) \(.value)"' "$WORK/rows.manifest.json")
  [ "$bad" = 0 ] || die "some tables were not read whole (above)" 3
  say "every exported row was read by the import; skips and merges are in $WORK/import.log"
}

cmd_reset() {
  [ "${1:-}" = "--confirm" ] && [ "${2:-}" = "$RESET_WORDS" ] \
    || die "reset empties the NEW server's store and account tables. Run: $0 reset --confirm \"$RESET_WORDS\""
  need OLD_DATABASE_URL SUKHI_IMAGE SUKHI_ENV_FILE
  not_the_old_db
  unit_stopped
  new_eval "SukhiFedi.Release.reset_legacy_import(\"$RESET_WORDS\")" || die "the reset stopped" 2
}

case "${1:-}" in
  check)  cmd_check ;;
  backup) cmd_backup ;;
  export) cmd_export ;;
  import) cmd_import ;;
  reset)  shift; cmd_reset "$@" ;;
  *) sed -n '4,15p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
