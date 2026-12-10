#!/usr/bin/env bash
# Evaluate, at the base commit, the out paths of the targets in a detect include array
# (zeus#6708). Output feeds affected-filter.sh.
#
# stdin : the detect include array (JSON).
# env   : AFFECTED_BASE  the base commit sha; it is fetched into the current repo.
# stdout: JSON object {"<category>.<system>.<name>": <out path or null>}.
# exit  : non-zero if the base cannot be fetched or evaluated at all; the caller then
#         keeps the whole matrix. A single target that is missing at the base, or whose
#         out path throws, is null (kept), not an error.
#
# Only the listed targets are evaluated, not the whole flake, and through the git fetcher
# on the base revision, as `--flake .` evaluates HEAD, so the same tree hashes alike.
set -euo pipefail

keys=$(mktemp)
jq -c 'map({category, system, path: (.name | split("."))})' >"$keys"
# Fetch only a missing commit, and shallowly only in a checkout that is already shallow
# (CI's): --depth on a full clone would make it shallow, which breaks `--flake .` there.
if ! git cat-file -e "${AFFECTED_BASE}^{commit}" 2>/dev/null; then
  depth=()
  [ "$(git rev-parse --is-shallow-repository)" = true ] && depth=(--depth=1)
  git fetch --no-tags --quiet "${depth[@]}" origin "$AFFECTED_BASE"
fi
flake="git+file://$PWD?rev=$AFFECTED_BASE&shallow=1"

# shellcheck disable=SC2016 # Nix, not shell
expr='flake: keysFile: let
  f = builtins.getFlake flake;
  step = a: p: if a != null && builtins.isAttrs a && a ? ${p} then a.${p} else null;
  out = k: let
    t = builtins.foldl'"'"' step f ([k.category k.system] ++ k.path);
    r = builtins.tryEval (if t != null && t ? outPath then t.outPath else null);
  in if r.success then r.value else null;
in builtins.listToAttrs (map (k: {
  name = k.category + "." + k.system + "." + builtins.concatStringsSep "." k.path;
  value = out k;
}) (builtins.fromJSON (builtins.readFile keysFile)))'

lowprio=()
command -v nice >/dev/null 2>&1 && lowprio+=(nice -n 19)
"${lowprio[@]}" nix eval --impure --json --expr "($expr) \"$flake\" $keys"
