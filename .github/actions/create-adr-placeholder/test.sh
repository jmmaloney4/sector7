#!/usr/bin/env bash
# Formatter + post-generate-command coverage for create-adr-placeholder.
# Uses a local git remote; does not contact GitHub.
set -euo pipefail

actions_root="${ADR_PLACEHOLDER_ROOT:-$(cd "$(dirname "$0")" && pwd)}"
script="${actions_root}/script.sh"
action_yml="${actions_root}/action.yml"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

[[ -f $script ]] || fail "script not found: $script"
[[ -f $action_yml ]] || fail "action.yml not found: $action_yml"
bash -n "$script"

grep -q '^  post-generate-command:' "$action_yml" ||
  fail "action.yml must declare post-generate-command"
grep -q 'nix fmt && python scripts/generate_internal_indexes.py' "$action_yml" ||
  fail "action.yml should document an example like nix fmt && python scripts/generate_internal_indexes.py"

export GIT_CONFIG_NOSYSTEM=1
export GIT_TERMINAL_PROMPT=0
workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
export HOME="$workdir/home"
mkdir -p "$HOME"
git config --global user.name "test"
git config --global user.email "test@example.com"
git config --global commit.gpgsign false
git config --global init.defaultBranch main
git config --global --add safe.directory '*'

setup_consumer() {
  local dir="$1"
  mkdir -p "$dir"
  git init -b main "$dir" >/dev/null
  git -C "$dir" config user.name "test"
  git -C "$dir" config user.email "test@example.com"
  git -C "$dir" config commit.gpgsign false
  printf 'init\n' >"$dir/README"
  git -C "$dir" add README
  git -C "$dir" commit -m init >/dev/null
  git init --bare -b main "$dir.origin.git" >/dev/null
  git -C "$dir" remote add origin "$dir.origin.git"
  git -C "$dir" push -u origin main >/dev/null
}

run_action() {
  local worktree="$1"
  local adr_list="$2"
  (
    cd "$worktree"
    ADR_FILES="$adr_list" \
      PR_URL="${PR_URL:-https://github.com/example/repo/pull/4097}" \
      PR_NUMBER="${PR_NUMBER:-4097}" \
      BASE_BRANCH=main \
      POST_GENERATE_COMMAND="${POST_GENERATE_COMMAND-}" \
      bash "$script"
  )
}

assert_file_equals() {
  local actual_path="$1"
  local expected_path="$2"
  if ! cmp -s "$actual_path" "$expected_path"; then
    echo "FAIL: contents mismatch for $actual_path" >&2
    echo "----- expected -----" >&2
    cat -A "$expected_path" >&2
    echo "----- actual -----" >&2
    cat -A "$actual_path" >&2
    exit 1
  fi
}

assert_yaml_title_is_string() {
  local md_path="$1"
  python3 - "$md_path" <<'PY'
import sys
from pathlib import Path

import yaml

text = Path(sys.argv[1]).read_text()
parts = text.split("---")
if len(parts) < 3:
    raise SystemExit(f"no YAML frontmatter in {sys.argv[1]}")
doc = yaml.safe_load(parts[1])
title = doc["title"]
if not isinstance(title, str):
    raise SystemExit(f"{sys.argv[1]}: title is {type(title).__name__}: {title!r}")
PY
}

today=$(date -u +%Y-%m-%d)

# --- formatting: colon-space title must be quoted; blank line after H1; trailing newline ---
fmt_repo="$workdir/fmt"
setup_consumer "$fmt_repo"
fmt_list="$workdir/fmt-adrs.txt"
tricky_rel='docs/internal/designs/340-colon-title:-needs-quotes.md'
plain_rel='docs/internal/designs/341-plain-title.md'
printf '%s\n%s\n' "$tricky_rel" "$plain_rel" >"$fmt_list"
POST_GENERATE_COMMAND="" run_action "$fmt_repo" "$fmt_list"

git -C "$fmt_repo" fetch origin main >/dev/null
git -C "$fmt_repo" show "origin/main:$tricky_rel" >"$workdir/tricky.md"
git -C "$fmt_repo" show "origin/main:$plain_rel" >"$workdir/plain.md"

