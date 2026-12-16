#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# scripts/sukhi-gov-update.sh(と sukhi-update-all.sh の gov の段)を、偽の skopeo・cosign で
# 通して確かめる(`make test-gov-update`)。偽の skopeo は、手で作った image(dir: の形)を返す。
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
gu="$here/sukhi-gov-update.sh"
ua="$here/sukhi-update-all.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export SUKHI_LANG=en
export SUKHI_STATE_DIR="$work/state"
export SUKHI_GOV_DIR="$work/srv"
mkdir -p "$work/bin" "$work/images"

# 手で image を作る: $1 = 名前、残り = "path=中身" (gov/ の下に置かれる)。
make_image() {
  local name="$1"; shift
  local root="$work/build-$name" img="$work/images/$name" kv hex cfg
  mkdir -p "$root" "$img"
  for kv in "$@"; do mkdir -p "$(dirname "$root/${kv%%=*}")"; printf '%s' "${kv#*=}" > "$root/${kv%%=*}"; done
  tar -czf "$work/layer.tgz" -C "$root" .
  hex="$(sha256sum "$work/layer.tgz" | cut -d' ' -f1)"; mv "$work/layer.tgz" "$img/$hex"
  printf '{"architecture":"arm64","os":"linux"}' > "$work/cfg"
  cfg="$(sha256sum "$work/cfg" | cut -d' ' -f1)"; mv "$work/cfg" "$img/$cfg"
  printf '{"schemaVersion":2,"config":{"digest":"sha256:%s"},"layers":[{"digest":"sha256:%s"}]}' "$cfg" "$hex" > "$img/manifest.json"
  # 一つの image に一つのダイジェスト(index の代わり)。
  printf 'sha256:%s\n' "$(printf '%s' "$name" | sha256sum | cut -d' ' -f1)" > "$img/.digest"
}

