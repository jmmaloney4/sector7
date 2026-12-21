#!/usr/bin/env bash
# Realize flake outputs and push them to an Attic cache, within a deadline.
#
# Contract (what a caller relies on):
# - A realize failure fails the step: the outputs do not exist.
# - A push failure never fails the step (zeus#6712): the build already
#   succeeded, and a later job re-pushes the path. It is reported as a warning
#   whose title names the class, and as the step output `outcome`:
#     pushed     every output was pushed (or attic already had it)
#     timed-out  the deadline passed before every output was pushed
#     failed     an output failed twice before the deadline
#     skipped    no token (a fork PR) or no outputs; nothing was attempted
# - The push ends within INPUT_DEADLINE_SECONDS of the realize finishing, plus
#   up to 10 s to stop the client: a stalled upload cannot hold the runner
#   until someone cancels the run (zeus#7196).
# - On a runner that shares the host's Nix store (NIX_REMOTE=daemon with the
#   host-visible /nix/var/ci-gcroots), one output is pushed by one job at a
#   time on that host. A second job waits for the lock, then attic finds the
#   path present and skips it: concurrent uploads of one NAR are each chunked
#   and compressed in full by atticd, which is what saturated it (zeus#7196).
#   Scope: the lock is per requested output, between invocations of this
#   action. A closure path shared by two different outputs can still upload
#   twice, and the host's own pusher (seven ADR 059 Amendment 3, which
#   uploads everything the host daemon builds) does not take the lock yet
#   (room-of-requirement/seven#1292).
set -euo pipefail

flake_attr="${INPUT_FLAKE_ATTR}"
attic_endpoint="${INPUT_ATTIC_ENDPOINT}"
attic_cache_name="${INPUT_ATTIC_CACHE_NAME}"
attic_token="${INPUT_ATTIC_TOKEN}"
server_name="${INPUT_SERVER_NAME:-ci}"
deadline_seconds="${INPUT_DEADLINE_SECONDS:-1200}"
retry_delay="${ATTIC_PUSH_RETRY_DELAY:-15}"

set_outcome() {
  echo "outcome=$1" >>"${GITHUB_OUTPUT:-/dev/null}"
}

# Leading zeros are refused too: bash arithmetic would read them as octal.
case "$deadline_seconds" in
'' | *[!0-9]* | 0*)
  echo "::error title=Invalid deadline-seconds::push-attic-cache deadline-seconds must be a positive integer without leading zeros (got '${deadline_seconds}')."
  exit 1
  ;;
esac

if [ -z "$attic_token" ]; then
  echo "Attic token is empty (likely a fork PR). Skipping Attic cache push."
  set_outcome skipped
  exit 0
fi

# Where per-path push locks live: a directory every runner pod on this host
# sees as the same inode (seven ci-warm-store's /nix/var/ci-gcroots, 1777).
# Only meaningful when the store is shared; a runner with its own store is
# the only pusher of its paths. ATTIC_PUSH_LOCK_DIR overrides (tests; empty
# disables).
if [ -n "${ATTIC_PUSH_LOCK_DIR+set}" ]; then
  lock_dir="$ATTIC_PUSH_LOCK_DIR"
elif [ "${NIX_REMOTE:-}" = daemon ] && [ -d /nix/var/ci-gcroots ] && [ -w /nix/var/ci-gcroots ]; then
  lock_dir=/nix/var/ci-gcroots
else
  lock_dir=""
fi
if [ -n "$lock_dir" ] && ! command -v flock >/dev/null 2>&1; then
  echo "::notice title=Attic push unlocked::flock is not on PATH; concurrent jobs on this host may upload the same path at once."
  lock_dir=""
fi
if ! command -v timeout >/dev/null 2>&1; then
  echo "::error title=No timeout(1)::push-attic-cache needs coreutils timeout to bound the push (zeus#7196)."
  exit 1
fi

xdg_config_home_tmp="$(mktemp -d -t attic-config-XXXXXX)"
export XDG_CONFIG_HOME="$xdg_config_home_tmp"
trap 'rm -rf "$xdg_config_home_tmp"' EXIT

if [ -d "$HOME/.config/nix" ]; then
  mkdir -p "$XDG_CONFIG_HOME"
  cp -R "$HOME/.config/nix" "$XDG_CONFIG_HOME/"
fi

# One attribute, or several separated by whitespace (a batch entry's successes):
# one `nix build` realizes them all from a single evaluation.
read -r -d '' -a attrs <<<"$flake_attr" || true
if [ "${#attrs[@]}" -eq 0 ]; then
  echo "No flake output to push."
  set_outcome skipped
  exit 0
fi

# The patched client (bounded NAR channel, room-of-requirement/seven#378): stock
# attic buffers a whole large path in memory when the upload lags, and this push
# can carry a multi-GiB seed. resolve-attic-client.sh fails rather than fall back,
# unless ATTIC_CLIENT_ALLOW_STOCK=1. ATTIC_PUSH_BIN overrides (tests).
attic_bin="${ATTIC_PUSH_BIN:-$(bash "$(dirname "${BASH_SOURCE[0]}")/../nix-setup/resolve-attic-client.sh")}"

"$attic_bin" login "$server_name" "$attic_endpoint" "$attic_token"