cat >"$workdir/tricky.expected.md" <<EOF
---
id: ADR-340
title: "Colon Title: Needs Quotes"
status: proposed
date: ${today}
---

# ADR 340: Colon Title: Needs Quotes

*Date:* ${today}
*Status:* proposed

**Related PR:** https://github.com/example/repo/pull/4097

This ADR is currently being developed in linked pull request above.
Please refer to that PR for current content and discussion.
EOF
cat >"$workdir/plain.expected.md" <<EOF
---
id: ADR-341
title: Plain Title
status: proposed
date: ${today}
---

# ADR 341: Plain Title

*Date:* ${today}
*Status:* proposed

**Related PR:** https://github.com/example/repo/pull/4097

This ADR is currently being developed in linked pull request above.
Please refer to that PR for current content and discussion.
EOF

assert_file_equals "$workdir/tricky.md" "$workdir/tricky.expected.md"
assert_file_equals "$workdir/plain.md" "$workdir/plain.expected.md"

# --- formatting: trailing colon, numeric, and YAML 1.1 bool/null titles ---
edge_repo="$workdir/yaml-edge"
setup_consumer "$edge_repo"
edge_list="$workdir/edge-adrs.txt"
colon_rel='docs/internal/designs/342-key:.md'
num_rel='docs/internal/designs/343-2026.md'
float_rel='docs/internal/designs/344-1.5.md'
sexagesimal_rel='docs/internal/designs/345-12:30.md'
yes_rel='docs/internal/designs/346-yes.md'
true_rel='docs/internal/designs/347-TRUE.md'
off_rel='docs/internal/designs/348-off.md'
printf '%s\n' "$colon_rel" "$num_rel" "$float_rel" "$sexagesimal_rel" "$yes_rel" "$true_rel" "$off_rel" >"$edge_list"
POST_GENERATE_COMMAND="" run_action "$edge_repo" "$edge_list"
git -C "$edge_repo" fetch origin main >/dev/null

expect_quoted_stub() {
  local repo=$1
  local rel=$2
  local adr_number=$3
  local adr_title=$4
  git -C "$repo" show "origin/main:$rel" >"$workdir/${adr_number}.md"
  cat >"$workdir/${adr_number}.expected.md" <<EOF
---
id: ADR-${adr_number}
title: "${adr_title}"
status: proposed
date: ${today}
---

# ADR ${adr_number}: ${adr_title}

*Date:* ${today}
*Status:* proposed

**Related PR:** https://github.com/example/repo/pull/4097

This ADR is currently being developed in linked pull request above.
Please refer to that PR for current content and discussion.
EOF
  assert_file_equals "$workdir/${adr_number}.md" "$workdir/${adr_number}.expected.md"
  assert_yaml_title_is_string "$workdir/${adr_number}.md"
}

expect_quoted_stub "$edge_repo" "$colon_rel" 342 "Key:"
expect_quoted_stub "$edge_repo" "$num_rel" 343 "2026"
expect_quoted_stub "$edge_repo" "$float_rel" 344 "1.5"
expect_quoted_stub "$edge_repo" "$sexagesimal_rel" 345 "12:30"
expect_quoted_stub "$edge_repo" "$yes_rel" 346 "Yes"
expect_quoted_stub "$edge_repo" "$true_rel" 347 "TRUE"
expect_quoted_stub "$edge_repo" "$off_rel" 348 "Off"

