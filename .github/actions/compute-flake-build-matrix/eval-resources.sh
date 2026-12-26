#!/usr/bin/env bash
# eval-resources.sh: decide how many nix-eval-jobs workers to run and how much memory each may use.
#
# Interface (what a caller needs to know, nothing else):
#   input  INPUT_EVAL_WORKERS          positive integer, or empty for "derive it"
#   input  INPUT_EVAL_MAX_MEMORY_MIB   positive integer MiB per worker, or empty for "derive it"
#   env    EVAL_CGROUP_MEMORY_MAX_FILE override of /sys/fs/cgroup/memory.max (tests)
#   env    EVAL_CPU_COUNT              override of nproc (tests)
#   stdout "<workers> <max-memory-mib>": two positive integers, always.
#   exit   nonzero, with a message on stderr, for an input that is set but not a positive integer.
#
# Why this exists. nix-eval-jobs v2.36 treats --max-memory-size as a HARD budget: a worker over
# it is killed and its attribute retried alone on a fresh worker, so the work is thrown away.
# The budget must therefore fit the pod, and (workers x budget) plus a reserve for the runner
# agent, nix and nix-eval-jobs itself must fit the cgroup limit. With no readable limit
# ("max", missing file, not a number) the answer is the historical 1 worker x 3072 MiB, which a
# 5Gi pod also gets from the formula: the old behaviour is the floor, not a special case.
set -euo pipefail

FALLBACK_MEMORY_MIB=3072 # per worker; also the unit the formula divides the usable memory by
RESERVE_MIB=2048         # runner agent + nix + the nix-eval-jobs parent
MAX_AUTO_WORKERS=2       # see the evidence note; raise only with a measurement

positive_int() { # name value
  [[ $2 =~ ^[1-9][0-9]*$ ]] || {
    echo "eval-resources: $1 must be a positive integer, got '$2'" >&2
    exit 1
  }
}

workers_in="${INPUT_EVAL_WORKERS:-}"
memory_in="${INPUT_EVAL_MAX_MEMORY_MIB:-}"
[ -z "$workers_in" ] || positive_int eval-workers "$workers_in"
[ -z "$memory_in" ] || positive_int eval-max-memory-mib "$memory_in"

limit_mib=""
limit_file="${EVAL_CGROUP_MEMORY_MAX_FILE:-/sys/fs/cgroup/memory.max}"
if [ -r "$limit_file" ]; then
  raw="$(<"$limit_file")"
  # "max" is no limit; a number of 16+ digits is an unset limit written as a big integer.
  if [[ $raw =~ ^[0-9]+$ ]] && [ "${#raw}" -le 15 ]; then limit_mib=$((raw / 1048576)); fi
fi

# nproc reports the host's CPUs inside a CPU-limited pod (88 on crabbe under an 8 CPU limit),
# so the CFS quota is the real count when there is one.
cpus="${EVAL_CPU_COUNT:-}"
if [ -z "$cpus" ]; then
  cpus="$(nproc 2>/dev/null || echo 1)"
  if [ -r /sys/fs/cgroup/cpu.max ]; then
    read -r quota period </sys/fs/cgroup/cpu.max || true
    if [[ ${quota:-max} =~ ^[0-9]+$ && ${period:-} =~ ^[1-9][0-9]*$ ]]; then
      cpus=$(((quota + period - 1) / period))
    fi
  fi
fi

# Workers: the pinned input, else derived from the limit (1 with no readable limit).
workers=1
usable=""
if [ -n "$limit_mib" ]; then
  usable=$((limit_mib - RESERVE_MIB))
  fit=$((usable / FALLBACK_MEMORY_MIB))
  [ "$fit" -ge 1 ] || fit=1
  workers=$fit
  [ "$workers" -le "$MAX_AUTO_WORKERS" ] || workers=$MAX_AUTO_WORKERS
  [ "$workers" -le "$cpus" ] || workers=$cpus
  [ "$workers" -ge 1 ] || workers=1
fi
[ -z "$workers_in" ] || workers=$workers_in

# Budget: the pinned input, else what is usable split across the FINAL worker count (a pinned
# worker count changes the split); never below the old 3072.
memory=$FALLBACK_MEMORY_MIB
if [ -n "$usable" ]; then
  memory=$((usable / workers))
  [ "$memory" -ge "$FALLBACK_MEMORY_MIB" ] || memory=$FALLBACK_MEMORY_MIB
fi
[ -z "$memory_in" ] || memory=$memory_in

echo "$workers $memory"
