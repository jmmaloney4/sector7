#!/usr/bin/env bash
# Claims the ADR numbers a pull request adds in a registry file on a branch
# this action owns. The base branch is read, never written.
#
# The registry is `reservations.tsv` on RESERVATION_REF: one row per number
# claimed by an open pull request. A number is taken when a file with it is on
# BASE_REF, or when another open pull request has a row for it. A claim is one
# fast-forward-only push, so two runs racing on one number cannot both get it:
# the loser re-reads the registry, finds the winner's row and reports a
# conflict (has_conflict=true, exit 1) without writing anything.
#
# Exit 0 after a push, when nothing needed pushing, or when the run is for a
# head the pull request has moved past (stale=true). Exit 1 with nothing
# written on a conflict, a checkout that is not the pull request's head, or a
# refused input.
#
# Configuration comes from the environment; see action.yml.
set -euo pipefail

# Every pattern here is matched bytewise. In a UTF-8 locale with a collation
# order a bracket range takes more than ASCII: [A-Z] an accented letter, [0-9]
# a digit from another script, which would then read as an ADR number and
# reach the registry. What is a safe path, and what is a number, must not
# depend on the runner's locale.
export LC_ALL=C

REGISTRY_PATH=reservations.tsv
MAX_ATTEMPTS=5
export GIT_AUTHOR_NAME="GitHub Actions ADR Bot"
export GIT_AUTHOR_EMAIL="actions@github.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

# GITHUB_OUTPUT is unset when the script runs by hand.
output() {
  [ -z "${GITHUB_OUTPUT:-}" ] || printf '%s\n' "$1" >>"$GITHUB_OUTPUT"
}

# Prints the arguments separated by commas.
join() {
  local out="" item
  for item in "$@"; do out+="${out:+, }$item"; done
  printf '%s' "$out"
}