# --- formatting: YAML 1.1 number-like titles missed by decimal/sexagesimal regexes ---
yaml11_repo="$workdir/yaml11-num"
setup_consumer "$yaml11_repo"
yaml11_list="$workdir/yaml11-adrs.txt"
sci_rel='docs/internal/designs/349-1e5.md'
dotfloat_rel='docs/internal/designs/350-.5.md'
inf_rel='docs/internal/designs/351-.inf.md'
nan_rel='docs/internal/designs/352-.nan.md'
hex_rel='docs/internal/designs/353-0x1f.md'
oct_rel='docs/internal/designs/354-0755.md'
underscore_rel='docs/internal/designs/355-1_000.md'
printf '%s\n' "$sci_rel" "$dotfloat_rel" "$inf_rel" "$nan_rel" "$hex_rel" "$oct_rel" "$underscore_rel" >"$yaml11_list"
POST_GENERATE_COMMAND="" run_action "$yaml11_repo" "$yaml11_list"
git -C "$yaml11_repo" fetch origin main >/dev/null
expect_quoted_stub "$yaml11_repo" "$sci_rel" 349 "1e5"
expect_quoted_stub "$yaml11_repo" "$dotfloat_rel" 350 ".5"
expect_quoted_stub "$yaml11_repo" "$inf_rel" 351 ".inf"
expect_quoted_stub "$yaml11_repo" "$nan_rel" 352 ".nan"
expect_quoted_stub "$yaml11_repo" "$hex_rel" 353 "0x1f"
expect_quoted_stub "$yaml11_repo" "$oct_rel" 354 "0755"
expect_quoted_stub "$yaml11_repo" "$underscore_rel" 355 "1_000"

# --- hook success: command runs after stub write, extra files are committed ---
ok_repo="$workdir/hook-ok"
setup_consumer "$ok_repo"
ok_list="$workdir/ok-adrs.txt"
ok_rel='docs/internal/designs/001-hook-ok.md'
printf '%s\n' "$ok_rel" >"$ok_list"
POST_GENERATE_COMMAND='printf "index\n" > docs/internal/indexes.md && printf "\n# extra\n" >> docs/internal/designs/001-hook-ok.md' \
  run_action "$ok_repo" "$ok_list"
git -C "$ok_repo" fetch origin main >/dev/null
git -C "$ok_repo" cat-file -e "origin/main:docs/internal/indexes.md" ||
  fail "successful hook should stage new files"
git -C "$ok_repo" show "origin/main:$ok_rel" | grep -q '# extra' ||
  fail "successful hook should stage edits to the stub"

# --- hook staging: pre-existing dirt stays out; hook-created files are committed ---
dirt_repo="$workdir/hook-dirt"
setup_consumer "$dirt_repo"
printf 'init\npre-existing dirty README\n' >"$dirt_repo/README"
printf 'not-a-real-secret\n' >"$dirt_repo/credentials.env"
mkdir -p "$dirt_repo/scratch"
printf 'leftover\n' >"$dirt_repo/scratch/untracked.txt"
dirt_list="$workdir/dirt-adrs.txt"
dirt_rel='docs/internal/designs/003-hook-dirt.md'
printf '%s\n' "$dirt_rel" >"$dirt_list"
POST_GENERATE_COMMAND='printf "index\n" > docs/internal/indexes.md && printf "\n# extra\n" >> docs/internal/designs/003-hook-dirt.md' \
  run_action "$dirt_repo" "$dirt_list"
git -C "$dirt_repo" fetch origin main >/dev/null
git -C "$dirt_repo" cat-file -e "origin/main:docs/internal/indexes.md" ||
  fail "hook-created files must be committed"
git -C "$dirt_repo" show "origin/main:$dirt_rel" | grep -q '# extra' ||
  fail "hook edits to the stub must be committed"
if git -C "$dirt_repo" cat-file -e "origin/main:credentials.env" 2>/dev/null; then
  fail "pre-existing untracked file must not be committed"
fi
if git -C "$dirt_repo" cat-file -e "origin/main:scratch/untracked.txt" 2>/dev/null; then
  fail "pre-existing untracked file must not be committed"
fi
git -C "$dirt_repo" show origin/main:README >"$workdir/pushed-readme"
printf 'init\n' >"$workdir/clean-readme"
assert_file_equals "$workdir/pushed-readme" "$workdir/clean-readme"

# --- hook staging: bracketed pathspec (glob metacharacters in filename) ---
bracket_repo="$workdir/hook-bracket"
setup_consumer "$bracket_repo"
bracket_list="$workdir/bracket-adrs.txt"
bracket_rel='docs/internal/designs/004-hook-bracket.md'
printf '%s\n' "$bracket_rel" >"$bracket_list"
POST_GENERATE_COMMAND='printf "{}\n" > "out[1].json"' \
  run_action "$bracket_repo" "$bracket_list"
