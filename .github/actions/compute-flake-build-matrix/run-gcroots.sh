#!/usr/bin/env bash
# Where detect roots the run's derivations (seven#1682, ADR 079 Decision 4).
#
# env   : NIX_REMOTE        `daemon`: a warm-store runner, whose daemon is the host's
#         CI_GCROOTS_BASE   host-visible root directory (default /nix/var/ci-gcroots),
#                           the same path in the pod and on the host (zeus#6712)
#         GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT
# stdout: the directory to pass to nix-eval-jobs --gc-roots-dir, or nothing on an
#         own store (build jobs then find the .drv missing and evaluate)
# exit  : 1 on a daemon store with no writable host-visible base. Refuses rather than
#         evaluate unrooted, which is garden#3925 ("dobby-0.1.0.drv is not a valid
#         store path": the host GC deleted a .drv the evaluation had written); the
#         same rule as sector7#577's push roots.
#
# Unlike #577's push roots, never CI_GCROOTS_JOB_DIR: that directory is one job's and
# is removed when the job ends, so detect's roots would vanish before any build job
# starts. The run's roots live in the base, keyed by run and attempt, until the gate
# job drops them (nix.yml) or the one-day age prune and tmpfiles rule do.
set -euo pipefail

if [ "${NIX_REMOTE:-}" != daemon ]; then
  exit 0
fi
base="${CI_GCROOTS_BASE:-/nix/var/ci-gcroots}"
if ! { [ -d "$base" ] && [ -w "$base" ]; }; then
  echo "run-gcroots: NIX_REMOTE=daemon but $base is missing or not writable: the host GC can delete a derivation mid-evaluation (garden#3925); refusing to evaluate unrooted." >&2
  exit 1
fi
if [ -z "${GITHUB_RUN_ID:-}" ]; then
  echo "run-gcroots: GITHUB_RUN_ID is unset; a run-keyed root directory cannot be named" >&2
  exit 1
fi
dir="$base/run-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT:-1}"
mkdir -p "$dir"
printf '%s\n' "$dir"
