# Annotate nix-eval-jobs output (main.sh's first jq; run with -s --arg system).
# Input : the JSON lines nix-eval-jobs --check-cache-status --meta prints.
# Output: [{attr, category, system, name, flake_attr, cached, store_path, drv_path, error,
#           is_image, ci_skip, runner, ci_gate}], the input of include.jq. A file rather than inline in
# main.sh so test-pipeline.sh runs the same program (sector7: store_path reach).
#
# An output nix-eval-jobs could not evaluate (a worker killed over --max-memory-size, an
# error thrown while evaluating) arrives as {attr, error}: no drvPath, no outputs, no
# cacheStatus. It is "unevaluated" and gets a store_path of its own, "unevaluated:" plus
# its flake_attr, never a shared placeholder: include.jq keeps one job per store_path, and
# a shared one merged every failed output into the first, whose job then built only
# itself (sector7#588). The value is not a path, so the affected filter (which compares
# against real out paths) can never find it unchanged, and it is never cached.
map(select(type == "object" and .attr != null))
| map(
    (.attr | split(".")) as $parts
    | ((.error != null) or ((.outputs.out // .drvPath) == null)) as $unevaluated
    | ($parts[1:] | join(".")) as $name
    | {
      attr: .attr,
      category: ($parts[0] // "unknown"),
      system:   $system,
      name:     (if $name == "" then "default" else $name end),
      flake_attr: (".#" + $parts[0] + "." + $system + (if $name == "" then "" else "." + $name end)),
      cached: ((.cacheStatus == "cached") or (.cacheStatus == "local") or (.isCached == true)) and ($unevaluated | not),
      store_path: (if $unevaluated
                   then "unevaluated:.#" + $parts[0] + "." + $system + "." + ($parts[1:] | join("."))
                   else (.outputs.out // .drvPath) end),
      # the derivation itself, for build jobs to build without evaluating (seven#1682);
      # none for an unevaluated output, so its job evaluates it (sector7#588)
      drv_path: (if $unevaluated then null else (.drvPath // null) end),
      unevaluated: $unevaluated,
      error: (.error // null),
      is_image: (($parts[-1] // "") | endswith("-image")) // false,
      ci_skip: ((.meta.ci.skip? == true) // false),
      # not `// null`: that would turn a `false` hint into "unset" instead of an error
      runner: ((.meta.ci? | if type == "object" and has("runner") then .runner else null end)),
      # meta.ci.gate, validated in include.jq (null or "main")
      ci_gate: ((.meta.ci? | if type == "object" and has("gate") then .gate else null end))
    }
  )