sorted() {
  [ $# -gt 0 ] || return 0
  printf '%s\n' "$@" | sort
}

# A path this action repeats in the registry, a commit message or a PR
# comment: relative, ASCII letters/digits/dot/underscore/hyphen per segment,
# ending in .md. Anything else is refused rather than escaped.
is_safe_adr_path() {
  [[ $1 =~ ^([A-Za-z0-9._-]+/)*[A-Za-z0-9._-]+\.md$ ]] && ! [[ $1 =~ (^|/)\.\.?(/|$) ]]
}

# Prints the three-digit number a file name starts with, or nothing.
adr_number_of() {
  local basename=$1
  if [[ $basename =~ ^([0-9]{3})($|[^0-9]) ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  fi
}

# ── Inputs ───────────────────────────────────────────────────────────────────

for var in ADR_FILES BASE_REF RESERVATION_REF ADR_GLOB GH_TOKEN GH_REPO; do
  [ -n "${!var:-}" ] || die "${var} env var is required"
done
PR_NUMBER="${PR_NUMBER:-}"
PR_URL="${PR_URL:-}"
[[ $PR_NUMBER =~ ^[0-9]+$ ]] || die "PR_NUMBER must be numeric"
# The head the event that started this run named. Required: without it a
# checkout that is not the pull request's head cannot be told from a run that
# is merely late (see below).
EXPECTED_HEAD="${EXPECTED_HEAD:-}"
[ -n "$EXPECTED_HEAD" ] || die "EXPECTED_HEAD is required: the full sha of the pull request head this run is for"
[[ $EXPECTED_HEAD =~ ^[0-9a-f]{40}$ ]] ||
  die "EXPECTED_HEAD must be a full commit sha, got '${EXPECTED_HEAD}'"
case "$BASE_REF$RESERVATION_REF$ADR_GLOB" in
*$'\n'* | *$'\r'*)
  die "BASE_REF, RESERVATION_REF, and ADR_GLOB must not contain newlines"
  ;;
esac

# The base branch is never written. Refuse before touching the network.
[ "$RESERVATION_REF" != "$BASE_REF" ] ||
  die "RESERVATION_REF must not be the base branch ('${BASE_REF}')"
case $RESERVATION_REF in
refs/*) die "RESERVATION_REF is a branch name, not a full ref: '${RESERVATION_REF}'" ;;
esac
git check-ref-format --branch "$RESERVATION_REF" >/dev/null 2>&1 ||
  die "RESERVATION_REF is not a valid branch name: '${RESERVATION_REF}'"
[ -f "$ADR_FILES" ] || die "ADR_FILES '${ADR_FILES}' does not exist"

# The head this run examined. When the pull request has moved on by the time
# this action writes, the run for the newer head owns the claim and this run
# stays out of its way.
checked_out_head=$(git rev-parse HEAD)

# Sets PR_HEAD to the pull request's current head, or nothing when it has
# none. A read that fails must not read as an answer.
read_pr_head() {
  local listing rc=0
  PR_HEAD=""
  listing=$(git ls-remote --exit-code origin "refs/pull/${PR_NUMBER}/head" 2>&1) || rc=$?
  case $rc in
  0) ;;
  2) return 0 ;; # no such ref
  *)
    printf '%s\n' "$listing" >&2
    die "could not read refs/pull/${PR_NUMBER}/head; nothing was written. Re-run the job"
    ;;
  esac
  PR_HEAD=$(printf '%s\n' "$listing" |
    awk -v ref="refs/pull/${PR_NUMBER}/head" '$2 == ref { print $1; exit }')
}

# Prints the pull request's current head when it is no longer the one this run
# examined, else nothing.
pr_head_moved() {
  read_pr_head
  if [ -n "$PR_HEAD" ] && [ "$PR_HEAD" != "$checked_out_head" ]; then
    printf '%s\n' "$PR_HEAD"
  fi
  return 0
}

# A run speaks only for the head it examined, so its checkout must be the pull
# request's head. Otherwise the stale check cannot tell a late run from a
# caller that checked out something else (the merge ref, say), and such a
# caller reads as late on every run: the job stays green and nothing is ever
# reserved. The checkout may be newer than the head the event named, when the
# pull request moved on before the checkout.
if [ "$EXPECTED_HEAD" != "$checked_out_head" ]; then
  read_pr_head
  [ "$PR_HEAD" = "$checked_out_head" ] ||
    die "HEAD is ${checked_out_head}: neither the pull request head this run is for (${EXPECTED_HEAD}) nor the pull request's current head. Check out refs/pull/${PR_NUMBER}/head; nothing was written"
  printf 'The checkout is newer than the head this run was triggered for: the pull request moved on from %s to %s\n' \
    "$EXPECTED_HEAD" "$checked_out_head"
fi

# ── What this pull request adds, and what the base branch already has ────────

declare -A mine_path_of=()
while IFS= read -r path || [ -n "$path" ]; do
  [ -n "$path" ] || continue
  is_safe_adr_path "$path" ||
    die "'${path}' is not a path this action can reserve (expected a relative ASCII path ending in .md)"
  number=$(adr_number_of "${path##*/}")
  if [ -z "$number" ]; then
    printf 'Warning: no ADR number in %s; nothing to reserve for it\n' "$path"
    continue
  fi
  if [ -n "${mine_path_of[$number]:-}" ]; then
    die "two files in this pull request use ADR number ${number}: ${mine_path_of[$number]} and ${path}"
  fi
  mine_path_of["$number"]="$path"
done <"$ADR_FILES"

# Every path is listed and matched here, because ls-tree does not match a
# wildcard pathspec. A failed listing must not read as "no ADRs on the base".
# The names are read as they are, NUL-separated. Listed one per line, git
# quotes a name that has a character outside ASCII, a quote or a newline; the
# quoted form misses the pattern, and its number reads as free.
base_list=$(mktemp)
git ls-tree -r -z --name-only "origin/${BASE_REF}" >"$base_list" ||
  die "could not list origin/${BASE_REF}; fetch the base branch before this action"
declare -A base_path_of=()
while IFS= read -r -d '' path; do
  # shellcheck disable=SC2053 # unquoted on purpose: the pattern is a glob
  [[ $path == $ADR_GLOB ]] || continue
  number=$(adr_number_of "${path##*/}")
  [ -n "$number" ] || continue
  # The number is taken whatever the file is called. The path is repeated in
  # the conflict comment, so repeat it only when that is safe.
  is_safe_adr_path "$path" || path='(omitted: not a path this action can repeat)'
  base_path_of["$number"]="${base_path_of[$number]:-$path}"
done <"$base_list"
rm -f "$base_list"

today=$(date -u +%Y-%m-%d)

# ── The registry branch ──────────────────────────────────────────────────────

# Prints the commit the reservation branch points at, or nothing when the
# branch does not exist yet.
reservation_tip() {
  local listing rc=0
  listing=$(git ls-remote --exit-code origin "refs/heads/${RESERVATION_REF}" 2>&1) || rc=$?
  case $rc in
  0)
    printf '%s\n' "$listing" |
      awk -v ref="refs/heads/${RESERVATION_REF}" '$2 == ref { print $1; exit }'
    ;;
  2) ;;
  *)
    printf '%s\n' "$listing" >&2
    return "$rc"
    ;;
  esac
}

