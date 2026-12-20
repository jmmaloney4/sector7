#!/usr/bin/env bash
# Holds workflow files to the step eager-checkout replaced (cavinsresearch/zeus#7549):
# no step that uses actions/checkout has a `path` input of .sector7, and the files use
# one commit of eager-checkout, by its full SHA. Each refusal names its file and line.
#
# Usage: check-workflows.sh <workflow file or directory of them>...
set -euo pipefail

files=()
for arg in "$@"; do
  if [ -d "${arg}" ]; then
    while IFS= read -r file; do files+=("${file}"); done < <(find "${arg}" -type f \( -name '*.yml' -o -name '*.yaml' \) | LC_ALL=C sort)
  else
    files+=("${arg}")
  fi
done
[ "${#files[@]}" -gt 0 ] || {
  echo "check-workflows: no workflow files were given" >&2
  exit 2
}

status=0

# A step is a list item: from its `- ` line to the next line in that column or one
# further left. Every line of the step is read, wherever the input sits in it; a
# comment line is not read.
for file in "${files[@]}"; do
  awk '
    function first(line) { return match(line, /[^ ]/) }
    # A line that continues or ends a step; a blank line or a comment does neither.
    function solid(line) { return first(line) && substr(line, first(line), 1) != "#" }
    # The list item a `uses:` line of column `key` belongs to.
    function item(n, key) { return text[n] ~ /^ *- / && first(text[n]) < key }
    BEGIN { quoted = "[\"" sprintf("%c", 39) "]?" }
    {
      text[FNR] = $0
      if (solid($0) && $0 ~ ("uses: *" quoted "actions/checkout@")) uses[++count] = FNR
    }
    END {
      for (u = 1; u <= count; u++) {
        line = uses[u]
        start = line
        while (start > 0 && !item(start, match(text[line], /uses:/))) start--
        if (start == 0) {
          printf "%s:%d: no list item holds this uses line\n", FILENAME, line
          bad = 1
          continue
        }
        end = line + 1
        while (end <= FNR && !(solid(text[end]) && first(text[end]) <= first(text[start]))) end++
        for (k = start; k < end; k++) {
          if (solid(text[k]) && text[k] ~ "(^|[ {,])path: *" quoted "(\\./)?\\.sector7/?" quoted "([,} ]|$)") {
            printf "%s:%d: actions/checkout checks sector7 out at .sector7, which leaves its blobs to a lazy fetch. eager-checkout is that step now (cavinsresearch/zeus#7549)\n", FILENAME, k
            bad = 1
          }
        }
      }
      exit bad
    }
  ' "$file" 1>&2 || status=1
done

# Every use of the action names the same commit, by its full SHA: the first pin each
# `uses:` line holds, so neither a comment line nor a trailing comment is a second one.
uses="$(awk '/uses:/ && !/^[[:space:]]*#/ && match($0, /eager-checkout@[^[:space:]]*/) { print substr($0, RSTART, RLENGTH) }' "${files[@]}")"
pins="$(printf '%s\n' "${uses}" | LC_ALL=C sort -u)"
[[ ${pins} =~ ^eager-checkout@[0-9a-f]{40}$ ]] || {
  echo "the workflows must use one commit of eager-checkout, by its full SHA; found: ${pins:-nothing}" >&2
  status=1
}
exit "${status}"
