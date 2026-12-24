# Annotate nix-eval-jobs output (main.sh's first jq; run with -s --arg system).
# Input : the JSON lines nix-eval-jobs --check-cache-status --meta prints.
# Output: [{attr, category, system, name, flake_attr, cached, store_path, drv_path,
#           is_image, ci_skip, runner}], the input of include.jq. A file rather than inline in
# main.sh so test-pipeline.sh runs the same program (sector7: store_path reach).
map(select(type == "object" and .attr != null))
| map(
    (.attr | split(".")) as $parts
    | ($parts[1:] | join(".")) as $name
    | {
      attr: .attr,
      category: ($parts[0] // "unknown"),
      system:   $system,
      name:     ($name // "default"),
      flake_attr: (".#" + $parts[0] + "." + $system + "." + $name),
      cached: ((.cacheStatus == "cached") or (.cacheStatus == "local") or (.isCached == true)),
      store_path: (.outputs.out // (.drvPath // "unknown")),
      # the derivation itself, for build jobs to build without evaluating (seven#1682)
      drv_path: (.drvPath // null),
      is_image: (($parts[-1] // "") | endswith("-image")) // false,
      ci_skip: ((.meta.ci.skip? == true) // false),
      # not `// null`: that would turn a `false` hint into "unset" instead of an error
      runner: ((.meta.ci? | if type == "object" and has("runner") then .runner else null end))
    }
  )
