#!/usr/bin/env bash
# redact_preview.sh RAW -> stdout: the part of a `pulumi preview --json` document that is
# safe to upload: `changeSummary` and each step's `op` and `urn`, nothing else.
#
# The raw document must never leave the runner. Its steps carry oldState/newState with
# every output in plaintext, secrets included (a StackReference read step holds the
# referenced stack's secret outputs, kubeconfigs with private keys among them). This
# is an allowlist, so a field Pulumi adds later is dropped, not leaked.
#
# exit: non-zero if RAW is not a JSON object; the caller then uploads no JSON at all.
set -euo pipefail
jq -ce '
  if type != "object" then error("not a preview object") else . end
  | {
      changeSummary: (.changeSummary | if type == "object" then with_entries(select(.value | type == "number")) else null end),
      steps: (.steps | if type == "array" then map(select(type == "object") | {op: (.op | strings), urn: (.urn | strings)}) else null end)
    }
  | with_entries(select(.value != null))
' "$1"