# 偽の skopeo。タグ(:の後ろ)か @sha256 を、作った image の名前に引き当てる。
cat > "$work/bin/skopeo" <<SH
#!/usr/bin/env bash
images="$work/images"
pick() { # docker://REF -> image dir
  local r="\${1#docker://}" d
  case "\$r" in
    *@*@*) echo "invalid reference: \$r" >&2; exit 1 ;;
    *@sha256:*) for d in "\$images"/*; do [ "\$(cat "\$d/.digest")" = "\${r##*@}" ] && { echo "\$d"; return; }; done ;;
    *) d="\$images/\${r##*:}"; [ -d "\$d" ] && { echo "\$d"; return; } ;;
  esac
  echo "manifest unknown" >&2; exit 1
}
case "\$1" in
  inspect) cat "\$(pick "\${@: -1}")/.digest" ;;
  copy) shift; [ "\$1" = --quiet ] && shift; src="\$(pick "\$1")" || exit 1; dst="\${2#dir:}"; mkdir -p "\$dst"; cp "\$src"/* "\$dst"/ ;;
  *) exit 64 ;;
esac
SH
cat > "$work/bin/cosign" <<'SH'
#!/usr/bin/env bash
[ "${FAKE_BADSIG:-0}" = 1 ] && { echo "no matching signatures" >&2; exit 1; }
exit 0
SH
chmod +x "$work/bin/skopeo" "$work/bin/cosign"
export PATH="$work/bin:$PATH"

make_image sha-aaaaaaa gov/index.html='<p>one</p><script src="/assets/a1.js">' gov/assets/a1.js='one()'
make_image sha-bbbbbbb gov/index.html='<p>two</p><script src="/assets/b2.js">' gov/assets/b2.js='two()'
make_image sha-empty   other/readme.txt='not gov'
# レジストリの manifest は字下げされていることもある(config のほうが先の行に出る)。
make_image sha-ccccccc gov/index.html='<p>three</p>'
python3 -m json.tool "$work/images/sha-ccccccc/manifest.json" > "$work/indented.json"
mv "$work/indented.json" "$work/images/sha-ccccccc/manifest.json"

fail=0
ok()  { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }
has() { grep -q -- "$2" "$1" 2>/dev/null; }
run() { "$@" >"$work/out" 2>&1; }
ref() { echo "ghcr.io/sukhi-social/sukhi-fedi-web-gov:$1"; }

echo "# no dir"
run "$gu" plan --tag "$(ref sha-aaaaaaa)" && bad "missing dir is an error" || ok "missing dir is an error"
has "$work/out" 'does not exist' && ok "says the dir is missing" || { cat "$work/out"; bad "says the dir is missing"; }

mkdir -p "$SUKHI_GOV_DIR/assets"
printf '{"api_base":"https://example.test","client_id":"c"}' > "$SUKHI_GOV_DIR/config.json"
printf 'old' > "$SUKHI_GOV_DIR/index.html"
printf 'old()' > "$SUKHI_GOV_DIR/assets/old.js"

echo "# plan"
run "$gu" plan --tag "$(ref sha-aaaaaaa)" || { cat "$work/out"; bad "plan exits 0"; }
has "$work/out" 'plan only' && ok "plan says plan only" || bad "plan says plan only"
has "$SUKHI_GOV_DIR/index.html" '^old$' && ok "plan changes nothing" || bad "plan changes nothing"

echo "# bad signature"
FAKE_BADSIG=1 run "$gu" apply --tag "$(ref sha-aaaaaaa)" --yes && bad "bad signature refused" || ok "bad signature refused"
has "$SUKHI_GOV_DIR/index.html" '^old$' && ok "bad signature changes nothing" || bad "bad signature changes nothing"

echo "# image without gov"
run "$gu" apply --tag "$(ref sha-empty)" --yes && bad "image without gov refused" || ok "image without gov refused"
has "$work/out" 'no gov page' && ok "says what is wrong" || { cat "$work/out"; bad "says what is wrong"; }
[ -f "$SUKHI_GOV_DIR/assets/old.js" ] && ok "refusal changes nothing" || bad "refusal changes nothing"

echo "# apply"
run "$gu" apply --tag "$(ref sha-aaaaaaa)" --yes || { cat "$work/out"; bad "apply exits 0"; }
has "$SUKHI_GOV_DIR/index.html" 'one' && ok "new index.html" || bad "new index.html"
[ -f "$SUKHI_GOV_DIR/assets/a1.js" ] && ok "new asset" || bad "new asset"
[ ! -e "$SUKHI_GOV_DIR/assets/old.js" ] && ok "old asset removed" || bad "old asset removed"
has "$SUKHI_GOV_DIR/config.json" 'example.test' && ok "config.json kept" || bad "config.json kept"
[ ! -e "$SUKHI_GOV_DIR/.index.html.new" ] && ok "no temp file left" || bad "no temp file left"
has "$SUKHI_STATE_DIR/web-gov/current" '@sha256:' && ok "recorded by digest" || bad "recorded by digest"

echo "# same again"
run "$gu" apply --tag "$(ref sha-aaaaaaa)" --yes || bad "same apply exits 0"
has "$work/out" 'already in place' && ok "same build is left alone" || { cat "$work/out"; bad "same build is left alone"; }

echo "# next build, then back"
run "$gu" apply --tag "$(ref sha-bbbbbbb)" --yes || { cat "$work/out"; bad "second apply exits 0"; }
has "$SUKHI_GOV_DIR/index.html" 'two' && ok "second index.html" || bad "second index.html"
[ ! -e "$SUKHI_GOV_DIR/assets/a1.js" ] && ok "first asset removed" || bad "first asset removed"
run "$gu" rollback --yes || { cat "$work/out"; bad "rollback exits 0"; }
has "$SUKHI_GOV_DIR/index.html" 'one' && ok "rollback puts the first back" || bad "rollback puts the first back"
has "$SUKHI_GOV_DIR/config.json" 'example.test' && ok "config.json kept on rollback" || bad "config.json kept on rollback"

echo "# update-all: gov only"
echo "# indented manifest, digest-pinned ref"
mkdir -p "$work/srv2"
SUKHI_GOV_DIR="$work/srv2" SUKHI_STATE_DIR="$work/state2" run "$gu" apply --tag "$(ref sha-ccccccc)" --yes </dev/null || { cat "$work/out"; bad "indented manifest applies"; }
has "$work/srv2/index.html" 'three' && ok "indented manifest applies" || bad "indented manifest applies"
pinned="ghcr.io/sukhi-social/sukhi-fedi-web-gov@$(cat "$work/images/sha-aaaaaaa/.digest")"
SUKHI_GOV_DIR="$work/srv2" SUKHI_STATE_DIR="$work/state2" run "$gu" apply --tag "$pinned" --yes </dev/null || { cat "$work/out"; bad "digest-pinned ref applies"; }
has "$work/srv2/index.html" 'one' && ok "digest-pinned ref applies" || bad "digest-pinned ref applies"

# unit なし(# の行は読み飛ばす)。gov の段だけが走る。
SUKHI_TARGETS='# none' run "$ua" plan --sha sha-bbbbbbb || { cat "$work/out"; bad "update-all plan exits 0"; }
has "$work/out" 'sukhi-fedi-web-gov:sha-bbbbbbb' && ok "update-all plans gov at the same sha" || { cat "$work/out"; bad "update-all plans gov at the same sha"; }
has "$SUKHI_GOV_DIR/index.html" 'one' && ok "update-all plan changes nothing" || bad "update-all plan changes nothing"
SUKHI_TARGETS='# none' run "$ua" apply --sha sha-bbbbbbb --yes </dev/null || { cat "$work/out"; bad "update-all apply exits 0"; }
has "$SUKHI_GOV_DIR/index.html" 'two' && ok "update-all puts gov in place" || bad "update-all puts gov in place"
SUKHI_TARGETS='# none' run "$ua" apply --sha sha-0000000 --yes </dev/null || { cat "$work/out"; bad "update-all with no gov image exits 0"; }
has "$work/out" 'left as it is' && ok "no gov image for the sha: gov left alone" || { cat "$work/out"; bad "no gov image for the sha: gov left alone"; }
has "$SUKHI_GOV_DIR/index.html" 'two' && ok "gov unchanged when its image is missing" || bad "gov unchanged when its image is missing"
SUKHI_GOV=0 SUKHI_TARGETS='# none' run "$ua" plan --sha sha-aaaaaaa || bad "update-all SUKHI_GOV=0 exits 0"
has "$work/out" 'skipped' && ok "SUKHI_GOV=0 skips gov" || { cat "$work/out"; bad "SUKHI_GOV=0 skips gov"; }
SUKHI_GOV_DIR="$work/nowhere" SUKHI_TARGETS='# none' run "$ua" plan --sha sha-aaaaaaa || bad "update-all without gov dir exits 0"
has "$work/out" 'skipped' && ok "no gov dir skips gov" || bad "no gov dir skips gov"

exit "$fail"
