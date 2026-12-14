#!/usr/bin/env bash
# node-modules.sh against a fake `nix` (no Nix, no network): the pnpm default
# runs the same install as before, and node_modules: nix links or fails, never
# falling back to an install.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/node-modules.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Absolute shebangs: the Nix build sandbox has no /usr/bin/env.
bash_bin="$(command -v bash)"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# Fake nix: `nix develop .#ci-pulumi --command CMD...` logs CMD and runs it
# with PATH limited to $tmp/shell-bin (the fake devshell) plus coreutils.
mkdir -p "$tmp/bin" "$tmp/shell-bin"
cat >"$tmp/bin/nix" <<FAKE
#!$bash_bin
set -euo pipefail
[[ "\$1 \$2 \$3" == "develop .#ci-pulumi --command" ]] || { echo "unexpected nix args: \$*" >&2; exit 90; }
shift 3
echo "\$*" >>"$tmp/nix.log"
PATH="$tmp/shell-bin:$(dirname "$(command -v bash)"):$(dirname "$(command -v cat)")" exec "\$@"
FAKE
chmod +x "$tmp/bin/nix"
for t in pnpm npm; do
  printf '#!%s\necho "%s $*" >>"%s/ran.log"\n' "$bash_bin" "$t" "$tmp" >"$tmp/shell-bin/$t"
  chmod +x "$tmp/shell-bin/$t"
done

run() { # NODE_MODULES NODEJS_PACKAGE_MANAGER -> exit code; output in $tmp/out
  : >"$tmp/ran.log"
  : >"$tmp/nix.log"
  set +e
  PATH="$tmp/bin:$PATH" NODE_MODULES="$1" NODEJS_PACKAGE_MANAGER="$2" bash "$script" >"$tmp/out" 2>&1
  local rc=$?
  set -e
  return $rc
}

# 1. Default (pnpm): the same install as before this script existed.
run pnpm pnpm || fail "pnpm/pnpm exited non-zero: $(cat "$tmp/out")"
grep -qx 'pnpm install --frozen-lockfile' "$tmp/ran.log" || fail "pnpm/pnpm did not run pnpm install --frozen-lockfile"
run pnpm npm || fail "pnpm/npm exited non-zero"
grep -qx 'npm ci' "$tmp/ran.log" || fail "pnpm/npm did not run npm ci"
run pnpm none || fail "pnpm/none exited non-zero"
[[ ! -s "$tmp/nix.log" ]] || fail "pnpm/none entered the devshell"

# 2. nix, shell without ci-node-modules-link: fails, and installs nothing.
if run nix pnpm; then fail "nix mode passed without ci-node-modules-link"; fi
grep -q 'ci-node-modules-link missing' "$tmp/out" || fail "nix mode without the command did not say why: $(cat "$tmp/out")"
[[ ! -s "$tmp/ran.log" ]] || fail "nix mode fell back to an install: $(cat "$tmp/ran.log")"

# 3. nix, the command refuses (e.g. lockfile mismatch): its failure is the job's.
printf '#!%s\necho "lockfile differs" >&2\nexit 3\n' "$bash_bin" >"$tmp/shell-bin/ci-node-modules-link"
chmod +x "$tmp/shell-bin/ci-node-modules-link"
if run nix pnpm; then fail "nix mode passed when ci-node-modules-link refused"; fi
grep -q 'lockfile differs' "$tmp/out" || fail "the refusal's message was lost"
[[ ! -s "$tmp/ran.log" ]] || fail "nix mode fell back to an install after a refusal"

# 4. nix, the command succeeds: linked, no install.
printf '#!%s\necho "linked" >>"%s/ran.log"\n' "$bash_bin" "$tmp" >"$tmp/shell-bin/ci-node-modules-link"
run nix pnpm || fail "nix mode failed with a working ci-node-modules-link: $(cat "$tmp/out")"
[[ "$(cat "$tmp/ran.log")" == linked ]] || fail "nix mode ran something besides the link: $(cat "$tmp/ran.log")"

# 5. Refusals of bad inputs.
if run nix npm; then fail "node_modules: nix accepted nodejs_package_manager npm"; fi
if run copy pnpm; then fail "an unknown node_modules value was accepted"; fi
if run pnpm yarn; then fail "an unknown nodejs_package_manager was accepted"; fi

echo "node-modules.sh: all tests passed"
