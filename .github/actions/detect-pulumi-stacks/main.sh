#!/usr/bin/env bash
set -euo pipefail

echo "🔍 Detecting Pulumi stacks..." >&2

# STACKS: optional comma-separated allow-list of stack names (e.g. "prod").
# Empty means every stack. A requested name that matches no stack, or a filter
# that leaves no stack at all, is an error: a run that covers nothing must not
# report green, and a typo must not silently drop a stack.
trim() {
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  printf '%s' "$v"
}
# Comma-delimited sets (",prod,stage,"), so membership is a plain string match
# and no bash-4 associative arrays or empty-array `set -u` traps are needed.
want=","
seen=","
if [[ -n ${STACKS:-} ]]; then
  IFS=',' read -ra STACK_LIST <<<"$STACKS"
  for s in "${STACK_LIST[@]}"; do
    s="$(trim "$s")"
    [[ -n $s && $want != *",$s,"* ]] && want="$want$s,"
  done
  if [[ $want == "," ]]; then
    echo "::error title=stacks filter empty::stacks='$STACKS' names no stack" >&2
    exit 1
  fi
fi

# Output JSON array of {project, stack} for all stacks
first=1
echo -n "["
# Find all directories that contain Pulumi.yaml files recursively
while IFS= read -r -d '' proj; do
  proj=$(dirname "$proj")
  # Remove ./ prefix if present for cleaner output
  proj_clean=${proj#./}

  # Check if project path matches any exclude pattern
  if [[ -n ${IGNORE_PROJECTS:-} ]]; then
    # Split by comma
    IFS=',' read -ra IGNORE_LIST <<<"$IGNORE_PROJECTS"
    for pattern in "${IGNORE_LIST[@]}"; do
      # Trim leading/trailing whitespace (bash parameter expansion)
      pattern="${pattern#"${pattern%%[![:space:]]*}"}"
      pattern="${pattern%"${pattern##*[![:space:]]}"}"
      # Check for exact match
      if [[ $proj_clean == "$pattern" ]]; then
        echo "Skipping ignored project: $proj_clean" >&2
        continue 2
      fi
    done
  fi

  for stackfile in "$proj"/Pulumi.*.yaml; do
    [ -e "$stackfile" ] || continue
    # Use shell parameter expansion to robustly extract stack name
    # from filename, e.g., Pulumi.prod.yaml -> prod
    filename=$(basename "$stackfile")
    temp=${filename#Pulumi.}
    stackname=${temp%.yaml}
    if [[ $want != "," ]]; then
      if [[ $want != *",$stackname,"* ]]; then
        echo "Skipping stack not in stacks filter: $proj_clean/$stackname" >&2
        continue
      fi
      [[ $seen == *",$stackname,"* ]] || seen="$seen$stackname,"
    fi
    if [ $first -eq 0 ]; then echo -n ", "; fi
    echo -n "{\"project\":\"$proj_clean\",\"stack\":\"$stackname\"}"
    first=0
  done
done < <(find . -name "Pulumi.yaml" -type f -print0)
echo "]"

if [[ $want != "," ]]; then
  missing=""
  IFS=',' read -ra WANT_LIST <<<"${want:1}"
  for s in "${WANT_LIST[@]}"; do
    [[ $seen == *",$s,"* ]] || missing="$missing $s"
  done
  if [[ -n $missing ]]; then
    echo "::error title=stacks filter matched nothing::no Pulumi stack named:$missing (stacks='$STACKS')" >&2
    exit 1
  fi
fi
