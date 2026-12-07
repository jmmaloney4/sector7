#!/usr/bin/env bash
# failure_diagnostics.sh RAW TITLE -> stdout: one GitHub `::error` annotation per error
# diagnostic in a `pulumi preview --json` document, for a preview that failed.
#
# The --diff display that main.sh shows does not render the program's diagnostics, so a
# program error (a throw inside an .apply, a failed nix eval) fails the job with no
# message at all (garden#3325). The JSON document carries them. Only severity `error`
# and the program's stderr (`info#err`, where a Node stack trace lands) are printed:
# the same messages a default `pulumi preview` display shows, nothing from state.
#
# exit: 0 if at least one diagnostic was printed, 1 otherwise (RAW unreadable, or no
# error diagnostic in it); the caller then says so instead of failing silently.
set -euo pipefail
jq -re --arg title "$2" '
  def annot: gsub("%"; "%25") | gsub("\r"; "%0D") | gsub("\n"; "%0A");
  def strip: gsub("<\\{%[^%]*%\\}>"; "") | gsub("\u001b\\[[0-9;?]*[@-~]"; "") | rtrimstr("\n");
  [ (.diagnostics // [])[]
    | select(type == "object" and (.severity == "error" or .severity == "info#err"))
    | (.message // "" | strings | strip) as $m
    | select($m != "")
    | "::error title=\($title)::\(if .urn then "\(.urn | split("::") | last): " else "" end)\($m[0:4000] | annot)"
  ] | .[0:50]
  | if length == 0 then error("no error diagnostics") else .[] end
' "$1" 2>/dev/null
