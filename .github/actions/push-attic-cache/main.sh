#!/usr/bin/env bash
set -euo pipefail

flake_attr="${INPUT_FLAKE_ATTR}"
attic_endpoint="${INPUT_ATTIC_ENDPOINT}"
attic_cache_name="${INPUT_ATTIC_CACHE_NAME}"
attic_token="${INPUT_ATTIC_TOKEN}"
server_name="${INPUT_SERVER_NAME:-ci}"

if [ -z "$attic_token" ]; then
  echo "Attic token is empty (likely a fork PR). Skipping Attic cache push."
  exit 0
fi

xdg_config_home_tmp="$(mktemp -d -t attic-config-XXXXXX)"
export XDG_CONFIG_HOME="$xdg_config_home_tmp"
trap 'rm -rf "$xdg_config_home_tmp"' EXIT

if [ -d "$HOME/.config/nix" ]; then
  mkdir -p "$XDG_CONFIG_HOME"
  cp -R "$HOME/.config/nix" "$XDG_CONFIG_HOME/"
fi

# The patched client (bounded NAR channel, room-of-requirement/seven#378): stock
# attic buffers a whole large path in memory when the upload lags, and this push
# can carry a multi-GiB seed. resolve-attic-client.sh fails rather than fall back,
# unless ATTIC_CLIENT_ALLOW_STOCK=1.
attic_bin="$(bash "$(dirname "${BASH_SOURCE[0]}")/../nix-setup/resolve-attic-client.sh")"

run_attic() {
  "$attic_bin" "$@"
}

run_attic login "$server_name" "$attic_endpoint" "$attic_token"

# One attribute, or several separated by whitespace (a batch entry's successes):
# one `nix build` realizes them all from a single evaluation.
read -r -d '' -a attrs <<<"$flake_attr" || true
if [ "${#attrs[@]}" -eq 0 ]; then
  echo "No flake output to push."
  exit 0
fi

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
# Cap upload jobs at 1. attic defaults to 5 parallel uploads and atticd has
# no server-side concurrency limit, which OOMs the cache (room-of-requirement/seven#81).
push_once() {
  printf '%s\n' "$out_paths" | run_attic push -j 1 --stdin "$server_name:$attic_cache_name"
}
# A cache write is not the check: retry the upload once, then warn and leave the
# job's result to the build step; the next job that needs the paths builds or
# substitutes them (zeus#6712).
if push_once; then
  exit 0
fi
echo "Attic push failed; retrying once in 15 s."
sleep 15
if push_once; then
  exit 0
fi
echo "::warning title=Attic push failed::Pushing ${attrs[*]} to $attic_cache_name failed twice; the cache is not warmed for these outputs. The build step's result stands (zeus#6712)."
