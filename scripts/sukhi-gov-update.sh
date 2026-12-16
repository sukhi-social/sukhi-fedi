#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Put a new web-gov build into /srv/sukhi-gov, from the signed web-gov image
# (web-gov/Dockerfile: the build only, under /gov). config.json is kept.
# nginx keeps serving the files as before (infra/nginx/sukhi-gov.conf); nothing
# restarts. sukhi-update-all.sh runs this after the units, with the same sha,
# so a server update also brings gov's screens to the same commit.
#
#   sukhi-gov-update.sh plan     [--tag REF]           # resolve and show; change nothing
#   sukhi-gov-update.sh apply    [--tag REF] [--yes]   # verify, fetch, put in place
#   sukhi-gov-update.sh rollback [--yes]               # put the previous build back
#
# On a terminal, apply and rollback ask (Y/N)? first; --yes skips the question.
# Output is Japanese when SUKHI_LANG (or LANG) starts with ja.
#
# Settings (environment, all optional):
#   SUKHI_GOV_REF     image to follow          (ghcr.io/sukhi-social/sukhi-fedi-web-gov:v1)
#   SUKHI_GOV_DIR     where nginx serves gov   (/srv/sukhi-gov)
#   SUKHI_STATE_DIR   current/previous record  (${XDG_STATE_HOME:-~/.local/state}/sukhi-release; this uses web-gov/ in it)
#   SUKHI_LANG        ja | en
#   SUKHI_VERIFY      1 = cosign verify before fetching (default), 0 = skip
#   SUKHI_SIGNER_RE   accepted signer identity (same default as sukhi-swap-image.sh)
#
# Needs skopeo, tar, rsync (and cosign unless SUKHI_VERIFY=0). No container
# runtime: the image is never run, only unpacked. Run it as the user that owns
# SUKHI_GOV_DIR.
#
# Order of the swap: the new hashed assets first, then index.html, then the old
# files are removed. So the switch itself has no gap, but a page opened before it
# may ask for a removed asset afterwards and get a 404; a reload fixes that.

set -euo pipefail

REF="${SUKHI_GOV_REF:-ghcr.io/sukhi-social/sukhi-fedi-web-gov:v1}"
DIR="${SUKHI_GOV_DIR:-/srv/sukhi-gov}"
VERIFY="${SUKHI_VERIFY:-1}"
SIGNER_RE="${SUKHI_SIGNER_RE:-^https://github\\.com/sukhi-social/sukhi-fedi/\\.github/workflows/(release\\.yml@refs/tags/v.+|combined-sha\\.yml@refs/heads/main)$}"
STATE="${SUKHI_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/sukhi-release}/web-gov"

case "${SUKHI_LANG:-${LANG:-}}" in ja*) LANGX=ja ;; *) LANGX=en ;; esac

t() {
  local k="$1"; shift
  if [ "$LANGX" = ja ]; then
    case "$k" in
      tag)        printf 'タグ          %s' "$1" ;;
      digest)     printf 'ダイジェスト  %s' "$1" ;;
      dir)        printf '置き場        %s' "$1" ;;
      now)        printf '今の gov       %s' "${1:-(記録なし)}" ;;
      noconfig)   printf '%s/config.json がありません。頁は sukhi.social を見に行きます (docs/JOIN.md「Putting web-gov up」)' "$1" ;;
      same)       printf '同じ gov が置いてあります。何もしません。' ;;
      planonly)   printf '確認だけです。置き直すには apply を指定してください。' ;;
      confirm)    printf 'gov を置き直しますか (Y/N)? ' ;;
      cancelled)  printf '中止しました。何も変更していません。' ;;
      verify)     printf '署名を確認しています' ;;
      noverify)   printf '署名の確認を省きました (SUKHI_VERIFY=0)' ;;
      badsig)     printf '署名を確認できません: %s\n何も変更していません。' "$1" ;;
      fetch)      printf 'image を取得しています' ;;
      badimage)   printf 'image に gov の頁がありません (/gov/index.html): %s\n何も変更していません。' "$1" ;;
      put)        printf '置き直しています' ;;
      ok)         printf '完了しました' ;;
      nodir)      printf '%s がありません。この箱では gov を置いていないなら、何もしなくて大丈夫です。' "$1" ;;
      nowrite)    printf '%s に書けません。持ち主のユーザーで実行してください。' "$1" ;;
      noprev)     printf '前の gov の記録がありません' ;;
      back)       printf '前の gov に戻します: %s' "$1" ;;
      nobin)      printf '%s が見つかりません' "$1" ;;
      noresolve)  printf '%s を解決できません' "$1" ;;
      baddigest)  printf '想定外のダイジェストです: %s' "$1" ;;
      badopt)     printf 'オプションが違います: %s' "$1" ;;
      usage)      printf '使い方: %s plan|apply|rollback [--tag REF] [--yes]' "$1" ;;
    esac
  else
    case "$k" in
      tag)        printf 'tag        %s' "$1" ;;
      digest)     printf 'digest     %s' "$1" ;;
      dir)        printf 'dir        %s' "$1" ;;
      now)        printf 'now        %s' "${1:-(not recorded)}" ;;
      noconfig)   printf '%s/config.json is missing; the page will call sukhi.social (docs/JOIN.md "Putting web-gov up")' "$1" ;;
      same)       printf 'this build is already in place' ;;
      planonly)   printf 'plan only. run with: apply' ;;
      confirm)    printf 'Put this gov build in place (Y/N)? ' ;;
      cancelled)  printf 'cancelled. nothing was changed.' ;;
      verify)     printf 'verify signature' ;;
      noverify)   printf 'verify skipped (SUKHI_VERIFY=0)' ;;
      badsig)     printf 'signature check failed for %s; nothing was changed' "$1" ;;
      fetch)      printf 'fetch' ;;
      badimage)   printf 'no gov page in the image (/gov/index.html): %s; nothing was changed' "$1" ;;
      put)        printf 'put in place' ;;
      ok)         printf 'ok' ;;
      nodir)      printf '%s does not exist; if this box does not serve gov, there is nothing to do' "$1" ;;
      nowrite)    printf 'cannot write to %s; run as the user that owns it' "$1" ;;
      noprev)     printf 'no previous build recorded' ;;
      back)       printf 'back to %s' "$1" ;;
      nobin)      printf '%s not found' "$1" ;;
      noresolve)  printf 'cannot resolve %s' "$1" ;;
      baddigest)  printf 'unexpected digest: %s' "$1" ;;
      badopt)     printf 'unknown option: %s' "$1" ;;
      usage)      printf 'usage: %s plan|apply|rollback [--tag REF] [--yes]' "$1" ;;
    esac
  fi
}