git -C "$bracket_repo" fetch origin main >/dev/null
git -C "$bracket_repo" cat-file -e "origin/main:out[1].json" ||
  fail "hook-created file with brackets must be committed"

# --- hook staging: mode-only change (executable bit) is staged ---
mode_repo="$workdir/hook-mode"
setup_consumer "$mode_repo"
mkdir -p "$mode_repo/scripts"
printf '#!/bin/sh\necho ok\n' >"$mode_repo/scripts/run.sh"
chmod -x "$mode_repo/scripts/run.sh"
git -C "$mode_repo" add scripts/run.sh
git -C "$mode_repo" commit -m 'add script' >/dev/null
git -C "$mode_repo" push origin main >/dev/null
mode_list="$workdir/mode-adrs.txt"
mode_rel='docs/internal/designs/005-hook-mode.md'
printf '%s\n' "$mode_rel" >"$mode_list"
POST_GENERATE_COMMAND='chmod +x scripts/run.sh' \
  run_action "$mode_repo" "$mode_list"
git -C "$mode_repo" fetch origin main >/dev/null
git -C "$mode_repo" show "origin/main:scripts/run.sh" >/dev/null
mode_on_index=$(git -C "$mode_repo" ls-tree origin/main scripts/run.sh | awk '{print $1}')
[[ $mode_on_index == 100755 ]] ||
  fail "mode-only hook change must commit executable bit (got $mode_on_index)"

# --- hook failure: no commit, no push ---
fail_repo="$workdir/hook-fail"
setup_consumer "$fail_repo"
fail_list="$workdir/fail-adrs.txt"
fail_rel='docs/internal/designs/002-hook-fail.md'
printf '%s\n' "$fail_rel" >"$fail_list"
init_sha=$(git -C "$fail_repo" rev-parse origin/main)
if POST_GENERATE_COMMAND='printf "nope\n" > hook-fail.txt; exit 1' \
  run_action "$fail_repo" "$fail_list"; then
  fail "post-generate-command failure must fail the action"
fi
git -C "$fail_repo" fetch origin main >/dev/null
after_sha=$(git -C "$fail_repo" rev-parse origin/main)
[[ $after_sha == "$init_sha" ]] || fail "failed hook must not push a commit (was $init_sha, now $after_sha)"
if git -C "$fail_repo" cat-file -e "origin/main:$fail_rel" 2>/dev/null; then
  fail "failed hook must not push the stub"
fi

# --- locale: non-ASCII file names must not be treated as numbered ADR stubs
locale_repo="$workdir/locale"
setup_consumer "$locale_repo"
locale_list="$workdir/locale-adrs.txt"
cafe_rel='docs/internal/designs/café.md'
arabic_rel='docs/internal/designs/44٣-x.md'
printf '%s\n' "$cafe_rel" "$arabic_rel" >"$locale_list"
locale_before=$(git -C "$locale_repo" rev-parse origin/main)
if POST_GENERATE_COMMAND="" run_action "$locale_repo" "$locale_list"; then
  :
fi
git -C "$locale_repo" fetch origin main >/dev/null
locale_after=$(git -C "$locale_repo" rev-parse origin/main)
[[ $locale_after == "$locale_before" ]] ||
  fail "non-ASCII ADR paths must not produce placeholder commits"
if git -C "$locale_repo" cat-file -e "origin/main:$cafe_rel" 2>/dev/null; then
  fail "café.md must not be pushed as a placeholder"
fi
if git -C "$locale_repo" cat-file -e "origin/main:$arabic_rel" 2>/dev/null; then
  fail "Arabic-digit filename must not be pushed as a placeholder"
fi

grep -q '^export LC_ALL=C' "$script" ||
  fail "script.sh must set LC_ALL=C for bytewise filename matching"

echo "gha-create-adr-placeholder ok"
