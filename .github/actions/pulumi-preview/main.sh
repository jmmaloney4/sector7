#!/usr/bin/env bash
set -euo pipefail

project="${PROJECT:?PROJECT is required}"
stack="${STACK:?STACK is required}"
safe_name_input="${SAFE_NAME_IN:-}"

safe_name="$safe_name_input"
if [[ -z $safe_name ]]; then
  safe_name="$project"
fi
safe_name="${safe_name//\//__}"

# Unset means off; an empty value is refused below, because the workflow's drift
# gate would read it as "not off".
drift_mode="${DRIFT_MODE-off}"
case "$drift_mode" in
off | code | live) ;;
*)
  echo "::error title=Invalid drift_mode::drift_mode must be off, code, or live, got '$drift_mode'" >&2
  exit 1
  ;;
esac

# live mode refreshes inside the preview, which reads real infrastructure and
# writes no state. Projects that cannot tolerate a refresh opt out by exact path.
refresh_args=()
if [[ $drift_mode == live ]]; then
  refresh_args=(--refresh)
  IFS=',' read -ra no_refresh <<<"${NO_REFRESH_PROJECTS:-}"
  for entry in "${no_refresh[@]}"; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    if [[ $entry == "$project" ]]; then
      refresh_args=()
      echo "Previewing $project without --refresh (drift_no_refresh_projects)" >&2
      break
    fi
  done
fi

export DEVSHELL_NO_MOTD=1
export DEVSHELL_NO_GREETING=1
export DEVSHELL_QUIET=1

mkdir -p previews ok

# The raw JSON document holds every output in plaintext, secrets included, so it stays
# outside previews/ (which is uploaded as an artifact) and is deleted on exit; previews/
# gets only its redacted derivative.
raw_dir=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/pulumi-preview.XXXXXX")
trap 'rm -rf "$raw_dir"' EXIT
raw_json="$raw_dir/${safe_name}.json"

# Human-readable diff output
set +e
nix develop .#ci-pulumi --command pulumi preview -C "$project" --stack "$stack" --non-interactive --diff "${refresh_args[@]}" | tee "previews/${safe_name}.txt"
preview_rc=${PIPESTATUS[0]}
set -e

# The --diff display does not render the program's diagnostics, so a failed preview
# says nothing about why (garden#3325: 14 stacks failed for weeks as "run bailed").
# Name the cause from a JSON preview, then fail with the original status.
if [[ $preview_rc -ne 0 ]]; then
  # No `,` or `:`: GitHub splits workflow-command properties on them.
  title="pulumi preview failed for $project ($stack)"
  nix develop .#ci-pulumi --command pulumi preview -C "$project" --stack "$stack" --non-interactive --json "${refresh_args[@]}" >"$raw_json" || true
  if ! nix develop .#ci-pulumi --command bash "$GITHUB_ACTION_PATH/failure_diagnostics.sh" "$raw_json" "$title"; then
    echo "::error title=$title::the preview exited $preview_rc and reported no error diagnostic; rerun it with --logflow -v=5 (never -v=9, which prints secrets)"
  fi
  exit "$preview_rc"
fi

# Optional JSON, tolerate failure to keep previews robust.
if nix develop .#ci-pulumi --command pulumi preview -C "$project" --stack "$stack" --non-interactive --json "${refresh_args[@]}" >"$raw_json"; then
  :
else
  echo "JSON preview failed or unsupported; continuing with text preview only" >&2
fi
if ! nix develop .#ci-pulumi --command bash "$GITHUB_ACTION_PATH/redact_preview.sh" "$raw_json" >"previews/${safe_name}.json"; then
  rm -f "previews/${safe_name}.json"
  # jq is required by the workflow's ci-pulumi check; this fires only on an unreadable preview.
  echo "::warning title=No JSON preview uploaded::the JSON preview of $project/$stack is not a readable preview document; drift for it counts unknown" >&2
fi
rm -rf "$raw_dir"

# Render a markdown summary suitable for PR comments
bash "$GITHUB_ACTION_PATH/render_preview_summary.sh" "$project" "$stack" "$safe_name" >stage-preview-summary.md || true

# Count the changes and emit OK marker. An unreadable count is `unknown`, never
# `clean`: the drift check must not pass because the JSON preview failed.
change_count=$(nix develop .#ci-pulumi --command bash "$GITHUB_ACTION_PATH/count_changes.sh" "previews/${safe_name}.json" || true)
has_changes=false
if [[ ! $change_count =~ ^[0-9]+$ ]]; then
  change_count=""
  drift_status=unknown
elif [[ $change_count -eq 0 ]]; then
  drift_status=clean
else
  drift_status=drift
  has_changes=true
fi
echo "drift_status=$drift_status" >>"$GITHUB_OUTPUT"
echo "change_count=$change_count" >>"$GITHUB_OUTPUT"

echo "has_changes=$has_changes" >>"$GITHUB_OUTPUT"

# Always create an OK marker on successful preview run of this action
nix develop .#ci-pulumi --command jq -n --arg project "$project" --arg stack "$stack" --arg has_changes "$has_changes" \
  '{project:$project, stack:$stack, has_changes: ($has_changes=="true")}' >"ok/${safe_name}.json"