die() { echo "error: $(t "$@")" >&2; exit 1; }
say() { echo "== $(t "$@")"; }
note() { echo "   $(t "$@")"; }

YES=0
cmd="${1:-plan}"; shift || true
case "$cmd" in plan|apply|rollback) ;; *) die usage "$0" ;; esac
while [ $# -gt 0 ]; do
  case "$1" in
    --tag) REF="${2:?--tag needs a value}"; shift 2 ;;
    -y|--yes) YES=1; shift ;;
    *) die badopt "$1" ;;
  esac
done

for bin in skopeo tar rsync $([ "$VERIFY" = 1 ] && echo cosign); do
  command -v "$bin" >/dev/null || die nobin "$bin"
done

confirm() {
  [ "$YES" = 1 ] && return 0
  [ -t 0 ] || return 0
  local a
  while :; do
    printf '%s' "$(t confirm)"; read -r a || return 1
    case "$a" in [Yy]|[Yy][Ee][Ss]) return 0 ;; [Nn]|[Nn][Oo]|"") return 1 ;; esac
  done
}

read_state() { [ -f "$STATE/$1" ] && cat "$STATE/$1" || true; }

record() {
  mkdir -p "$STATE"
  local cur; cur="$(read_state current)"
  [ -n "$cur" ] && printf '%s\n' "$cur" > "$STATE/previous"
  printf '%s\n' "$1" > "$STATE/current"
  printf '%s %s %s\n' "$(date -u +%FT%TZ)" "$1" "$2" >> "$STATE/history"
}

resolve() {
  local d
  d="$(skopeo inspect --no-tags --format '{{.Digest}}' "docker://$REF")" || die noresolve "$REF"
  case "$d" in sha256:*) printf '%s\n' "$d" ;; *) die baddigest "$d" ;; esac
}

# Unpack the image's layers, in order, into $2. `dir:` writes the image
# manifest as manifest.json and each blob under its bare hex digest. The
# layers are read from the manifest's "layers" list (no jq on the box): drop
# the newlines, then keep only what is inside that array, so an indented
# manifest and the config digest before it make no difference.
unpack() { # src dest
  local img="$WORK/img" hex
  skopeo copy --quiet "docker://$1" "dir:$img" >/dev/null
  mkdir -p "$2"
  for hex in $(tr -d ' \t\r\n' < "$img/manifest.json" | sed 's/.*"layers":\[//; s/\].*//' | grep -o 'sha256:[0-9a-f]\{64\}' | sed 's/^sha256://'); do
    tar -xf "$img/$hex" -C "$2"
  done
}

put_in_place() { # new-root (holds index.html)
  local new="$1"
  # 1. everything but index.html and config.json, without deleting: the old
  #    index.html still finds its assets, the new ones are already there.
  rsync -a --exclude /config.json --exclude /index.html "$new/" "$DIR/"
  # 2. the entry page, in one rename.
  cp "$new/index.html" "$DIR/.index.html.new"
  mv -f "$DIR/.index.html.new" "$DIR/index.html"
  # 3. now drop what the new build doesn't have. config.json stays.
  rsync -a --delete --exclude /config.json "$new/" "$DIR/"
}

case "$cmd" in
  plan|apply)
    [ -d "$DIR" ] || die nodir "$DIR"
    digest="$(resolve)"
    repo="${REF%@*}"          # REF may already be pinned (repo@sha256:…)
    src="${repo%:*}@$digest"
    current="$(read_state current)"
    say tag "$REF"
    say digest "$digest"
    say dir "$DIR"
    say now "$current"
    [ -f "$DIR/config.json" ] || note noconfig "$DIR"
    if [ "$current" = "$src" ] && [ -f "$DIR/index.html" ]; then say same; exit 0; fi
    [ "$cmd" = plan ] && { say planonly; exit 0; }
    ;;
  rollback)
    [ -d "$DIR" ] || die nodir "$DIR"
    src="$(read_state previous)"
    [ -n "$src" ] || die noprev
    say back "$src"
    REF="$src"
    ;;
esac

[ -w "$DIR" ] || die nowrite "$DIR"
confirm || { say cancelled; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

if [ "$VERIFY" = 1 ]; then
  say verify
  cosign verify \
    --certificate-oidc-issuer https://token.actions.githubusercontent.com \
    --certificate-identity-regexp "$SIGNER_RE" \
    "$src" >/dev/null || die badsig "$src"
else
  say noverify
fi

say fetch
unpack "$src" "$WORK/root"
[ -f "$WORK/root/gov/index.html" ] || die badimage "$src"

say put
put_in_place "$WORK/root/gov"
record "$src" "$REF"
say ok
