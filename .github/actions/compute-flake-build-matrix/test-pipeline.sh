#!/usr/bin/env bash
# End-to-end test of detect's matrix chain, as nix.yml runs it: raw nix-eval-jobs lines
# -> annotate.jq -> include.jq -> mark-build-first.sh -> affected-filter.sh / warm-gate.sh.
# Each consumer is tested alone in its own test-*.sh, on hand-built entries; this one
# feeds them what the stage before them really emits, so a field one stage drops and a
# later stage reads fails here. (include.jq once dropped store_path: the affected filter
# kept every target and the warm gate never fired, while both unit tests passed.)
# Run: nix shell nixpkgs#jq -c bash test-pipeline.sh
# Negative control: INCLUDE_JQ=<a store_path-less include.jq> bash test-pipeline.sh must fail.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
include_jq=${INCLUDE_JQ:-$here/include.jq}

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# What nix-eval-jobs --check-cache-status --meta prints, one object per line.
evals=$(
  cat <<'EOF'
{"attr":"packages.seed","drvPath":"/nix/store/d1-seed.drv","outputs":{"out":"/nix/store/aaa-seed"},"cacheStatus":"notBuilt","meta":{}}
{"attr":"checks.same","drvPath":"/nix/store/d2-same.drv","outputs":{"out":"/nix/store/bbb-same"},"cacheStatus":"notBuilt","meta":{}}
{"attr":"checks.changed","drvPath":"/nix/store/d3-changed.drv","outputs":{"out":"/nix/store/ccc-changed"},"cacheStatus":"notBuilt","meta":{}}
{"attr":"checks.cached","drvPath":"/nix/store/d4-cached.drv","outputs":{"out":"/nix/store/ddd-cached"},"cacheStatus":"cached","meta":{}}
EOF
)

# detect: the same programs, in the same order, as main.sh.
stage_err=$(mktemp)
matrix=$(jq -s -c --arg system x86_64-linux -f "$here/annotate.jq" <<<"$evals" |
  jq -c -f "$include_jq" |
  BUILD_FIRST=packages.seed bash "$here/mark-build-first.sh" 2>"$stage_err") ||
  fail "detect chain failed: $(cat "$stage_err")"
[ "$(jq -r 'map(.name) | sort | join(",")' <<<"$matrix")" = "changed,same,seed" ] ||
  fail "detect must keep exactly the uncached targets (got $(jq -c 'map(.name)' <<<"$matrix"))"

# affected filter: the base built `same` and `seed` at the same out paths.
base=$(mktemp)
trap 'rm -f "$base" "$stage_err"' EXIT
printf '%s' '{"checks.x86_64-linux.same":"/nix/store/bbb-same","checks.x86_64-linux.changed":"/nix/store/zzz-changed","packages.x86_64-linux.seed":"/nix/store/aaa-seed"}' >"$base"
counts=$(BASE_OUTS=$base bash "$here/affected-filter.sh" <<<"$matrix" 2>&1 >/dev/null)
kept=$(BASE_OUTS=$base bash "$here/affected-filter.sh" <<<"$matrix" 2>/dev/null)
[ "$(jq -r 'map(.name) | join(",")' <<<"$kept")" = "changed" ] ||
  fail "the filter must drop targets unchanged from the base (got $(jq -c 'map(.name)' <<<"$kept"); $counts)"
grep -Fq "kept 1 of 3 uncached targets; 2 unchanged from the base" <<<"$counts" || fail "counts line: $counts"

# warm gate, on the detect matrix: the base is warming this run's seed right now.
export WARM_NOW=1796385600
rc=0
out=$(WARM_GATE=packages.seed \
  WARM_STATUS='{"state":"pending","description":"warming /nix/store/aaa-seed","target_url":"https://run/1","updated_at":"2026-12-04T11:30:00Z"}' \
  bash "$here/warm-gate.sh" <<<"$matrix" 2>&1) || rc=$?
[ "$rc" = 1 ] || fail "the warm gate must fail fast on the seed its base is warming (rc=$rc): $out"

# The field both consumers key on (checked last, so the behavior above reports first).
[ "$(jq -r 'map(.store_path) | all(type == "string" and startswith("/nix/store/"))' <<<"$matrix")" = true ] ||
  fail "every include entry must carry its out path as store_path (got $(jq -c 'map(.store_path)' <<<"$matrix"))"

# lever 2 (seven#1682): build jobs build detect's derivations, so the .drv rides the
# matrix. A stage that drops it silently sends every build job back to evaluating.
[ "$(jq -r 'map(.drv_path) | all(type == "string" and startswith("/nix/store/") and endswith(".drv"))' <<<"$matrix")" = true ] ||
  fail "every include entry must carry its derivation as drv_path (got $(jq -c 'map(.drv_path)' <<<"$matrix"))"
[ "$(jq -r '.[] | select(.name == "changed") | .drv_path' <<<"$matrix")" = "/nix/store/d3-changed.drv" ] ||
  fail "drv_path must be the entry's own derivation"
kept_drv=$(BASE_OUTS=$base bash "$here/affected-filter.sh" <<<"$matrix" 2>/dev/null)
[ "$(jq -r '.[0].drv_path' <<<"$kept_drv")" = "/nix/store/d3-changed.drv" ] ||
  fail "the affected filter must not drop drv_path"
# An evaluation without a drvPath (an old nix-eval-jobs) yields no drv_path key, not null.
none=$(jq -s -c --arg system x86_64-linux -f "$here/annotate.jq" <<<'{"attr":"checks.a","outputs":{"out":"/nix/store/q-a"},"cacheStatus":"notBuilt","meta":{}}' |
  jq -c -f "$include_jq")
[ "$(jq -r '.[0] | has("drv_path")' <<<"$none")" = false ] || fail "no drvPath must leave drv_path absent: $none"

echo "pipeline: all tests passed"