# Caches each open owner pull request's file listing (one GitHub lookup per
# owner per run). An empty listing while the pull request still reports
# changed files is inconclusive and must not release a row.
declare -A pr_files_loaded=()
declare -A pr_file_status=()
declare -A pr_files_count=()
declare -A pr_files_truncated=()

load_owner_pr_files() {
  local owner=$1
  [ -z "${pr_files_loaded[$owner]:-}" ] || return 0
  local listing rc=0 count=0 filename status
  listing=$(
    gh api "repos/${GH_REPO}/pulls/${owner}/files" --paginate \
      --jq '.[] | [.filename, .status] | @tsv'
  ) || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '%s\n' "$listing" >&2
    die "could not list files for pull request #${owner}; nothing was written. Re-run the job"
  fi
  while IFS=$'\t' read -r filename status || [ -n "$filename" ]; do
    [ -n "$filename" ] || continue
    count=$((count + 1))
    pr_file_status["${owner}:${filename}"]="$status"
  done <<<"$listing"
  pr_files_count[$owner]=$count
  local changed
  changed=$(gh pr view "$owner" --json changedFiles --jq .changedFiles) ||
    die "could not read changedFiles for pull request #${owner}; nothing was written. Re-run the job"
  [[ $changed =~ ^[0-9]+$ ]] ||
    die "pull request #${owner} reported changedFiles '${changed}', not a count; nothing was written. Re-run the job"
  if [ "$count" -eq 0 ]; then
    if [ "$changed" -gt 0 ]; then
      die "pull request #${owner} reports ${changed} changed files but the file listing was empty; nothing was written. Re-run the job"
    fi
  elif [ "$changed" -gt "$count" ]; then
    pr_files_truncated[$owner]=1
  elif [ "$count" -ge 3000 ]; then
    pr_files_truncated[$owner]=1
  fi
  pr_files_loaded[$owner]=1
}

owner_adds_path() {
  local owner=$1 path=$2 key="${1}:${2}" status
  load_owner_pr_files "$owner"
  status=${pr_file_status[$key]:-}
  if [ -n "${pr_files_truncated[$owner]:-}" ] && [ -z "$status" ]; then
    # Truncation hides whether the path is still added; keep the row (fail closed).
    return 0
  fi
  case $status in
  added | renamed | copied) return 0 ;;
  esac
  return 1
}

# Sets tip, base_tree and registry_old from the reservation branch.
load_registry() {
  tip=$(reservation_tip) ||
    die "could not read ${RESERVATION_REF}; nothing was written. Re-run the job"
  if [ -z "$tip" ]; then
    base_tree=""
    registry_old=""
    return 0
  fi
  git fetch --quiet --no-tags origin "refs/heads/${RESERVATION_REF}" >&2
  tip=$(git rev-parse FETCH_HEAD)
  git cat-file -e "${tip}:${REGISTRY_PATH}" 2>/dev/null ||
    die "branch '${RESERVATION_REF}' has no ${REGISTRY_PATH} at its tip, so it is not a reservation registry"
  registry_old=$(git show "${tip}:${REGISTRY_PATH}")
  base_tree=$(git rev-parse "${tip}^{tree}")
}

# ── Deciding ─────────────────────────────────────────────────────────────────

