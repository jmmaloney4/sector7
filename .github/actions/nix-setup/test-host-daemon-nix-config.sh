#!/usr/bin/env bash
# Tests for host-daemon-nix-config.sh and its use in nix-setup (seven#1992).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
cfg="${here}/host-daemon-nix-config.sh"
action="${here}/action.yml"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

body() { # the NIX_CONFIG value from the heredoc on stdin
  sed -n '/^NIX_CONFIG<<__NIX_CONFIG_EOF__$/,/^__NIX_CONFIG_EOF__$/p' | sed '1d;$d'
}

# The default the action passes, with no NIX_CONFIG before it.
out="$(env -u NIX_CONFIG HOST_DAEMON_CORES=8 bash "$cfg")"
[ "$(printf '%s\n' "$out" | body)" = "extra-experimental-features = nix-command flakes
cores = 8" ] || fail "default: got: $out"

# An existing NIX_CONFIG is kept, first and unchanged; cores comes last, so it wins.
out="$(NIX_CONFIG=$'substituters = https://a\ncores = 0' HOST_DAEMON_CORES=8 bash "$cfg" | body)"
[ "$out" = "substituters = https://a
cores = 0
extra-experimental-features = nix-command flakes
cores = 8" ] || fail "existing NIX_CONFIG: got: $out"
[ "$(printf '%s\n' "$out" | grep '^cores = ' | tail -n1)" = "cores = 8" ] || fail "the last cores line is not ours"

# NEGATIVE CONTROL: the pod's CPU limit does not change the value. Nothing in the
# script reads a cgroup, nproc or the pod's CPUs; a pod limited to 8 CPUs (or 1)
# still sends the daemon's per-build share.
grep -v '^[[:space:]]*#' "$cfg" | grep -qE 'cpu\.max|nproc|/sys/fs/cgroup|getconf' && fail "the script reads the pod's CPUs"
for fake in 1 8 88; do
  o="$(env -u NIX_CONFIG HOST_DAEMON_CORES=8 NPROC="$fake" CPU_LIMIT="$fake" bash "$cfg" | body | tail -n1)"
  [ "$o" = "cores = 8" ] || fail "a pod of $fake CPUs changed the value: $o"
done

# Refusals: anything but a positive whole number.
for bad in "" 0 08 -1 8.5 abc "8 "; do
  if HOST_DAEMON_CORES="$bad" bash "$cfg" >/dev/null 2>&1; then fail "accepted host-daemon-cores='$bad'"; fi
done

# In the action: only the host-daemon branch writes it (a runner with its own store
# is left as it is), and the input reaches it with its default.
detect="$(sed -n '/- name: Detect host Nix daemon/,/^    - /p' "$action")"
branch="$(printf '%s\n' "$detect" | sed -n '/if \[ -S \/nix\/var\/nix\/daemon-socket\/socket \]; then/,/^        else$/p')"
printf '%s\n' "$branch" | grep -q 'host-daemon-nix-config.sh" >> "$GITHUB_ENV"' || fail "the host-daemon branch does not write host-daemon-nix-config.sh's output"
[ "$(printf '%s\n' "$detect" | grep -c '/host-daemon-nix-config.sh" >> ')" = 1 ] || fail "host-daemon-nix-config.sh is called outside the host-daemon branch"
printf '%s\n' "$detect" | grep -q 'HOST_DAEMON_CORES: ${{ inputs.host-daemon-cores }}' || fail "the step does not pass inputs.host-daemon-cores"
sed -n '/^  host-daemon-cores:$/,/^  [a-z]/p' "$action" | grep -q "default: '8'" || fail "host-daemon-cores has no default of 8"

echo "host-daemon-nix-config: all tests passed"
