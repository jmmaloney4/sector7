#!/usr/bin/env bash
# ADR number audit and reservation (sector7#508).
#
# A PR's ADR numbers conflict when any of these holds:
#   - two files in the PR's tree share a number (full-tree audit, ADR 010);
#   - the PR adds a file whose number the base branch already uses at another path;
#   - the PR adds a number that refs/adr-reservations/<NNN> holds for another PR.
# With RESERVE=true and no conflict, each number the PR adds is claimed by a
# create-only push of refs/adr-reservations/<NNN>. A lost race is reported as a
# conflict. Nothing is ever committed to the base branch.
#
# Env: BASE_REF, HEAD_REF, ADR_GLOB, PR_NUMBER (required); PR_URL, RESERVE
# (optional). Always writes has_conflict (true, false, or error when the run
# failed before deciding) and reserved to $GITHUB_OUTPUT. On conflict it posts
# one PR comment (gh) suggesting the next free numbers and exits 1.
set -euo pipefail

reserved=()
comment_file=""
outputs_written=false

# write_outputs <has_conflict>: the only place outputs are written.
write_outputs() {
  {
    echo "has_conflict=$1"
    echo "reserved=${reserved[*]:-}"
  } >>"${GITHUB_OUTPUT:-/dev/null}"
  outputs_written=true
}

# Every exit leaves a defined state for `if: always()` steps downstream.
finish() {
  if [ -n "$comment_file" ]; then rm -f "$comment_file"; fi
  if [ "$outputs_written" = false ]; then write_outputs error; fi
}
trap finish EXIT

if [ -z "${BASE_REF:-}" ] || [ -z "${HEAD_REF:-}" ] || [ -z "${ADR_GLOB:-}" ] || [ -z "${PR_NUMBER:-}" ]; then
  echo "BASE_REF, HEAD_REF, ADR_GLOB, and PR_NUMBER are required" >&2
  exit 1
fi

if ! [[ $PR_NUMBER =~ ^[0-9]+$ ]]; then
  echo "PR_NUMBER must be numeric" >&2
  exit 1
fi

PR_URL="${PR_URL:-}"
RESERVE="${RESERVE:-false}"
case "$RESERVE" in
true | false) ;;
*)
  echo "RESERVE must be true or false (got '${RESERVE}')" >&2
  exit 1
  ;;
esac

case "$BASE_REF$HEAD_REF$ADR_GLOB$PR_URL" in
*$'\n'* | *$'\r'*)
  echo "BASE_REF, HEAD_REF, ADR_GLOB, and PR_URL must not contain newlines" >&2
  exit 1
  ;;
esac

# git ls-tree and git diff name paths without a leading ./, so match on the
# same spelling everywhere.
ADR_GLOB="${ADR_GLOB#./}"

RESERVATION_NS="refs/adr-reservations"