# Reads registry_old, drops the rows that protect nothing and adds this pull
# request's rows, leaving the result in registry_new. Fills conflicts (numbers
# taken elsewhere), added and released for the caller to report.
decide() {
  local line line_no=0 number path owner holder date extra state
  declare -A row_path_of=() row_pr_of=() row_date_of=()
  conflicts=()
  added=()
  released=()
  released_number_keys=()
  row_count=0

  while IFS= read -r line || [ -n "$line" ]; do
    line_no=$((line_no + 1))
    case $line in
    '' | '#'*) continue ;;
    esac
    IFS=$'\t' read -r number path owner date extra <<<"$line"
    if ! {
      [[ $number =~ ^[0-9]{3}$ ]] &&
        is_safe_adr_path "$path" &&
        [[ $owner =~ ^[0-9]+$ ]] &&
        [[ $date =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] &&
        [ -z "$extra" ]
    }; then
      die "${REGISTRY_PATH} line ${line_no} is malformed: ${line}"
    fi
    if [ -n "${row_pr_of[$number]:-}" ]; then
      die "${REGISTRY_PATH} has two rows for ADR ${number}"
    fi
    row_path_of["$number"]="$path"
    row_pr_of["$number"]="$owner"
    row_date_of["$number"]="$date"
  done <<<"$registry_old"

  # A row protects nothing once its number is on the base branch or its pull
  # request is no longer open. This pull request's rows are rebuilt below.
  for number in $(sorted "${!row_pr_of[@]}"); do
    owner=${row_pr_of[$number]}
    drop=false
    if [ "$owner" = "$PR_NUMBER" ]; then
      if [ -z "${mine_path_of[$number]:-}" ]; then
        released+=("${number} (#${PR_NUMBER} no longer adds it)")
        released_number_keys+=("$number")
        drop=true
      fi
    elif [ -n "${base_path_of[$number]:-}" ]; then
      released+=("${number} (now on ${BASE_REF})")
      released_number_keys+=("$number")
      drop=true
    else
      # A failed lookup must not read as "the number is free".
      state=$(gh pr view "$owner" --json state --jq .state) ||
        die "could not look up pull request #${owner}, which holds ADR ${number}; nothing was written. Re-run the job"
      if [ "$state" != "OPEN" ]; then
        released+=("${number} (#${owner} ${state})")
        released_number_keys+=("$number")
        drop=true
      elif ! owner_adds_path "$owner" "${row_path_of[$number]}"; then
        released+=("${number} (#${owner} no longer adds it)")
        released_number_keys+=("$number")
        drop=true
      fi
    fi
    if [ "$drop" = true ]; then
      unset "row_pr_of[$number]" "row_path_of[$number]" "row_date_of[$number]"
    fi
  done

  for number in $(sorted "${!mine_path_of[@]}"); do
    path=${mine_path_of[$number]}
    holder=${row_pr_of[$number]:-}
    if [ -n "${base_path_of[$number]:-}" ]; then
      conflicts+=("- ADR \`${number}\` is already on \`${BASE_REF}\` as \`${base_path_of[$number]}\`; this pull request adds \`${path}\`.")
    elif [ -n "$holder" ] && [ "$holder" != "$PR_NUMBER" ]; then
      conflicts+=("- ADR \`${number}\` is reserved by #${holder} (\`${row_path_of[$number]}\`); this pull request adds \`${path}\`.")
    fi
  done
  if ((${#conflicts[@]})); then
    return 0
  fi

  for number in $(sorted "${!mine_path_of[@]}"); do
    path=${mine_path_of[$number]}
    [ "${row_pr_of[$number]:-}" = "$PR_NUMBER" ] || added+=("$number")
    row_pr_of["$number"]="$PR_NUMBER"
    row_path_of["$number"]="$path"
    row_date_of["$number"]="${row_date_of[$number]:-$today}"
  done
  row_count=${#row_pr_of[@]}

  registry_new=$(
    cat <<'COMMENTS'
# ADR number reservations, written by the adr-management workflow. Do not edit by hand.
# One row per number claimed by an open pull request:
#   number<TAB>path of the ADR file that pull request adds<TAB>pull request<TAB>date reserved (UTC)
# A row is dropped when its number is on the base branch, when its pull request is no longer open,
# or when that pull request no longer adds the file.
COMMENTS
    if ((${#row_pr_of[@]})); then
      for number in $(sorted "${!row_pr_of[@]}"); do
        printf '%s\t%s\t%s\t%s\n' "$number" "${row_path_of[$number]}" "${row_pr_of[$number]}" "${row_date_of[$number]}"
      done
    fi
  )
}

# Prints the PR comment body that says which numbers are taken and by whom.
conflict_body() {
  printf 'These ADR numbers are already taken, so nothing was reserved:\n\n'
  printf '%s\n' "${conflicts[@]}"
  # shellcheck disable=SC2016 # Markdown backticks, literal
  printf '\nRename the file to a number that is free: not on `%s`, and not reserved by another open pull request (see `%s` on the `%s` branch).\n' \
    "$BASE_REF" "$REGISTRY_PATH" "$RESERVATION_REF"
}

report_conflict() {
  local body
  body=$(conflict_body)
  output "has_conflict=true"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    {
      printf 'message<<%s\n' "$OUTPUT_DELIM"
      printf '%s\n' "$body"
      printf '%s\n' "$OUTPUT_DELIM"
    } >>"$GITHUB_OUTPUT"
  fi
  printf 'ADR number conflict(s), nothing written:\n%s\n' "$body" >&2
  exit 1
}

# Builds the commit that replaces the registry with registry_new on top of
# tip, without touching the checkout or its index.
build_commit() {
  local blob tree commit subject body="" message index_dir index
  blob=$(printf '%s\n' "$registry_new" | git hash-object -w --stdin)
  index_dir=$(mktemp -d)
  index="$index_dir/index"
  if [ -n "$base_tree" ]; then
    GIT_INDEX_FILE="$index" git read-tree "$base_tree"
  else
    GIT_INDEX_FILE="$index" git read-tree --empty
  fi
  GIT_INDEX_FILE="$index" git update-index --add --cacheinfo "100644,${blob},${REGISTRY_PATH}"
  tree=$(GIT_INDEX_FILE="$index" git write-tree)
  rm -rf "$index_dir"

  if ((${#added[@]})); then
    subject="chore(docs): reserve ADR $(join "${added[@]}")"
    if [ -n "$PR_NUMBER" ]; then subject+=" for PR #${PR_NUMBER}"; fi
    if [ -n "$PR_URL" ]; then body="Related PR: ${PR_URL}"; fi
  elif ((${#released[@]})); then
    subject="chore(docs): release ADR $(join "${released[@]%% *}")"
  else
    subject="chore(docs): update ADR reservations"
  fi
  if ((${#released[@]})); then
    [ -z "$body" ] || body+=$'\n\n'
    body+="Released: $(join "${released[@]}")"
  fi
  message="$subject"
  if [ -n "$body" ]; then message+=$'\n\n'"$body"; fi
  if [ -n "$tip" ]; then
    commit=$(printf '%s\n' "$message" | git -c commit.gpgsign=false commit-tree "$tree" -p "$tip" -F -)
  else
    commit=$(printf '%s\n' "$message" | git -c commit.gpgsign=false commit-tree "$tree" -F -)
  fi
  printf '%s\n' "$commit"
}

# ── Claim ────────────────────────────────────────────────────────────────────

printf 'Reserving ADR numbers for PR #%s on %s (base %s)\n' "$PR_NUMBER" "$RESERVATION_REF" "$BASE_REF"
OUTPUT_DELIM="EOF_$(date +%s)_${RANDOM}"

attempt=0
while :; do
  attempt=$((attempt + 1))
  load_registry
  decide
  # Checked after the read and before anything is reported or written, so a
  # decision made for an older head is never the last one on record.
  moved=$(pr_head_moved)
  if [ -n "$moved" ]; then
    printf 'The pull request head moved on (%s to %s) while this run waited. The run for the newer head owns its reservation; nothing was written.\n' \
      "$checked_out_head" "$moved"
    output "has_conflict=false"
    output "stale=true"
    exit 0
  fi
  if ((${#conflicts[@]})); then
    report_conflict
  fi
  if [ "$registry_new" = "$registry_old" ] ||
    { [ -z "$tip" ] && [ "$row_count" -eq 0 ]; }; then
    printf 'The registry on %s is already up to date; nothing to push\n' "$RESERVATION_REF"
    break
  fi

  commit=$(build_commit)
  if push_output=$(git push origin "${commit}:refs/heads/${RESERVATION_REF}" 2>&1); then
    printf '%s\n' "$push_output"
    break
  fi
  # The push is fast-forward only, so a rejection means another run moved the
  # branch: read it again and decide again. A read that fails here must not
  # read as a moved branch.
  new_tip=$(reservation_tip) ||
    die "could not read ${RESERVATION_REF} after the refused push; nothing was written. Re-run the job"
  if [ "$new_tip" = "$tip" ]; then
    printf '%s\n' "$push_output" >&2
    die "could not push to ${RESERVATION_REF}"
  fi
  printf '%s\n' "$push_output"
  [ "$attempt" -lt "$MAX_ATTEMPTS" ] ||
    die "gave up after ${MAX_ATTEMPTS} attempts: another run keeps moving ${RESERVATION_REF}. Re-run the job"
  printf 'Another run moved %s; reading it again (%s of %s)\n' "$RESERVATION_REF" "$attempt" "$MAX_ATTEMPTS"
  sleep "$attempt"
done

output "has_conflict=false"
if ((${#mine_path_of[@]})); then
  # shellcheck disable=SC2046 # one number per line, split on purpose
  output "reserved_numbers=$(join $(sorted "${!mine_path_of[@]}"))"
fi
if ((${#released_number_keys[@]})); then
  # shellcheck disable=SC2046 # one number per line, split on purpose
  output "released_numbers=$(join $(sorted "${released_number_keys[@]}"))"
fi
