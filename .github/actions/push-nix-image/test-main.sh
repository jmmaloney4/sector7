#!/usr/bin/env bash
# Tests for main.sh against a stub `nix` that records its arguments. Needs bash and coreutils.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

mkdir "$work/bin"
# An absolute shebang: the Nix build sandbox has no /usr/bin/env.
printf '#!%s\n' "$(command -v bash)" >"$work/bin/nix"
cat >>"$work/bin/nix" <<'EOF'
printf '%s\n' "$*" >>"$STUB_LOG"
case "$1 $2" in
"eval --raw") printf '%s' "$STUB_OUT_PATH" ;;
"run .#"* | "run "*copyTo*)
  # The host GC runs between realise and push (sector7#576): it deletes every store
  # path not held by a root. Rooted means: the out-link still exists, and a root
  # must sit in STUB_GCROOT_BASE when one is demanded.
  [ -z "${STUB_GC_BETWEEN:-}" ] && exit 0
  n=0
  for l in "$STUB_GC_BETWEEN"/*/image "$STUB_GC_BETWEEN"/*/copyTo; do [ -L "$l" ] && n=$((n + 1)); done
  [ "$n" = 2 ] || { echo "readlink /nix/store/unrooted: no such file or directory" >&2; exit 1; }
  ;;
build*)
  # Like nix: --out-link PATH makes PATH a symlink, the GC root.
  for a in "$@"; do
    [ "${prev:-}" = --out-link ] && ln -s "/nix/store/${a##*/}" "$a"
    prev="$a"
  done
  ;;
"run nixpkgs#skopeo")
  [ "$STUB_PRESENT" = true ] && exit 0
  echo 'level=fatal msg="denied"' >&2
  exit 1
  ;;
esac
exit 0
EOF
chmod +x "$work/bin/nix"

hash=0123456789abcdfghijklmnpqrsvwxyz
run_main() {
  : >"$work/log"
  : >"$work/out"
  env -i PATH="$work/bin:$PATH" HOME="$work" TMPDIR="$work" STUB_LOG="$work/log" GITHUB_OUTPUT="$work/out" \
    STUB_OUT_PATH="${STUB_OUT_PATH:-/nix/store/${hash}-image-apollo.json}" STUB_PRESENT="${STUB_PRESENT:-false}" STUB_GC_BETWEEN="${STUB_GC_BETWEEN:-}" \
    CI_GCROOTS_JOB_DIR="${CI_GCROOTS_JOB_DIR:-}" CI_GCROOTS_BASE="${CI_GCROOTS_BASE:-}" NIX_REMOTE="${NIX_REMOTE:-}" \
    INPUT_PACKAGE_NAME="$1" INPUT_REGISTRY=ghcr.io INPUT_NAMESPACE=org/repo INPUT_SYSTEM=x86_64-linux \
    INPUT_REGISTRY_USERNAME=bot INPUT_REGISTRY_PASSWORD=s3cret INPUT_TAGS="$2" \
    INPUT_FLAKE_ATTR="${3:-}" INPUT_CONTENT_TAG="${4:-}" INPUT_IMAGE_NAME="${5:-}" \
    bash "$here/main.sh" >"$work/stdout" 2>&1
}
log() { cat "$work/log"; }

# Content tag, already present: one eval, one inspect, nothing built or pushed.
STUB_PRESENT=true run_main apollo '' .#images.apollo true apollo || fail "present: $(cat "$work/stdout")"
grep -qx "eval --raw .#images.apollo.outPath" "$work/log" || fail "present: no eval: $(log)"
grep -q "docker://ghcr.io/org/repo/apollo:nix-${hash}" "$work/log" || fail "present: wrong ref: $(log)"
if grep -q '^build' "$work/log"; then fail "present: built anyway"; fi
if grep -q 'copyTo' "$work/log"; then fail "present: pushed anyway"; fi
grep -qx 'pushed=false' "$work/out" || fail "present: output"

# Content tag, absent: builds here (no substituted layer JSONs) and pushes only the content tag.
run_main apollo '' .#images.apollo true apollo || fail "absent: $(cat "$work/stdout")"
grep -qx ".*build .#images.apollo -L --out-link .*/image --option always-allow-substitutes false" "$work/log" || fail "absent: build: $(log)"
[ "$(grep -c '^run .*copyTo' "$work/log")" = 1 ] || fail "absent: one push: $(log)"
grep -q "copyTo --option always-allow-substitutes false -- docker://ghcr.io/org/repo/apollo:nix-${hash} --dest-authfile " "$work/log" ||
  fail "absent: push: $(log)"
grep -qx 'pushed=true' "$work/out" || fail "absent: output"

# The negative control for the credential: it never reaches an argv.
if grep -q 's3cret' "$work/log"; then fail "password on a command line"; fi

# Default (no content tag): today's behavior, the given tags only, no eval or inspect.
run_main foo-image 'sha-1, main' || fail "legacy: $(cat "$work/stdout")"
if grep -qE '^eval|skopeo' "$work/log"; then fail "legacy: evaluated or inspected: $(log)"; fi
grep -q "^build .#packages.x86_64-linux.foo-image -L --out-link .*/image" "$work/log" || fail "legacy: build: $(log)"
grep -q "docker://ghcr.io/org/repo/foo:sha-1 " "$work/log" || fail "legacy: sha tag: $(log)"
grep -q "docker://ghcr.io/org/repo/foo:main " "$work/log" || fail "legacy: main tag: $(log)"

# sector7#576, the regression scenario: the host GC runs between realise and push and
# deletes every path no root holds. The stub's `run copyTo` is that moment: it fails
# unless the image and the copyTo script are both held by an out-link in the job's
# host-visible root directory.
mkdir "$work/roots"
CI_GCROOTS_JOB_DIR="$work/roots" STUB_GC_BETWEEN="$work/roots" run_main foo-image 'sha-1' ||
  fail "gc between realise and push: $(cat "$work/stdout")"
[ -z "$(ls -A "$work/roots")" ] || fail "root dir not dropped after the push: $(ls "$work/roots")"
# Negative control: the instrument can fail. Roots that are not where the GC looks
# (here: none in the watched directory) read as unrooted, and the push fails.
if STUB_GC_BETWEEN="$work/roots" run_main foo-image 'sha-1'; then fail "gc check passed with no root in the watched dir"; fi
grep -q 'unrooted' "$work/stdout" || fail "negative control failed for the wrong reason: $(cat "$work/stdout")"
# Warm-store runner without the job dir: root in seven's ci-gcroots base.
mkdir "$work/base"
NIX_REMOTE=daemon CI_GCROOTS_BASE="$work/base" STUB_GC_BETWEEN="$work/base" run_main foo-image 'sha-1' ||
  fail "daemon store, base dir: $(cat "$work/stdout")"
# A daemon store with nowhere host-visible to root: refuse rather than push unrooted.
if NIX_REMOTE=daemon CI_GCROOTS_BASE="$work/missing" run_main foo-image 'sha-1'; then fail "unrooted push on a daemon store accepted"; fi
if grep -q '^build' "$work/log"; then fail "built before refusing: $(log)"; fi

# Refusals.
if run_main foo-image ''; then fail "legacy without tags accepted"; fi
if STUB_OUT_PATH=/tmp/not-a-store-path run_main apollo '' .#images.apollo true apollo; then
  fail "non-store out path accepted"
fi
if run_main apollo '' .#images.apollo yes apollo; then fail "content-tag=yes accepted"; fi

echo "ok"
