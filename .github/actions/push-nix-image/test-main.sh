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
    STUB_OUT_PATH="${STUB_OUT_PATH:-/nix/store/${hash}-image-apollo.json}" STUB_PRESENT="${STUB_PRESENT:-false}" \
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
grep -qx ".*build .#images.apollo -L --option always-allow-substitutes false" "$work/log" || fail "absent: build: $(log)"
[ "$(grep -c 'copyTo' "$work/log")" = 1 ] || fail "absent: one push: $(log)"
grep -q "copyTo --option always-allow-substitutes false -- docker://ghcr.io/org/repo/apollo:nix-${hash} --dest-authfile " "$work/log" ||
  fail "absent: push: $(log)"
grep -qx 'pushed=true' "$work/out" || fail "absent: output"

# The negative control for the credential: it never reaches an argv.
if grep -q 's3cret' "$work/log"; then fail "password on a command line"; fi

# Default (no content tag): today's behaviour, the given tags only, no eval or inspect.
run_main foo-image 'sha-1, main' || fail "legacy: $(cat "$work/stdout")"
if grep -qE '^eval|skopeo' "$work/log"; then fail "legacy: evaluated or inspected: $(log)"; fi
grep -qx "build .#packages.x86_64-linux.foo-image -L" "$work/log" || fail "legacy: build: $(log)"
grep -q "docker://ghcr.io/org/repo/foo:sha-1 " "$work/log" || fail "legacy: sha tag: $(log)"
grep -q "docker://ghcr.io/org/repo/foo:main " "$work/log" || fail "legacy: main tag: $(log)"

# Refusals.
if run_main foo-image ''; then fail "legacy without tags accepted"; fi
if STUB_OUT_PATH=/tmp/not-a-store-path run_main apollo '' .#images.apollo true apollo; then
  fail "non-store out path accepted"
fi
if run_main apollo '' .#images.apollo yes apollo; then fail "content-tag=yes accepted"; fi

echo "ok"
