#!/usr/bin/env bash
# Asserts the lanes of the jobs that need no build capacity (sector7#604):
#   - nix.yml's `✅ nix gate` has its own `gate-runs-on` input, defaulting to a light
#     runner, and runs on it (falling back to priority-runs-on, then runs-on);
#   - the gate still runs `if: always()`: `!cancelled()` would skip it on a canceled
#     head, and a skipped required check counts as passed;
#   - pulumi.yml's drift-issues job has `drift-issues-runs-on`, light by default.
# Reads the workflow files only; no GitHub, no Nix. The mutations at the end are the
# negative controls: each breaks one property and the assertions must notice.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
nix_yml="${NIX_WORKFLOW:-${here}/nix.yml}"
pulumi_yml="${PULUMI_WORKFLOW:-${here}/pulumi.yml}"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# The text of a top-level job (from `  <job>:` to the next two-space key).
job_block() { # file job
  awk -v job="$2" '
    $0 ~ "^  " job ":$" { on = 1; print; next }
    on && /^  [A-Za-z0-9_-]+:$/ { exit }
    on { print }
  ' "$1"
}
# The text of one `workflow_call` input (from `      <name>:` to the next input).
input_block() { # file name
  awk -v name="$2" '
    $0 ~ "^      " name ":$" { on = 1; print; next }
    on && /^      [A-Za-z0-9_-]+:$/ { exit }
    on && /^  [A-Za-z0-9_-]+:/ { exit }
    on { print }
  ' "$1"
}

check_nix() { # file
  local f="$1" gate inp
  inp="$(input_block "${f}" gate-runs-on)"
  [[ -n ${inp} ]] || {
    echo "nix.yml has no gate-runs-on input"
    return 1
  }
  [[ ${inp} == *"default: '[\"self-hosted\",\"light\"]'"* ]] || {
    echo "gate-runs-on does not default to a light runner"
    return 1
  }
  gate="$(job_block "${f}" gate)"
  [[ -n ${gate} ]] || {
    echo "nix.yml has no gate job"
    return 1
  }
  grep -qE '^    runs-on: .*inputs\.gate-runs-on' <<<"${gate}" || {
    echo "the gate does not run on gate-runs-on"
    return 1
  }
  grep -qF 'inputs.gate-runs-on || inputs.priority-runs-on || inputs.runs-on' <<<"${gate}" || {
    echo "the gate lacks the priority-runs-on / runs-on fallback"
    return 1
  }
  grep -qE '^    if: \$\{\{ always\(\) \}\}$' <<<"${gate}" || {
    echo "the gate is not 'if: always()'"
    return 1
  }
  if grep -qE '^    if: .*cancelled\(\)' <<<"${gate}"; then
    echo "the gate uses !cancelled()"
    return 1
  fi
  return 0
}
check_pulumi() { # file
  local f="$1" j inp
  inp="$(input_block "${f}" drift-issues-runs-on)"
  [[ -n ${inp} ]] || {
    echo "pulumi.yml has no drift-issues-runs-on input"
    return 1
  }
  [[ ${inp} == *"default: '[\"self-hosted\",\"light\"]'"* ]] || {
    echo "drift-issues-runs-on does not default to a light runner"
    return 1
  }
  j="$(job_block "${f}" drift-issues)"
  grep -qE '^    runs-on: .*inputs\.drift-issues-runs-on' <<<"${j}" || {
    echo "drift-issues does not run on drift-issues-runs-on"
    return 1
  }
  return 0
}

[[ -f ${nix_yml} && -f ${pulumi_yml} ]] || fail "workflow files not found"
msg="$(check_nix "${nix_yml}")" || fail "${msg}"
msg="$(check_pulumi "${pulumi_yml}")" || fail "${msg}"

# Negative controls: each mutation must be refused by the matching check.
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
refuses() { # label file check
  if msg="$("$3" "$2")"; then fail "negative control '$1': the check passed a broken file"; fi
}
mutate() { # out from to  (the first occurrence in the file named by $SRC)
  python3 - "$SRC" "$1" "$2" "$3" <<'PY'
import sys
src, out, a, b = sys.argv[1:]
s = open(src).read()
if a not in s:
    sys.exit("mutation anchor missing: " + a)
open(out, "w").write(s.replace(a, b))
PY
}

SRC="${nix_yml}"
mutate "${work}/cancelled.yml" '    if: ${{ always() }}
    needs: [detect,' '    if: ${{ !cancelled() }}
    needs: [detect,'
refuses "!cancelled()" "${work}/cancelled.yml" check_nix
mutate "${work}/heavy-default.yml" "default: '[\"self-hosted\",\"light\"]'" "default: '[\"self-hosted\",\"heavy\"]'"
refuses "heavy default" "${work}/heavy-default.yml" check_nix
mutate "${work}/old-runs-on.yml" "inputs.gate-runs-on || " ""
refuses "gate back on priority-runs-on" "${work}/old-runs-on.yml" check_nix

SRC="${pulumi_yml}"
mutate "${work}/drift-heavy.yml" "inputs.drift-issues-runs-on || inputs.runs-on" "inputs.runs-on"
refuses "drift-issues back on runs-on" "${work}/drift-heavy.yml" check_pulumi

echo "gate-lane: all cases passed"
