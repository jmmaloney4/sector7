#!/usr/bin/env bash
# Leave the targets only main's run builds to main (meta.ci.gate == "main", e.g. zeus's
# mainOnly checks). A PR run need not build them; push and dispatch runs do.
#
# stdin : the detect include array (JSON); entries may carry gate: "main" (include.jq).
# env   : LEAVE_MAIN_ONLY  "true" drops every gate == "main" entry; "false" (or unset) is
#                          the identity. Anything else is an error: a typo must not
#                          silently build or drop.
# stdout: the include array, in the same order.
# stderr: "left to main: <category>.<name>, ..." (or "left to main: none"), when true.
set -euo pipefail

matrix=$(cat)
case "${LEAVE_MAIN_ONLY:-false}" in
true)
  jq -c 'map(select(.gate != "main"))' <<<"$matrix"
  left=$(jq -r '[.[] | select(.gate == "main") | "\(.category).\(.name)"] | if length == 0 then "none" else join(", ") end' <<<"$matrix")
  echo "left to main: $left" >&2
  ;;
false) jq -c . <<<"$matrix" ;;
*)
  echo "main-only filter: LEAVE_MAIN_ONLY must be true or false, got '${LEAVE_MAIN_ONLY}'" >&2
  exit 1
  ;;
esac
