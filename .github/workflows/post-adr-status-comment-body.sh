#!/usr/bin/env bash
# Builds the sticky ADR status comment body. Source from post-adr-status-comment.sh
# and tests. Uses: ADR_GLOB, HAS_CONFLICT, CHECK_OUTCOME, HAS_TOUCHED_ADRS,
# RESERVATION_REF, BASE_REF, RESERVE_OUTCOME, RESERVE_STALE, RESERVE_MESSAGE,
# RESERVED_NUMBERS, RELEASED_NUMBERS.
build_adr_status_body() {
  local MARKER="<!-- adr-status-bot -->"
  local body=""

  if [ "${HAS_CONFLICT:-}" = "true" ]; then
    body="${MARKER}
**ADR conflict check failed.** Duplicate ADR numbers were detected (full-tree audit of \`${ADR_GLOB}\`). See the conflict comment above for details."
  elif [ "${CHECK_OUTCOME:-success}" != "success" ]; then
    body="${MARKER}
**ADR check did not finish.** A step before the conflict check failed, so no number was checked; see the job log"
  elif [ "${RESERVE_OUTCOME:-}" = "failure" ]; then
    body="${MARKER}
**ADR number reservation failed.** Nothing was written to \`${RESERVATION_REF}\`.

${RESERVE_MESSAGE:-See the job log for details.}"
  elif [ "${RESERVE_STALE:-}" = "true" ]; then
    body="${MARKER}
**ADR number reservation skipped.** This run is for a head the pull request has moved past; the run for the current head owns the reservation."
  elif [ -n "${RESERVED_NUMBERS:-}" ]; then
    body="${MARKER}
**ADR conflict check passed.** No duplicate ADR numbers detected (full-tree audit of \`${ADR_GLOB}\`). Reserved ADR number(s) ${RESERVED_NUMBERS} for this pull request on \`${RESERVATION_REF}\`; \`${BASE_REF}\` was not written."
    if [ -n "${RELEASED_NUMBERS:-}" ]; then
      body="${body} Released previously reserved ADR number(s) ${RELEASED_NUMBERS} from \`${RESERVATION_REF:-adr-reservations}\`."
    fi
  elif [ "${HAS_TOUCHED_ADRS:-}" = "true" ]; then
    body="${MARKER}
**ADR conflict check passed.** No duplicate ADR numbers detected (full-tree audit of \`${ADR_GLOB}\`)."
    if [ -n "${RELEASED_NUMBERS:-}" ]; then
      body="${body} Released previously reserved ADR number(s) ${RELEASED_NUMBERS} from \`${RESERVATION_REF:-adr-reservations}\`."
    fi
  else
    body="${MARKER}
**ADR conflict check ran.** No new or modified ADR files detected in this PR; full-tree audit of \`${ADR_GLOB}\` passed with no conflicts."
    if [ -n "${RELEASED_NUMBERS:-}" ]; then
      body="${body} Released previously reserved ADR number(s) ${RELEASED_NUMBERS} from \`${RESERVATION_REF:-adr-reservations}\`."
    fi
  fi
  printf '%s' "$body"
}
