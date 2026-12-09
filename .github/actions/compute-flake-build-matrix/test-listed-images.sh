#!/usr/bin/env bash
# Tests for listed-images.sh. Needs only bash and jq.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}
listed() { IMAGE_LISTS="$1" IMAGES_ONLY="${IMAGES_ONLY:-false}" bash "$here/listed-images.sh"; }
value() { sed -n 's/^listed_images=//p' <<<"$1"; }

# No lists: no images, and still one output line.
out="$(listed '')"
[ "$(value "$out")" = "[]" ] || fail "empty lists: $out"
[ "$(wc -l <<<"$out" | tr -d ' ')" = 1 ] || fail "one output line"

# Comments, blanks, CRLF and indentation are ignored; names from two files sort together.
printf '# header\napollo\n\n  dbt  # trailing\r\n' >a.txt
printf 'hades\n# ixion\ncik-agent' >b.txt
out="$(listed $'a.txt\n  b.txt\n')"
[ "$(jq -r 'map(.name) | join(" ")' <<<"$(value "$out")")" = "apollo cik-agent dbt hades" ] ||
  fail "names: $out"
[ "$(jq -r '.[0].flake_attr' <<<"$(value "$out")")" = ".#images.apollo" ] || fail "flake_attr: $out"

# The negative controls: each refuses, naming the problem.
refuses() {
  local why="$1" lists="$2" want="$3" err
  if err="$(listed "$lists" 2>&1 >/dev/null)"; then fail "$why: accepted"; fi
  case $err in *"$want"*) ;; *) fail "$why: error does not name '$want': $err" ;; esac
}
refuses "missing list" $'a.txt\nmissing.txt' "missing.txt does not exist"
printf 'apollo\nimages.dbt\n' >bad.txt
refuses "attribute path" bad.txt "'images.dbt' is not"
printf 'dbt\n' >dup.txt
refuses "duplicate across files" $'a.txt\ndup.txt' "dbt is already listed in a.txt"
printf 'x\nx\n' >dup1.txt
refuses "duplicate in one file" dup1.txt "x is already listed in dup1.txt"
seq -f 'i%g' 1 257 >many.txt
refuses "over the matrix limit" many.txt "257 images listed"
# images-only with nothing listed would be a green run that published nothing.
if IMAGES_ONLY=true listed '' >/dev/null 2>&1; then fail "images-only with no lists accepted"; fi
printf '# nothing\n' >none.txt
err="$(IMAGES_ONLY=true listed none.txt 2>&1 >/dev/null || true)"
case $err in *"images-only is set but no image is listed"*) ;; *) fail "images-only empty: $err" ;; esac
[ "$(value "$(IMAGES_ONLY=true listed a.txt)")" != "[]" ] || fail "images-only with images"
seq -f 'i%g' 1 256 >fits.txt
[ "$(jq length <<<"$(value "$(listed fits.txt)")")" = 256 ] || fail "256 fit"

echo "ok"
