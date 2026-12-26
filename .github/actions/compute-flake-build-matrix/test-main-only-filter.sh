#!/usr/bin/env bash
# Tests for main-only-filter.sh and the meta.ci.gate handling in annotate.jq/include.jq.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fail() {
  echo "FAIL: $*" >&2
  exit 1
}
inc() { jq -c -f "$here/include.jq"; }
ann() { jq -s -c --arg system x -f "$here/annotate.jq"; }
errf=$(mktemp)
trap 'rm -f "$errf"' EXIT

m='[{"category":"checks","name":"a","gate":"main"},{"category":"checks","name":"b"},{"category":"packages","name":"c","gate":"main"}]'

out=$(LEAVE_MAIN_ONLY=true bash "$here/main-only-filter.sh" <<<"$m" 2>"$errf") || fail "true failed"
[ "$out" = '[{"category":"checks","name":"b"}]' ] || fail "true must drop gate=main (got $out)"
[ "$(cat "$errf")" = "left to main: checks.a, packages.c" ] || fail "true must list them (got $(cat "$errf"))"

# Negative control: false changes nothing, and the marked targets are still there.
out=$(LEAVE_MAIN_ONLY=false bash "$here/main-only-filter.sh" <<<"$m" 2>&1)
[ "$out" = "$(jq -c . <<<"$m")" ] || fail "false must be the identity (got $out)"
out=$(bash "$here/main-only-filter.sh" <<<"$m" 2>&1)
[ "$out" = "$(jq -c . <<<"$m")" ] || fail "unset must be the identity (got $out)"

# Nothing marked: none.
err=$(LEAVE_MAIN_ONLY=true bash "$here/main-only-filter.sh" <<<'[{"category":"checks","name":"b"}]' 2>&1 >/dev/null)
[ "$err" = "left to main: none" ] || fail "none expected (got $err)"

# A typo in the switch is an error.
if LEAVE_MAIN_ONLY=yes bash "$here/main-only-filter.sh" <<<"$m" >/dev/null 2>&1; then fail "bad switch accepted"; fi

# annotate + include: gate rides through; absent stays absent.
ev() { printf '{"attr":"checks.%s","drvPath":"/nix/store/%s.drv","outputs":{"out":"/nix/store/%s"},"cacheStatus":"notBuilt","meta":%s}\n' "$1" "$2" "$2" "$3"; }
r=$({
  ev g g1 '{"ci":{"gate":"main"}}'
  ev p p1 '{}'
} | ann | inc)
[ "$(jq -c 'map([.name, .gate])' <<<"$r")" = '[["g","main"],["p",null]]' ] || fail "gate carry (got $r)"
[ "$(jq -r '.[1] | has("gate")' <<<"$r")" = false ] || fail "absent gate must stay absent"
[ "$(LEAVE_MAIN_ONLY=true bash "$here/main-only-filter.sh" <<<"$r" 2>/dev/null | jq -r 'map(.name) | join(",")')" = p ] || fail "pipeline drop"

# Bad gate values error naming the attr.
for bad in '"pr"' 'true' '1' '["main"]'; do
  if out=$(ev x x1 "{\"ci\":{\"gate\":$bad}}" | ann | inc 2>&1); then fail "bad gate $bad accepted: $out"; fi
  case $out in *"checks.x"*"meta.ci.gate"*) ;; *) fail "bad gate error lacks attr: $out" ;; esac
done

# Twins (one out path): main-only only if every twin is.
tw() { printf '{"attr":"%s","drvPath":"/nix/store/t.drv","outputs":{"out":"/nix/store/t"},"cacheStatus":"notBuilt","meta":%s}\n' "$1" "$2"; }
r=$({
  tw checks.t '{"ci":{"gate":"main"}}'
  tw packages.t '{}'
} | ann | inc)
[ "$(jq -c 'map(has("gate"))' <<<"$r")" = '[false]' ] || fail "an unmarked twin keeps the job (got $r)"
r=$({
  tw checks.t '{}'
  tw packages.t '{"ci":{"gate":"main"}}'
} | ann | inc)
[ "$(jq -c 'map(has("gate"))' <<<"$r")" = '[false]' ] || fail "an unmarked first twin keeps the job (got $r)"
r=$({
  tw checks.t '{"ci":{"gate":"main"}}'
  tw packages.t '{"ci":{"gate":"main"}}'
} | ann | inc)
[ "$(jq -c 'map(.gate)' <<<"$r")" = '["main"]' ] || fail "all-marked twins are main-only (got $r)"

echo "main-only-filter: all tests passed"