# Print the 3-digit ADR number prefix of a path's basename, or nothing.
adr_number_of() {
  local name
  name=$(basename "$1")
  if [[ $name =~ ^([0-9]{3})($|[^0-9]) ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  fi
}

# The reservation commit for number $1 held by this PR. Deterministic (fixed
# identity, epoch dates, empty tree), so a re-run by the same PR yields the same
# SHA and its create-only push is a no-op success.
reservation_commit() {
  local number=$1 tree msg
  tree=$(git hash-object -w -t tree /dev/null)
  msg="ADR ${number} reserved for PR #${PR_NUMBER}

PR-Number: ${PR_NUMBER}"
  if [ -n "$PR_URL" ]; then
    msg="${msg}
PR-URL: ${PR_URL}"
  fi
  printf '%s\n' "$msg" |
    GIT_AUTHOR_NAME="ADR reservation" GIT_AUTHOR_EMAIL="actions@github.com" \
      GIT_COMMITTER_NAME="ADR reservation" GIT_COMMITTER_EMAIL="actions@github.com" \
      GIT_AUTHOR_DATE="@0 +0000" GIT_COMMITTER_DATE="@0 +0000" \
      git commit-tree "$tree"
}

# Print the PR number holding reservation $1 whose ref points at $2, or
# "unknown". Our own SHA answers without a fetch; anything else is read from
# the commit's PR-Number trailer, so a format change never makes our own
# reservation look foreign.
reservation_holder() {
  local number=$1 sha=$2 body holder
  if [ "$sha" = "$(reservation_commit "$number")" ]; then
    printf '%s' "$PR_NUMBER"
    return
  fi
  if git fetch -q --no-tags origin "${RESERVATION_NS}/${number}" 2>/dev/null &&
    [ "$(git rev-parse FETCH_HEAD)" = "$sha" ]; then
    body=$(git log -1 --format=%B "$sha")
    holder=$(printf '%s\n' "$body" | sed -n 's/^PR-Number: \([0-9][0-9]*\)$/\1/p' | head -n1)
    if [ -n "$holder" ]; then
      printf '%s' "$holder"
      return
    fi
  fi
  printf 'unknown'
}

# Current remote SHA of reservation $1, or nothing.
remote_reservation_sha() {
  git ls-remote origin "${RESERVATION_NS}/$1" | awk 'NR == 1 { print $1 }'
}

# ── Full-tree uniqueness audit (FM-1 / FM-3 fix, ADR 010) ────────────────────
echo "Running full-tree ADR uniqueness audit (glob: ${ADR_GLOB})"

declare -A pr_files=()
while IFS= read -r f; do
  [ -z "$f" ] && continue
  pr_files["$f"]=1
done < <(git diff --name-only "origin/${BASE_REF}" HEAD -- "${ADR_GLOB}" 2>/dev/null || true)

declare -A used_numbers=()
declare -A number_to_files=()
has_conflict=false
conflict_body=""
declare -A conflicting_pr_files=()

while IFS= read -r adr_file; do
  [ -z "$adr_file" ] && continue
  adr_number=$(adr_number_of "$adr_file")
  if [ -z "$adr_number" ]; then
    echo "Warning: Could not extract ADR number from $(basename "$adr_file")"
    continue
  fi
  used_numbers[$adr_number]=1
  if [ -n "${number_to_files[$adr_number]:-}" ]; then
    number_to_files[$adr_number]="${number_to_files[$adr_number]}|${adr_file}"
  else
    number_to_files[$adr_number]="${adr_file}"
  fi
done < <(find . -path "./${ADR_GLOB}" -name '*.md' | sed 's|^\./||' | sort)

for adr_number in $(printf '%s\n' "${!number_to_files[@]}" | sort); do
  files_for_number="${number_to_files[$adr_number]}"
  IFS='|' read -ra files_array <<<"$files_for_number"
  count=${#files_array[@]}
  if [ "$count" -gt 1 ]; then
    echo "CONFLICT: ADR number ${adr_number} is used by ${count} files: ${files_for_number}"
    has_conflict=true
    conflict_body="${conflict_body}### Number \`${adr_number}\` (${count}-way conflict)\n\n"
    for f in "${files_array[@]}"; do
      if [ -n "${pr_files[$f]:-}" ]; then
        label="\`${HEAD_REF}\`"
        conflicting_pr_files["$f"]=1
      else
        label="\`${BASE_REF}\`"
      fi
      conflict_body="${conflict_body}- \`${f}\` — ${label}\n"
    done
    conflict_body="${conflict_body}\n"
  fi
done

# ── Numbers this PR adds, checked against the base branch and reservations ──
# --no-renames: a renumbered file (407-x.md -> 408-x.md) counts as adding 408.
declare -A added_number_to_file=()
while IFS= read -r f; do
  [ -z "$f" ] && continue
  n=$(adr_number_of "$f")
  [ -z "$n" ] && continue
  added_number_to_file[$n]="$f"
done < <(git diff --no-renames --name-only --diff-filter=A "origin/${BASE_REF}" HEAD -- "${ADR_GLOB}" 2>/dev/null || true)

declare -A base_number_to_file=()
while IFS= read -r f; do
  # shellcheck disable=SC2053 # ADR_GLOB is a pattern on purpose.
  [[ $f == $ADR_GLOB && $f == *.md ]] || continue
  n=$(adr_number_of "$f")
  [ -z "$n" ] && continue
  used_numbers[$n]=1
  base_number_to_file[$n]="$f"
done < <(git ls-tree -r --name-only "origin/${BASE_REF}")

# Captured first: a failure inside <(...) would be invisible to set -e and
# read as "no reservations".
reservation_listing=$(git ls-remote origin "${RESERVATION_NS}/*") || {
  echo "Error: could not list ${RESERVATION_NS}/* on origin" >&2
  exit 2
}
declare -A reservation_sha=()
while read -r sha ref; do
  [ -z "${ref:-}" ] && continue
  n=${ref#"${RESERVATION_NS}/"}
  [[ $n =~ ^[0-9]{3}$ ]] || continue
  used_numbers[$n]=1
  reservation_sha[$n]="$sha"
done <<<"$reservation_listing"

# Add a conflict section for a number the PR adds that something else holds.
# $1 number, $2 PR file, $3 heading note, $4 markdown line naming the holder.
report_added_conflict() {
  has_conflict=true
  conflicting_pr_files["$2"]=1
  conflict_body="${conflict_body}### Number \`$1\` ($3)\n\n- \`$2\` — \`${HEAD_REF}\`\n- $4\n\n"
}

# True when the PR deletes (or renames away) path $1: it existed where the PR
# branched and is gone from HEAD. A base file the PR never had (main gained it
# after the PR branched) is not deleted, so it still collides.
merge_base=$(git merge-base "origin/${BASE_REF}" HEAD 2>/dev/null || true)
pr_deletes() {
  [ -n "$merge_base" ] &&
    git cat-file -e "${merge_base}:$1" 2>/dev/null &&
    ! git cat-file -e "HEAD:$1" 2>/dev/null
}

for n in $(printf '%s\n' "${!added_number_to_file[@]}" | sort); do
  f="${added_number_to_file[$n]}"
  base_f="${base_number_to_file[$n]:-}"
  if [ -n "$base_f" ] && [ "$base_f" != "$f" ] && ! pr_deletes "$base_f"; then
    echo "CONFLICT: ADR number ${n} (${f}) is already used on ${BASE_REF} by ${base_f}"
    report_added_conflict "$n" "$f" "used on \`${BASE_REF}\`" "\`${base_f}\` — \`${BASE_REF}\`"
    continue
  fi
  sha="${reservation_sha[$n]:-}"
  if [ -n "$sha" ]; then
    holder=$(reservation_holder "$n" "$sha")
    if [ "$holder" != "$PR_NUMBER" ]; then
      echo "CONFLICT: ADR number ${n} (${f}) is reserved by PR #${holder} (${RESERVATION_NS}/${n} -> ${sha})"
      report_added_conflict "$n" "$f" "reserved" "\`${RESERVATION_NS}/${n}\` — reserved by PR #${holder}"
    fi
  fi
done

# ── Claim: create-only push of refs/adr-reservations/<NNN> ──────────────────
if [ "$has_conflict" = "false" ] && [ "$RESERVE" = "true" ]; then
  for n in $(printf '%s\n' "${!added_number_to_file[@]}" | sort); do
    f="${added_number_to_file[$n]}"
    mine=$(reservation_commit "$n")
    if [ "${reservation_sha[$n]:-}" = "$mine" ]; then
      echo "ADR ${n} already reserved for PR #${PR_NUMBER}"
      reserved+=("$n")
      continue
    fi
    # An empty lease value means "the ref must not exist": the push creates
    # the ref or fails, so two PRs cannot both win. The same SHA re-pushed is
    # an up-to-date no-op that exits 0.
    push_rc=0
    git push -q --force-with-lease="${RESERVATION_NS}/${n}:" origin "${mine}:${RESERVATION_NS}/${n}" || push_rc=$?
    # Classify by the remote state, not the push exit code.
    sha=$(remote_reservation_sha "$n")
    if [ "$sha" = "$mine" ]; then
      echo "Reserved ADR ${n} for PR #${PR_NUMBER} (${RESERVATION_NS}/${n})"
      reserved+=("$n")
    elif [ -n "$sha" ]; then
      used_numbers[$n]=1
      holder=$(reservation_holder "$n" "$sha")
      if [ "$holder" = "$PR_NUMBER" ]; then
        echo "ADR ${n} already reserved for PR #${PR_NUMBER}"
        reserved+=("$n")
      else
        echo "CONFLICT: lost the race for ADR ${n} to PR #${holder}"
        report_added_conflict "$n" "$f" "reserved" "\`${RESERVATION_NS}/${n}\` — reserved by PR #${holder}"
      fi
    else
      echo "Error: could not reserve ADR ${n} (push exit ${push_rc}; ${RESERVATION_NS}/${n} absent)" >&2
      exit 2
    fi
  done
fi

if [ "$has_conflict" = "true" ]; then
  write_outputs true

  # Next free numbers: above everything on the base branch, in the PR's tree,
  # and in refs/adr-reservations/*. Suggestions only; files are never renamed.
  max=0
  for n in "${!used_numbers[@]}"; do
    if ((10#$n > max)); then max=$((10#$n)); fi
  done
  next=$((max + 1))
  suggestions=""
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    suggestions="${suggestions}- \`${f}\` → \`$(printf '%03d' "$next")\`\n"
    next=$((next + 1))
  done < <(printf '%s\n' "${!conflicting_pr_files[@]}" | sort)
  echo "Next free ADR number: $(printf '%03d' "$((max + 1))")"

  comment_file=$(mktemp)

  {
    printf '## ADR Number Conflicts\n\n'
    # shellcheck disable=SC2016 # Backticks are Markdown, not command substitution.
    printf 'The following ADR number conflicts were detected (all files matching `%s`\n' "$ADR_GLOB"
    # shellcheck disable=SC2016
    printf 'in this PR'\''s tree and on `%s`, and `%s/*`):\n\n' "$BASE_REF" "$RESERVATION_NS"
    printf '%b' "$conflict_body"
    if [ -n "$suggestions" ]; then
      printf 'Next free numbers:\n\n'
      printf '%b' "$suggestions"
      printf '\n'
    fi
    printf 'Please rename the conflicting ADR file(s) to use a unique number and push again.\n'
  } >"$comment_file"

  gh pr comment "$PR_NUMBER" --body-file "$comment_file"

  exit 1
fi

echo "No ADR number conflicts found"
write_outputs false
