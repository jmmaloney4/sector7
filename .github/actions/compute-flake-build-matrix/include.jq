# Build the matrix include array from the annotated outputs (main.sh's first jq).
# Input : array of {attr, category, system, name, flake_attr, cached, is_image, ci_skip, runner}
# Output: uncached buildable outputs, plus images, as {category, system, name, flake_attr,
#         store_path} (+ drv_path, + is_image) and, only when `meta.ci.runner` is set, `runs_on`: the runner
#         labels as a JSON array string, ready for `fromJson` in nix.yml.
#
# meta.ci.runner is a string (one label -> [s]) or a non-empty list of non-empty
# strings (used verbatim). Anything else is an error naming the attr: a typo must not
# fall back to the default runner. Checked on every output, cached or not.
def runs_on:
  . as $r
  | if $r == null then null
    elif ($r | type) == "string" and $r != "" then [$r] | tojson
    elif ($r | type) == "array" and ($r | length) > 0
         and ($r | all(type == "string" and . != "")) then $r | tojson
    else error("invalid meta.ci.runner (want a non-empty string or non-empty list of non-empty strings): \($r | tojson)")
    end;

# meta.ci.gate is absent/null or the string "main" (a target only main's run builds; see
# main-only-filter.sh). Anything else is an error naming the attr: a typo must neither
# silently build nor silently drop. Checked on every output, cached or not.
def gate:
  . as $g
  | if $g == null or $g == "main" then $g
    else error("invalid meta.ci.gate (want \"main\"): \($g | tojson)") end;

map(. as $e | . + {runs_on: (try (.runner | runs_on) catch error("\($e.attr): \(.)")),
                   gate: (try (.ci_gate | gate) catch error("\($e.attr): \(.)"))})
| map(select(.ci_skip != true and (.cached == false or .is_image == true)))
| map(select((.category | test("^(packages|checks)$")) or .is_image == true))
# store_path is what affected-filter.sh and warm-gate.sh key on: an entry without one
# would silently disable both, so it is an error naming the attr, like a bad runner.
| map({category, system, name, flake_attr,
       store_path: (if (.store_path | type) == "string" and .store_path != ""
                    then .store_path
                    else error("\(.attr): missing store_path") end)}
      # The derivation, so a build job builds it instead of evaluating the flake again
      # (ADR 079 Decision 4). Absent when nix-eval-jobs gave none: the build job then
      # falls back to evaluating.
      + (if (.drv_path | type) == "string" and .drv_path != "" then {drv_path} else {} end)
      + (if .is_image then {is_image: .is_image} else {} end)
      + (if .runs_on != null then {runs_on: .runs_on} else {} end)
      + (if .gate != null then {gate: .gate} else {} end))
# One job per out path (zeus#7194). Two attrs can name the same derivation (zeus's
# checks.docs-site is packages.docs-html); each became its own job, the two raced on
# the host daemon's build lock, then pushed the same large path to attic at once
# (zeus run 49004248262: upload-path connection timeouts, a 46 min hang). Keep one
# entry per store_path, preferring `checks` and then the lowest flake_attr, in input
# order. The dropped twins' "<category>.<name>" go in `aliases`, which build-first and
# solo patterns also match, so naming either twin keeps working. A runner hint on any
# twin carries over; twins with different hints are an error naming both, since one
# job cannot honor two. Images are exempt: each is its own push target.
| to_entries
| (map(select(.value.is_image != true))
   | group_by(.value.store_path)
   | map(sort_by([(if .value.category == "checks" then 0 else 1 end), .value.flake_attr])
         | (map(.value.runs_on | select(. != null)) | unique) as $hints
         | if ($hints | length) > 1
           then error("\(map(.value.flake_attr) | join(", ")) share \(.[0].value.store_path) but carry different meta.ci.runner hints: \($hints | map(tostring) | join(", "))")
           else .[0] + {value: ((.[0].value | del(.gate))
                  + (if ($hints | length) == 1 then {runs_on: $hints[0]} else {} end)
                  # main-only only when every twin is: an unmarked twin still needs the build
                  + (if all(.[]; .value.gate == "main") then {gate: "main"} else {} end)
                  + (if length > 1 then {aliases: (.[1:] | map("\(.value.category).\(.value.name)"))} else {} end))}
           end)
  ) + map(select(.value.is_image == true))
| sort_by(.key)
| map(.value)
