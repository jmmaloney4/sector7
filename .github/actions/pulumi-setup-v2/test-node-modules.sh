#!/usr/bin/env bash
# node-modules.sh against a fake `nix` (no Nix, no network): node_modules: nix
# (the default) links or fails, never falling back to an install; pnpm runs the
# install; package manager none does nothing in either mode.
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
  # NODE_MODULES "-" leaves it unset (the script's own default).
  : >"$tmp/ran.log"
  : >"$tmp/nix.log"
  set +e
  if [[ $1 == - ]]; then
    PATH="$tmp/bin:$PATH" NODEJS_PACKAGE_MANAGER="$2" env -u NODE_MODULES bash "$script" >"$tmp/out" 2>&1
  else
    PATH="$tmp/bin:$PATH" NODE_MODULES="$1" NODEJS_PACKAGE_MANAGER="$2" bash "$script" >"$tmp/out" 2>&1
  fi
  local rc=$?
  set -e
  return $rc
}

# 0. The default is nix: unset NODE_MODULES with pnpm is nix mode (here the
#    shell has no ci-node-modules-link yet, so it fails without installing).
if run - pnpm; then fail "default mode passed without ci-node-modules-link (is the default still pnpm?)"; fi
grep -q 'ci-node-modules-link missing' "$tmp/out" || fail "default mode is not nix: $(cat "$tmp/out")"
[[ ! -s "$tmp/ran.log" ]] || fail "default mode installed: $(cat "$tmp/ran.log")"
# ...and the workflow input default agrees with the script's. The flake check
# passes the workflow in PULUMI_WORKFLOW (its sandbox copies only this dir).
wf="${PULUMI_WORKFLOW:-$here/../../workflows/pulumi.yml}"
[[ -f $wf ]] || fail "pulumi.yml not found at $wf (set PULUMI_WORKFLOW)"
# Slice exactly the node_modules input block (up to the next input key), so
# re-wrapping its description cannot move `default:` out of view.
awk '/^      node_modules:$/ { on = 1; next } on && /^      [^ ]/ { exit } on' "$wf" |
  grep -qx '        default: nix' || fail "pulumi.yml's node_modules default is not nix"

# 1. pnpm (the opt-out): the same install as before this script existed.
run pnpm pnpm || fail "pnpm/pnpm exited non-zero: $(cat "$tmp/out")"
grep -qx 'pnpm install --frozen-lockfile' "$tmp/ran.log" || fail "pnpm/pnpm did not run pnpm install --frozen-lockfile"
run pnpm npm || fail "pnpm/npm exited non-zero"
grep -qx 'npm ci' "$tmp/ran.log" || fail "pnpm/npm did not run npm ci"
run pnpm none || fail "pnpm/none exited non-zero"
[[ ! -s "$tmp/nix.log" ]] || fail "pnpm/none entered the devshell"
# none does nothing in nix mode either (default included): no Node.js project.
run nix none || fail "nix/none exited non-zero: $(cat "$tmp/out")"
[[ ! -s "$tmp/nix.log" ]] || fail "nix/none entered the devshell"
run - none || fail "default/none exited non-zero: $(cat "$tmp/out")"
[[ ! -s "$tmp/nix.log" ]] || fail "default/none entered the devshell"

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
grep -q 'node_modules: pnpm' "$tmp/out" || fail "the nix/npm refusal does not name the fix: $(cat "$tmp/out")"
if run - npm; then fail "the default (nix) accepted nodejs_package_manager npm"; fi
if run nix yarn; then fail "an unknown nodejs_package_manager was accepted in nix mode"; fi
if run copy pnpm; then fail "an unknown node_modules value was accepted"; fi
if run pnpm yarn; then fail "an unknown nodejs_package_manager was accepted"; fi

echo "node-modules.sh: all tests passed"
