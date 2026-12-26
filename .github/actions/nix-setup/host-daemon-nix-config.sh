#!/usr/bin/env bash
# The NIX_CONFIG a runner that builds through the host's Nix daemon writes to
# $GITHUB_ENV (nix-setup's "Detect host Nix daemon" step, host-daemon branch only).
#
# env   : NIX_CONFIG         any NIX_CONFIG already set (the pod's, an earlier step's)
#         HOST_DAEMON_CORES  the `cores` this client sends the daemon (input
#                            host-daemon-cores; a positive whole number)
# stdout: a GITHUB_ENV heredoc: the existing NIX_CONFIG first, unchanged, then
#         `extra-experimental-features = nix-command flakes` and `cores = N`, last,
#         so N wins over an earlier `cores` line
# exit  : 2 when HOST_DAEMON_CORES is not a positive whole number
#
# Why cores (seven#1992): every client sends its own `cores` on each connection, and
# the daemon assigns it with no trust check (Determinate Nix 3.25.0,
# src/libstore/daemon.cc:292-302). A client's default is 0, which the daemon turns
# into the cpu.max of ITS cgroup (derivation-builder.cc:775-777, getMaxCPU()): its
# whole CPUQuota. So every CI build got NIX_BUILD_CORES=48 on crabbe and 64 on goyle
# (measured from /proc/<pid>/environ, 2026-12-26). One mksquashfs or one test runner
# then took the daemon's whole quota.
#
# N is the daemon's per-build share, quota / max-jobs, never this pod's CPU limit:
# the builds run in the daemon's cgroup on the host, not here. Nothing here reads the
# pod's cgroup, so an 8-CPU pod cannot turn it into 8/6 = 1.
set -euo pipefail

cores="${HOST_DAEMON_CORES:-}"
case "$cores" in
'' | *[!0-9]* | 0 | 0*)
  echo "host-daemon-nix-config: host-daemon-cores must be a positive whole number, got '${cores}'" >&2
  exit 2
  ;;
esac

echo "NIX_CONFIG<<__NIX_CONFIG_EOF__"
if [ -n "${NIX_CONFIG:-}" ]; then printf '%s\n' "$NIX_CONFIG"; fi
echo "extra-experimental-features = nix-command flakes"
echo "cores = ${cores}"
echo "__NIX_CONFIG_EOF__"
