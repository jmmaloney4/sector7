{
  inputs = {
    ### Primary — jackpkgs owns the pin versions ###
    jackpkgs.url = "github:jmmaloney4/jackpkgs";

    ### Follow jackpkgs inputs wherever we also declare them ###
    nixpkgs.follows = "jackpkgs/nixpkgs"; # https://github.com/NixOS/nixpkgs/issues/483584
    flake-parts.follows = "jackpkgs/flake-parts";
    systems.follows = "jackpkgs/systems";
  };

  outputs = {
    self,
    nixpkgs,
    jackpkgs,
    flake-parts,
    systems,
  } @ inputs:
    flake-parts.lib.mkFlake {inherit inputs;} ({
      withSystem,
      inputs,
      ...
    }: {
      systems = import systems;
      imports = [
        jackpkgs.flakeModules.default
      ];

      jackpkgs.projectRoot = ./.;
      jackpkgs.nodejs = {
        enable = true;
        pnpmDepsHash = "sha256-iN3u8uyngxzQ59Znd2V9fSR3uPZoTveVLNn8UaLWGi4=";
        projectRoot = ./.;
      };
      jackpkgs.checks.typescript.tsc.enable = true;
      jackpkgs.checks.vitest.enable = true;
      jackpkgs.pulumi.enable = false;

      perSystem = {
        config,
        self',
        inputs',
        pkgs,
        system,
        lib,
        ...
      }: let
        renovateConfigFiles = [
          ".github/renovate.json5"
          "renovate/all.json"
          "renovate/default.json"
          "renovate/docker-images.json"
          "renovate/lock-maintenance.json"
          "renovate/major-updates.json"
          "renovate/minor-patch-automerge.json"
          "renovate/nix.json"
          "renovate/pulumi.json"
          "renovate/sector7-release-tarballs.json"
          "renovate/security.json"
          "renovate/yaml-manifests.json"
        ];

        renovateConfigPaths = map (path: "${self.outPath}/${path}") renovateConfigFiles;

        # Single source of truth for packages.pulumi-resource-sector7 AND
        # checks.provider-version-stamped, so the two can never desync — the
        # exact failure mode (a build path deriving the version one way, a
        # check asserting it a different way) that let v0.20.2 ship reporting
        # itself as "dev".
        providerVersion =
          (builtins.fromJSON (builtins.readFile ./packages/sector7/package.json)).version;
      in {
        jackpkgs.just.cut = {
          enable = true;
          files = [
            {
              type = "npm";
              path = "packages/sector7/package.json";
            }
            {
              type = "npm";
              path = "package.json";
            }
          ];
          commitMessage = "release: bump sector7 to {version}";
        };

        # jackpkgs' adr-conflict-check hook defaults to docs/internal/decisions;
        # this repo has always kept its ADRs in docs/internal/designs.
        jackpkgs.pre-commit.adr.directory = "docs/internal/designs";

        pre-commit.settings.hooks.mypy.enable = lib.mkForce false;
        pre-commit.settings.hooks.tsc.enable = lib.mkForce false;

        # The shared pre-push pytest hook runs `<package>/bin/pytest`, and its
        # default package (python3-3.14.7) has no bin/pytest. sector7 has no
        # Python tests either, so even a real pytest exits 5 ("no tests
        # collected"). Give the hook a pytest that counts that as a pass
        # (jmmaloney4/jackpkgs#575; remove once that is fixed).
        jackpkgs.pre-commit.python.pytest.package = pkgs.writeShellScriptBin "pytest" ''
          ${pkgs.python3.withPackages (ps: [ps.pytest])}/bin/pytest "$@"
          rc=$?
          if [ "$rc" -eq 5 ]; then
            echo "pytest: no tests collected; sector7 has no Python tests (jmmaloney4/jackpkgs#575)"
            exit 0
          fi
          exit "$rc"
        '';

        checks.renovate-config = pkgs.runCommand "renovate-config" {} ''
          cd ${self.outPath}
          for config in ${lib.concatMapStringsSep " " lib.escapeShellArg renovateConfigPaths}; do
            RENOVATE_CONFIG_FILE="$config" ${lib.getExe' pkgs.renovate "renovate-config-validator"} --strict
          done
          touch "$out"
        '';
        # The Pulumi resource provider (provider/), which replaces sector7's
        # dynamic providers. jackpkgs also packages this via nvfetcher for
        # downstream consumers; exposing it here means sector7's own CI builds
        # it on every PR (compute-flake-build-matrix selects packages.*), so Go
        # breakage surfaces in this repo rather than in jackpkgs.
        packages.pulumi-resource-sector7 = pkgs.buildGoModule {
          pname = "pulumi-resource-sector7";
          version = providerVersion;
          src = ./.;
          modRoot = "provider";
          # Maintained hash rather than a committed provider/vendor/: vendoring
          # this tree is 83 MB / 6518 files (client-go + the Pulumi SDK), which
          # would roughly triple the repo. A stale hash reds this repo's CI,
          # never a consumer's.
          vendorHash = "sha256-adPj7OzCL1KmLP5pfoGWhet7SLa5tCgzTC1Pm2BnbGA=";
          subPackages = ["cmd/pulumi-resource-sector7"];
          meta.mainProgram = "pulumi-resource-sector7";
          # provider/version/version.go defaults Version to "dev" precisely so
          # a build that forgets this line fails LOUDLY rather than silently
          # shipping a plugin that reports itself as "dev" to the Pulumi
          # engine. It does exactly that: "dev" is not valid semver, so
          # EVERY operation against EVERY resource this provider owns fails
          # at the provider-handshake step, before any real diffing even
          # starts — found in production via `pulumi preview` on litellm/prod
          # after v0.20.2 was already released and consumed downstream.
          #
          # checks.provider-version-stamped below asserts the built binary
          # actually reports providerVersion, not just that this line exists.
          ldflags = ["-X" "github.com/jmmaloney4/sector7/provider/version.Version=${providerVersion}"];
        };

        # Asserts the plugin binary's SELF-REPORTED version — not just that an
        # ldflags line exists in this file, which regressing to `dev` would
        # leave syntactically present but silently wrong (e.g. a typo'd
        # package path that Go accepts silently without ever linking against
        # the real `version.Version` symbol).
        #
        # `pulumi package get-schema <bin>` is the right tool for this, not a
        # `strings`/grep scan of the binary: Go's `-ldflags -X` stores the
        # string with no guaranteed null-byte boundary before it, so a raw
        # byte-run scanner can merge it with adjacent binary data (observed:
        # the actually-correct value showed up as "L0.20.2", an unrelated
        # preceding byte glued onto the front — this exact version number ALSO
        # coincidentally collides with an unrelated vendored dependency's own
        # pinned version string elsewhere in the binary, `go-openapi/jsonref-
        # erence@v0.20.2`, so even a substring match would have given a false
        # pass). `get-schema` sidesteps all of that: it drives the binary
        # through its real plugin-info path and hands back a JSON `version`
        # field with no ambiguity about string boundaries — confirmed this
        # reports literally `"version": "dev"` against the broken binary that
        # failed on litellm/prod, before this fix.
        checks.provider-version-stamped =
          pkgs.runCommand "provider-version-stamped" {
            nativeBuildInputs = [pkgs.pulumi-bin pkgs.jq];
            # Passed through the environment, not string-interpolated into the
            # script, so nothing about the value's content — however it is
            # ever derived in the future — is interpreted by the shell.
            want = providerVersion;
          } ''
            set -euo pipefail
            bin=${config.packages.pulumi-resource-sector7}/bin/pulumi-resource-sector7
            got=$(pulumi package get-schema "$bin" | jq -r .version)
            if [ "$got" != "$want" ]; then
              echo "plugin reports version '$got' via get-schema, expected '$want' —" \
                   "ldflags did not stamp the binary. This is exactly the bug that made" \
                   "every operation on every sector7 resource fail on litellm/prod." >&2
              exit 1
            fi
            touch $out
          '';

        # `go test ./...` across every resource package.
        #
        # A separate derivation because the package above sets
        # subPackages = ["cmd/..."], which also scopes buildGoModule's
        # checkPhase — so building the plugin proves it COMPILES and nothing
        # more. These tests are the entire safety argument for retyping
        # resources that own six live LiteLLM credentials and thirteen Attic
        # host tokens, so they have to run somewhere CI can see them.
        #
        # compute-flake-build-matrix selects checks.* as well as packages.*
        # (.github/actions/compute-flake-build-matrix/select.nix), so this runs
        # on every PR with no workflow change.
        checks.provider-go-test = pkgs.buildGoModule {
          pname = "provider-go-test";
          inherit (config.packages.pulumi-resource-sector7) version src modRoot vendorHash;
          # -race catches the class of bug that has already bitten this
          # provider twice during the port: a shared map in the port-forward
          # transport, and an append from the test server's goroutine.
          buildPhase = ''
            runHook preBuild
            # treefmt has no Go formatter wired up, so gofmt drift reaches main
            # unchallenged — it already has once.
            # vendor/ is materialized by buildGoModule and is not ours.
            unformatted=$(gofmt -l . | grep -v '^vendor/' || true)
            if [ -n "$unformatted" ]; then
              echo "gofmt would rewrite:" >&2
              echo "$unformatted" >&2
              exit 1
            fi
            go test -race ./...
            runHook postBuild
          '';
          installPhase = "touch $out";
          # Nothing is installed, so there is no binary to strip or fix up.
          dontStrip = true;
          dontFixup = true;
        };

        # Skip-path coverage for the opt-in niks3 GHA helpers. Does not contact
        # niks3-test; live push is a follow-up once a token is on the runner.
        checks.gha-niks3-helpers =
          pkgs.runCommand "gha-niks3-helpers" {
            nativeBuildInputs = [pkgs.bash pkgs.coreutils pkgs.gnugrep];
            NIKS3_GHA_ROOT = "${./.github/actions}";
          } ''
            set -euo pipefail
            bash -n "$NIKS3_GHA_ROOT/push-niks3-cache/main.sh"
            bash -n "$NIKS3_GHA_ROOT/nix-setup/start-niks3-watch-store.sh"
            bash "$NIKS3_GHA_ROOT/push-niks3-cache/test.sh"
            touch $out
          '';

        # `nix run .#refresh-fod-hashes` recomputes every fixed-output hash this
        # repo carries (the entries of .renovate/nix-hashes: pnpmDepsHash and the
        # provider's vendorHash) after a dependency bump, and rewrites it in
        # place. Interface, mechanism and failure modes: the header of the
        # script; usage: docs/renovate/workflows.md. nix itself is the caller's:
        # the script builds flake outputs, so it takes the nix it was started by.
        # writeShellApplication runs shellcheck over the script at build time.
        packages.refresh-fod-hashes = pkgs.writeShellApplication {
          name = "refresh-fod-hashes";
          runtimeInputs = [pkgs.coreutils pkgs.gawk pkgs.gnugrep pkgs.gnused];
          text = builtins.readFile ./scripts/refresh-fod-hashes/refresh-fod-hashes.sh;
        };

        # Parse/rewrite logic of the refresher against a stub nix: a stale hash
        # is rewritten, a current one is a byte-identical no-op, any failure
        # that is not a mismatch on the placeholder is loud and restores files.
        checks.refresh-fod-hashes =
          pkgs.runCommand "refresh-fod-hashes" {
            nativeBuildInputs = [pkgs.bash pkgs.coreutils pkgs.diffutils pkgs.gawk pkgs.gnugrep pkgs.gnused];
            REFRESH_DIR = "${./scripts/refresh-fod-hashes}";
          } ''
            set -euo pipefail
            bash -n "$REFRESH_DIR/refresh-fod-hashes.sh"
            bash -n "$REFRESH_DIR/test.sh"
            bash "$REFRESH_DIR/test.sh"
            touch $out
          '';

        # The release tool's refusal rules: a unittest suite against a canned
        # git/gh runner, with no repository or network needed.
        checks.release-tool =
          pkgs.runCommand "release-tool" {
            nativeBuildInputs = [pkgs.python3];
            RELEASE_DIR = "${./scripts/release}";
          } ''
            set -euo pipefail
            python3 "$RELEASE_DIR/test_release.py"
            touch $out
          '';

        # The attic client with a bounded NAR channel (upstream zhaofengli/attic#362,
        # open; same problem as #233). Stock attic hands every NAR from the Nix
        # serializer to the upload through an unbounded channel, so RSS grows with
        # the size of the path being pushed (a 10 GiB seed reached a runner pod's
        # memory.max: room-of-requirement/seven#378). nix-setup and
        # push-attic-cache build this and fall back to nixpkgs' attic-client if
        # that fails. Drop the patch when #362 or #373 is in nixpkgs' attic.
        packages.attic-client = pkgs.attic-client.overrideAttrs (old: {
          patches = (old.patches or []) ++ [./patches/attic-bounded-nar-channel.patch];
        });

        # resolve-attic-client.sh runs the client from the store path pinned in
        # attic-client-store-paths, without evaluating this flake (sector7#598). The
        # pin must be this system's package: a stale line would run an old client, a
        # wrong one an unknown binary. A system with runners keeps its line.
        checks.attic-client-pin = let
          # Fields split on whitespace, as the resolver's `read` splits them;
          # blank and `#` lines are skipped there too.
          fields = l: lib.filter (x: builtins.isString x && x != "") (builtins.split "[[:space:]]+" l);
          entries =
            lib.filter (f: f != [] && !(lib.hasPrefix "#" (builtins.head f)))
            (map fields (lib.splitString "\n" (builtins.readFile ./.github/actions/nix-setup/attic-client-store-paths)));
          # A line the resolver would misread fails the check rather than being dropped.
          malformed = lib.filter (f: builtins.length f != 2) entries;
          pins = lib.listToAttrs (map (f: lib.nameValuePair (builtins.elemAt f 0) (builtins.elemAt f 1)) (lib.subtractLists malformed entries));
          want = builtins.unsafeDiscardStringContext self'.packages.attic-client.outPath;
          got = pins.${system} or null;
          required = system == "x86_64-linux";
          ok =
            if got == null
            then !required
            else got == want;
        in
          # A failing build, not an eval `throw`: the matrix shows it as a red check.
          pkgs.runCommand "attic-client-pin" {} (
            if malformed != []
            then ''
              echo ".github/actions/nix-setup/attic-client-store-paths: lines must be '<system> <store path>'; got: ${lib.concatMapStringsSep " | " (lib.concatStringsSep " ") malformed}" >&2
              exit 1
            ''
            else if ok
            then "touch $out"
            else ''
              echo ".github/actions/nix-setup/attic-client-store-paths: ${system} pins ${toString got}, but packages.${system}.attic-client is ${want}. Set the line to '${system} ${want}' (nix eval --raw .#packages.${system}.attic-client.outPath)." >&2
              exit 1
            ''
          );

        # attic client resolution (patched build) and watch-store memory cap + restart
        # (room-of-requirement/seven#378); push-attic-cache's deadline, typed outcome
        # and per-path host lock (cavinsresearch/zeus#7196).
        checks.gha-attic-watch-store =
          pkgs.runCommand "gha-attic-watch-store" {
            nativeBuildInputs = [pkgs.bash pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.git pkgs.util-linux pkgs.nix pkgs.python3];
            ATTIC_ACTIONS_ROOT = "${./.github/actions}";
          } ''
            set -euo pipefail
            setup="$ATTIC_ACTIONS_ROOT/nix-setup"
            bash -n "$setup/start-attic-watch-store.sh"
            bash -n "$setup/supervise-attic-watch-store.sh"
            bash -n "$setup/resolve-attic-client.sh"
            bash -n "$ATTIC_ACTIONS_ROOT/push-attic-cache/main.sh"
            bash "$setup/test-supervise-attic-watch-store.sh"
            bash "$setup/test-resolve-attic-client.sh"
            bash -n "$setup/host-daemon-nix-config.sh"
            bash "$setup/test-host-daemon-nix-config.sh"
            bash "$ATTIC_ACTIONS_ROOT/push-attic-cache/test-push-attic-cache.sh"
            bash "$ATTIC_ACTIONS_ROOT/push-attic-cache/test-hung-daemon.sh"
            touch $out
          '';

        # The build matrix stays within GitHub's limit, and a run that left
        # targets out cannot pass the gate.
        checks.gha-nix-matrix =
          pkgs.runCommand "gha-nix-matrix" {
            nativeBuildInputs = [pkgs.bash pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.jq];
            MATRIX_ACTION = "${./.github/actions/compute-flake-build-matrix}";
            BUILD_ACTION = "${./.github/actions/nix-build-attr-v2}";
          } ''
            set -euo pipefail
            bash -n "$MATRIX_ACTION/split-matrix.sh"
            bash -n "$MATRIX_ACTION/gate-verdict.sh"
            bash -n "$MATRIX_ACTION/batch-matrix.sh"
            bash -n "$MATRIX_ACTION/warm-gate.sh"
            bash -n "$MATRIX_ACTION/post-status.sh"
            bash -n "$MATRIX_ACTION/affected-filter.sh"
            bash -n "$MATRIX_ACTION/base-outs.sh"
            bash -n "$BUILD_ACTION/build-attrs.sh"
            bash -n "$MATRIX_ACTION/run-gcroots.sh"
            bash "$MATRIX_ACTION/test-split-matrix.sh"
            bash "$MATRIX_ACTION/test-batch-matrix.sh"
            bash "$MATRIX_ACTION/test-warm-gate.sh"
            bash "$MATRIX_ACTION/test-affected-filter.sh"
            bash "$MATRIX_ACTION/test-runner-hint.sh"
            bash "$MATRIX_ACTION/test-mark-build-first.sh"
            bash "$MATRIX_ACTION/test-main-only-filter.sh"
            bash "$MATRIX_ACTION/test-pipeline.sh"
            bash "$MATRIX_ACTION/test-run-gcroots.sh"
            bash -n "$MATRIX_ACTION/eval-resources.sh"
            bash "$MATRIX_ACTION/test-eval-resources.sh"
            bash -n "$MATRIX_ACTION/listed-images.sh"
            bash "$MATRIX_ACTION/test-listed-images.sh"
            bash "$BUILD_ACTION/test-build-attrs.sh"
            touch $out
          '';

        # Not named `*-image`: detect would take a check of that name for an image to push.
        # push-nix-image: a content-tagged image already in the registry is neither
        # built nor pushed, the default keeps the caller's tags only, and the
        # registry password never reaches a command line.
        checks.gha-push-nix-image-action =
          pkgs.runCommand "gha-push-nix-image-action" {
            nativeBuildInputs = [pkgs.bash pkgs.coreutils pkgs.findutils pkgs.gnugrep];
            PUSH_ACTION = "${./.github/actions/push-nix-image}";
          } ''
            set -euo pipefail
            bash -n "$PUSH_ACTION/main.sh"
            bash "$PUSH_ACTION/test-main.sh"
            touch $out
          '';

        # eager-checkout: the `.sector7` checkout of every reusable workflow is the
        # workflow's commit with every object fetched, a failed fetch is retried under
        # a deadline, and nothing is left for the next step when it fails
        # (cavinsresearch/zeus#7549). The action's check-workflows.sh holds the
        # workflow files to the step it replaced and to one commit of it.
        checks.gha-eager-checkout =
          pkgs.runCommand "gha-eager-checkout" {
            nativeBuildInputs = [
              pkgs.bash
              pkgs.coreutils
              pkgs.findutils
              pkgs.gawk
              pkgs.gnugrep
              pkgs.gnused
              pkgs.git
            ];
            CHECKOUT_ACTION = "${./.github/actions/eager-checkout}";
            WORKFLOWS = "${./.github/workflows}";
          } ''
            set -euo pipefail
            bash -n "$CHECKOUT_ACTION/main.sh"
            bash "$CHECKOUT_ACTION/test-main.sh"
            bash "$CHECKOUT_ACTION/check-workflows.sh" "$WORKFLOWS"
            touch $out
          '';

        # Nested pins (sector7#602): a workflow here that calls another workflow or
        # action by commit runs that commit's code, so a pin older than a change to
        # what it runs keeps the old behavior in every job it starts. The real check
        # (check-nested-pins.sh, run with full history by nested-pins.yml) cannot run
        # in a sandbox without history; this runs its tests against throwaway repos,
        # negative controls included.
        checks.gha-nested-pins =
          pkgs.runCommand "gha-nested-pins" {
            nativeBuildInputs = [
              pkgs.bash
              pkgs.coreutils
              pkgs.findutils
              pkgs.gawk
              pkgs.gnugrep
              pkgs.gnused
              pkgs.git
            ];
            NESTED_PINS = "${./.github/workflows}";
          } ''
            set -euo pipefail
            bash -n "$NESTED_PINS/check-nested-pins.sh"
            bash "$NESTED_PINS/test-check-nested-pins.sh"
            touch $out
          '';

        # The jobs that need no build capacity run on light runners (sector7#604): the
        # nix gate (`gate-runs-on`) and the Pulumi drift-issues job
        # (`drift-issues-runs-on`), and the gate stays `if: always()`.
        checks.gha-gate-lane =
          pkgs.runCommand "gha-gate-lane" {
            nativeBuildInputs = [
              pkgs.bash
              pkgs.coreutils
              pkgs.gawk
              pkgs.gnugrep
              pkgs.python3
            ];
            GATE_LANE = "${./.github/workflows}";
          } ''
            set -euo pipefail
            bash -n "$GATE_LANE/test-gate-lane.sh"
            bash "$GATE_LANE/test-gate-lane.sh"
            touch $out
          '';

        # The `stacks` allow-list scopes the Pulumi matrix, and a filter that
        # names a missing stack or leaves no stack at all is refused.
        checks.gha-detect-pulumi-stacks =
          pkgs.runCommand "gha-detect-pulumi-stacks" {
            nativeBuildInputs = [pkgs.bash pkgs.coreutils pkgs.findutils pkgs.gnugrep pkgs.jq];
            DETECT_ACTION = "${./.github/actions/detect-pulumi-stacks}";
          } ''
            set -euo pipefail
            bash -n "$DETECT_ACTION/main.sh"
            bash "$DETECT_ACTION/test-detect-pulumi-stacks.sh"
            touch $out
          '';

        # preview_only default-true: both pulumi up steps must keep the
        # !inputs.preview_only guard, and concurrency must not key off
        # github.event_name == workflow_call (never true in a called workflow).
        # node_modules: nix (default) links the caller's tree and fails (never
        # installs) when it cannot; pnpm installs; package manager none does
        # nothing in either mode (room-of-requirement/seven#1068).
        checks.gha-pulumi-node-modules =
          pkgs.runCommand "gha-pulumi-node-modules" {
            nativeBuildInputs = [pkgs.bash pkgs.coreutils pkgs.gawk pkgs.gnugrep];
            SETUP_ACTION = "${./.github/actions/pulumi-setup-v2}";
            PULUMI_WORKFLOW = "${./.github/workflows/pulumi.yml}";
          } ''
            set -euo pipefail
            bash -n "$SETUP_ACTION/node-modules.sh"
            bash "$SETUP_ACTION/test-node-modules.sh"
            touch $out
          '';

        checks.gha-pulumi-preview-only =
          pkgs.runCommand "gha-pulumi-preview-only" {
            nativeBuildInputs = [pkgs.bash pkgs.coreutils pkgs.gawk pkgs.gnugrep];
            PULUMI_WORKFLOW = "${./.github/workflows/pulumi.yml}";
            PULUMI_ACTIONS_ROOT = "${./.github/actions}";
            TEST_SCRIPT = ./.github/workflows/test-pulumi-preview-only.sh;
          } ''
            set -euo pipefail
            bash -n "$TEST_SCRIPT"
            bash "$TEST_SCRIPT"
            touch $out
          '';

        # drift_mode: an unreadable change count is never clean, live refreshes
        # except for opted-out projects, and a just-deployed stack is not failed.
        checks.gha-pulumi-drift =
          pkgs.runCommand "gha-pulumi-drift" {
            nativeBuildInputs = [pkgs.bash pkgs.coreutils pkgs.gawk pkgs.gnugrep pkgs.gnused pkgs.jq];
            PULUMI_WORKFLOW = "${./.github/workflows/pulumi.yml}";
            PULUMI_ACTIONS_ROOT = "${./.github/actions}";
            TEST_SCRIPT = ./.github/workflows/test-pulumi-drift.sh;
          } ''
            set -euo pipefail
            bash -n "$TEST_SCRIPT"
            bash "$TEST_SCRIPT"
            touch $out
          '';

        # Drift issues (open/update/close per stack) against an in-memory GitHub fake.
        checks.gha-pulumi-drift-issues =
          pkgs.runCommand "gha-pulumi-drift-issues" {
            nativeBuildInputs = [pkgs.nodejs];
            SRC = ./.github/actions/pulumi-drift-issues;
          } ''
            set -euo pipefail
            node --test "$SRC/drift.test.js"
            touch $out
          '';

        # ADR placeholder stubs must stay mdformat-clean, and a failing
        # post-generate-command must not commit. Local git remotes only.
        checks.gha-create-adr-placeholder =
          pkgs.runCommand "gha-create-adr-placeholder" {
            nativeBuildInputs = [
              pkgs.bash
              pkgs.coreutils
              pkgs.diffutils
              pkgs.gawk
              pkgs.git
              pkgs.gnugrep
              (pkgs.python3.withPackages (ps: [ps.pyyaml]))
            ];
            ADR_PLACEHOLDER_ROOT = "${./.github/actions/create-adr-placeholder}";
          } ''
            set -euo pipefail
            bash -n "$ADR_PLACEHOLDER_ROOT/script.sh"
            bash -n "$ADR_PLACEHOLDER_ROOT/test.sh"
            bash "$ADR_PLACEHOLDER_ROOT/test.sh"
            touch $out
          '';

        # ADR number claims never give one number to two pull requests: one
        # fast-forward-only push per run, a lost race is re-read, a stale run
        # writes nothing, and so does every refusal. Local git remotes and a
        # fake `gh` only; nothing here contacts GitHub.
        checks.gha-post-adr-status-comment =
          pkgs.runCommand "gha-post-adr-status-comment" {
            nativeBuildInputs = [
              pkgs.bash
              pkgs.gnugrep
            ];
            ADR_STATUS_ROOT = "${./.github/workflows}";
            ADR_WORKFLOW = "${./.github/workflows/adr-management.yml}";
          } ''
            set -euo pipefail
            bash -n "$ADR_STATUS_ROOT/post-adr-status-comment.sh"
            bash -n "$ADR_STATUS_ROOT/post-adr-status-comment-body.sh"
            bash -n "$ADR_STATUS_ROOT/test-post-adr-status-comment.sh"
            ADR_WORKFLOW="$ADR_WORKFLOW" bash "$ADR_STATUS_ROOT/test-post-adr-status-comment.sh"
            touch $out
          '';

        checks.gha-reserve-adr-numbers =
          pkgs.runCommand "gha-reserve-adr-numbers" {
            nativeBuildInputs = [
              pkgs.bash
              pkgs.coreutils
              pkgs.gawk
              pkgs.git
              pkgs.gnugrep
              pkgs.gnused
              pkgs.jq
            ];
            ADR_RESERVE_ROOT = "${./.github/actions/reserve-adr-numbers}";
            ADR_WORKFLOW = "${./.github/workflows/adr-management.yml}";
          } ''
            set -euo pipefail
            bash -n "$ADR_RESERVE_ROOT/script.sh"
            bash -n "$ADR_RESERVE_ROOT/test.sh"
            bash "$ADR_RESERVE_ROOT/test.sh"
            touch $out
          '';

        devShells.default = pkgs.mkShell {
          inputsFrom = [
            config.jackpkgs.outputs.devShell
          ];
          buildInputs = with pkgs; [
            pnpm
            envsubst
            renovate
            # Provider development (provider/). Not needed to build — jackpkgs
            # does that with buildGoModule — but required to run `go test`
            # locally against the ported CRUD.
            go
            gopls
          ];
        };
      };
    });
}