echo "Realizing flake output(s) for Attic push: ${attrs[*]}"
# zeus#6712: on a warm-store runner, root the outputs where the host daemon can
# see them (nix-build-attr-v2 sets CI_GCROOTS_JOB_DIR), so its GC cannot delete a
# path while attic reads it.
link_args=(--no-link)
if [ -n "${CI_GCROOTS_JOB_DIR:-}" ] && [ -d "$CI_GCROOTS_JOB_DIR" ]; then
  link_args=(--out-link "$CI_GCROOTS_JOB_DIR/push")
fi
# Realizing the outputs is not a cache write: if it fails, fail the step.
out_paths="$(nix build "${attrs[@]}" "${link_args[@]}" --print-out-paths -L)"
read -r -d '' -a paths <<<"$out_paths" || true

deadline=$((SECONDS + deadline_seconds))

# push_path PATH: push one output (and its closure) under the host lock.
# Returns 0 pushed, 124 out of time (waiting for the lock or uploading), any
# other status a failed upload.
push_path() {
  local path="$1" name="${1##*/}" remaining lock_fd="" waited_from rc=0
  remaining=$((deadline - SECONDS))
  [ "$remaining" -gt 0 ] || return 124
  if [ -n "$lock_dir" ]; then
    local lock="$lock_dir/.attic-push-${name%%-*}.lock"
    # Open for append (creates it); fall back to read-only, which flock also
    # accepts, if another uid created it in the sticky dir.
    { exec {lock_fd}>>"$lock"; } 2>/dev/null || { exec {lock_fd}<"$lock"; } 2>/dev/null || lock_fd=""
    if [ -n "$lock_fd" ]; then
      if ! flock -n "$lock_fd"; then
        waited_from=$SECONDS
        echo "Another job on this host is pushing $name; waiting for it (up to ${remaining}s)."
        flock -E 75 -w "$remaining" "$lock_fd" || rc=$?
        if [ "$rc" -ne 0 ]; then
          exec {lock_fd}>&-
          [ "$rc" -eq 75 ] && return 124
          return "$rc"
        fi
        echo "Waited $((SECONDS - waited_from))s for $name; pushing what attic still lacks."
      fi
    else
      echo "::notice title=Attic push unlocked::could not open $lock; pushing $name without the host lock."
    fi
  fi
  remaining=$((deadline - SECONDS))
  if [ "$remaining" -le 0 ]; then
    rc=124
  else
    # Cap upload jobs at 1. attic defaults to 5 parallel uploads and atticd has
    # no server-side concurrency limit, which OOMs the cache (room-of-requirement/seven#81).
    timeout --kill-after=10 "$remaining" "$attic_bin" push -j 1 "$server_name:$attic_cache_name" "$path" || rc=$?
    # timeout(1): 124 when it sent TERM, 137 when it had to KILL. A 137 before
    # the deadline is the client killed by something else (an OOM kill,
    # room-of-requirement/seven#378): a failure, which gets the retry.
    if [ "$rc" -eq 137 ] && [ "$SECONDS" -ge "$deadline" ]; then rc=124; fi
  fi
  if [ -n "$lock_fd" ]; then exec {lock_fd}>&-; fi
  return "$rc"
}

timed_out=()
failed=()
for i in "${!paths[@]}"; do
  path="${paths[$i]}"
  rc=0
  push_path "$path" || rc=$?
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ]; then
    if [ $((deadline - SECONDS)) -le "$retry_delay" ]; then
      # No time left for the retry: the deadline, not a second failure, is
      # what leaves this output unpushed, so `failed` always means twice.
      echo "Attic push of ${path##*/} failed (rc $rc) with no time left to retry."
      rc=124
    else
      # A cache write is not the check: retry the upload once, then warn and
      # leave the job's result to the build step (zeus#6712).
      echo "Attic push of ${path##*/} failed (rc $rc); retrying once in ${retry_delay}s."
      sleep "$retry_delay"
      rc=0
      push_path "$path" || rc=$?
    fi
  fi
  if [ "$rc" -eq 124 ]; then
    # Out of time: this output and every one after it stay unpushed.
    timed_out=("${paths[@]:i}")
    break
  elif [ "$rc" -ne 0 ]; then
    failed+=("$path")
  fi
done

if [ "${#timed_out[@]}" -gt 0 ]; then
  failed_note=""
  if [ "${#failed[@]}" -gt 0 ]; then
    failed_note=" Before that, ${#failed[@]} output(s) failed twice (first: ${failed[0]##*/})."
  fi
  echo "::warning title=Attic push timed out::${#timed_out[@]} of ${#paths[@]} output(s) of ${attrs[*]} were not pushed to $attic_cache_name within ${deadline_seconds}s (first: ${timed_out[0]##*/}); the cache is not warmed for them.${failed_note} The build step's result stands (zeus#7196)."
  set_outcome timed-out
elif [ "${#failed[@]}" -gt 0 ]; then
  echo "::warning title=Attic push failed::${#failed[@]} of ${#paths[@]} output(s) of ${attrs[*]} failed to push to $attic_cache_name twice (first: ${failed[0]##*/}); the cache is not warmed for them. The build step's result stands (zeus#6712)."
  set_outcome failed
else
  set_outcome pushed
fi
