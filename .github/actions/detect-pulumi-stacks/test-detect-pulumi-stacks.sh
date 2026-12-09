#!/usr/bin/env bash
# Tests for main.sh: the stacks allow-list and its refusals. Needs only bash.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
main="$here/main.sh"
fail() {
  echo "FAIL: $*" >&2
  exit 1
}

tree="$(mktemp -d)"
trap 'rm -rf "$tree"' EXIT
mkdir -p "$tree/infra/a" "$tree/infra/b" "$tree/skip"
for p in infra/a infra/b skip; do touch "$tree/$p/Pulumi.yaml"; done
touch "$tree/infra/a/Pulumi.dev.yaml" "$tree/infra/a/Pulumi.prod.yaml"
touch "$tree/infra/b/Pulumi.dev.yaml" "$tree/infra/b/Pulumi.stage.yaml"
touch "$tree/skip/Pulumi.prod.yaml"

run() { (cd "$tree" && env "$@" bash "$main" 2>/dev/null); }
pairs() { tr -d ' \n' | tr '{' '\n' | grep -o '"project":"[^"]*","stack":"[^"]*"' | sort | tr '\n' ' '; }

# No filter: every stack, unchanged behaviour for existing callers.
all="$(run STACKS= | pairs)"
[ "$(wc -w <<<"$all")" -eq 5 ] || fail "no filter should list 5 stacks, got: $all"

# One stack across projects.
got="$(run STACKS=prod | pairs)"
want='"project":"infra/a","stack":"prod" "project":"skip","stack":"prod" '
[ "$got" = "$want" ] || fail "stacks=prod: got '$got'"

# Whitespace and duplicates are tolerated; ignore_projects still applies.
got="$(run STACKS=' prod , stage,prod' IGNORE_PROJECTS=skip | pairs)"
want='"project":"infra/a","stack":"prod" "project":"infra/b","stack":"stage" '
[ "$got" = "$want" ] || fail "trimmed/deduped filter: got '$got'"

# A name that matches no stack is refused (a typo must not drop a stack silently).
if run STACKS=prdo >/dev/null; then fail "unknown stack accepted"; fi
if run STACKS=prod,prdo >/dev/null; then fail "partly unknown filter accepted"; fi
msg="$(cd "$tree" && STACKS=prdo bash "$main" 2>&1 >/dev/null || true)"
case $msg in *"no Pulumi stack named: prdo"*) ;; *) fail "refusal lacks the name: $msg" ;; esac

# A filter whose only matches are ignored projects is refused too: it covers nothing.
if run STACKS=prod IGNORE_PROJECTS=infra/a,skip >/dev/null; then fail "empty filtered matrix accepted"; fi

# A filter of only separators is refused, not treated as "every stack".
if run STACKS=' , ' >/dev/null; then fail "blank filter accepted"; fi

# The output is valid JSON wherever jq is available.
if command -v jq >/dev/null; then
  run STACKS=dev | jq -e 'length == 2' >/dev/null || fail "stacks=dev is not a 2-element JSON array"
fi

echo "detect-pulumi-stacks: ok"
