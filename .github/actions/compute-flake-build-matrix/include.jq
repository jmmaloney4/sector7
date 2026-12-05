# Build the matrix include array from the annotated outputs (main.sh's first jq).
# Input : array of {attr, category, system, name, flake_attr, cached, is_image, ci_skip, runner}
# Output: uncached buildable outputs, plus images, as {category, system, name, flake_attr,
#         store_path} (+ is_image) and, only when `meta.ci.runner` is set, `runs_on`: the runner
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

map(. as $e | . + {runs_on: (try (.runner | runs_on) catch error("\($e.attr): \(.)"))})
| map(select(.ci_skip != true and (.cached == false or .is_image == true)))
| map(select((.category | test("^(packages|checks)$")) or .is_image == true))
# store_path is what affected-filter.sh and warm-gate.sh key on: an entry without one
# would silently disable both, so it is an error naming the attr, like a bad runner.
| map({category, system, name, flake_attr,
       store_path: (if (.store_path | type) == "string" and .store_path != ""
                    then .store_path
                    else error("\(.attr): missing store_path") end)}
      + (if .is_image then {is_image: .is_image} else {} end)
      + (if .runs_on != null then {runs_on: .runs_on} else {} end))
