#!/usr/bin/env bash
# Put the caller's Node.js dependencies in place for `pulumi preview`/`up`.
#
#   NODE_MODULES=nix (default): run the caller's `ci-node-modules-link` from
#     .#ci-pulumi, which links its Nix-built node_modules tree (read-only store
#     paths the runner's host /nix already holds) into the checkout. No install
#     and no download: a preview job's ~0.45-0.66 GB pnpm store + node_modules
#     writes go away (room-of-requirement/seven#1068). Needs pnpm.
#   NODE_MODULES=pnpm: install with NODEJS_PACKAGE_MANAGER (pnpm install
#     --frozen-lockfile or npm ci) into the runner's writable layer, on every
#     job. The opt-out, and the only mode for npm.
#
# NODEJS_PACKAGE_MANAGER=none (no Node.js project) does nothing in either
# mode: there is nothing to install or link.
#
# `nix` never falls back to an install. A shell without the command, or a
# command that refuses (its lockfile differs from the one the tree was built
# from), fails the job: a silent fallback would put the per-job writes back
# with nothing to show for it but a warning in a green run.
set -euo pipefail

node_modules="${NODE_MODULES:-nix}"
package_manager="${NODEJS_PACKAGE_MANAGER:?NODEJS_PACKAGE_MANAGER is required}"

if [[ $package_manager == none ]]; then
  case "$node_modules" in
  pnpm | nix) exit 0 ;;
  esac
fi

case "$node_modules" in
pnpm)
  case "$package_manager" in
  pnpm) exec nix develop .#ci-pulumi --command pnpm install --frozen-lockfile ;;
  npm) exec nix develop .#ci-pulumi --command npm ci ;;
  *)
    echo "::error title=Invalid nodejs_package_manager::'$package_manager' (must be pnpm, npm or none)" >&2
    exit 1
    ;;
  esac
  ;;
nix)
  if [[ $package_manager != pnpm ]]; then
    echo "::error title=node_modules: nix needs pnpm::node_modules: nix (the default) links a pnpm-built tree; nodejs_package_manager is '$package_manager'. Pass node_modules: pnpm to install with it instead." >&2
    exit 1
  fi
  # Inner variables expand inside nix develop.
  # shellcheck disable=SC2016
  exec nix develop .#ci-pulumi --command bash -euo pipefail -c '
      if ! command -v ci-node-modules-link >/dev/null 2>&1; then
        echo "::error title=ci-node-modules-link missing::node_modules: nix was requested, but the caller repository .#ci-pulumi has no ci-node-modules-link command. Add it to the shell, or pass node_modules: pnpm." >&2
        exit 1
      fi
      ci-node-modules-link
    '
  ;;
*)
  echo "::error title=Invalid node_modules::'$node_modules' (must be pnpm or nix)" >&2
  exit 1
  ;;
esac
