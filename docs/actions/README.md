# GitHub Actions Workflows

This repository provides reusable GitHub Actions workflows for common CI/CD tasks across projects.

## Available Workflows

### 🦀 `rust.yml`

- **Path**: `.github/workflows/rust.yml` (callable-only)
- **Purpose**: Run Rust CI (cargo check, test with nextest + JUnit, clippy formatting)
- **Required inputs**:
  - **repository**: Repository to checkout (`owner/repo`), typically `${{ github.repository }}`
  - **ref**: Git ref to build, typically `${{ github.ref }}`
- **Optional inputs**:
  - **runs-on**: Defaults to `["self-hosted","heavy"]`. Runner label (e.g., `ubuntu-latest`) or a self-hosted label list. Self-hosted ARC runners must include a tier label: `light` or `heavy` (for example `["self-hosted","heavy"]`).

#### Minimal consumer workflow (copy-paste)

```yaml
name: '🦀 rust'
on:
  workflow_dispatch:
  pull_request:
  push:
    branches:
    - main

permissions:
  contents: read
  id-token: write
  checks: write

jobs:
  rust:
    uses: jmmaloney4/sector7/.github/workflows/rust.yml@main
    with:
      repository: ${{ github.repository }}
      ref: ${{ github.ref }}
```

### ❄️ `nix.yml`

- **Path**: `.github/workflows/nix.yml` (callable-only)
- **Purpose**: Build uncached Nix flake outputs for the calling repository
- **Required inputs**:
  - **repository**: Repository to build (`owner/repo`), typically `${{ github.repository }}`
  - **ref**: Git ref to build, typically `${{ github.ref }}`
- **Optional inputs**:
  - **runs-on**: Defaults to `["self-hosted","heavy"]`. Runner label (e.g., `ubuntu-latest`) or a self-hosted label list. Self-hosted ARC runners must include a tier label: `light` or `heavy` (for example `["self-hosted","heavy"]`). For multiple labels, pass a JSON array string like `["self-hosted","heavy","linux","x64"]`.
  - **binary-cache-url**: Full substituter URL for an extra binary cache (for example `https://attic.example.com/cache`)
  - **binary-cache-public-key**: Trusted public key for that binary cache
  - **binary-cache-endpoint**: Attic server root URL used for `attic login` before cache pushes
  - **binary-cache-name**: Attic cache name used for cache pushes
  - **max-parallel**: Number. Defaults to `256`, the matrix limit. How many matrix build jobs run at once. Runner capacity and its scheduler (Kueue on the self-hosted pools) decide what actually runs; a job beyond that queues. Set it lower only to hold this workflow back, or `1` to serialize.
  - **detect-timeout-minutes**, **build-timeout-minutes**, **gate-timeout-minutes**: Numbers. Default `90`, `240` and `10`. Job timeouts for detect, each build-first/build job (one target or one batch), and the gate. GitHub's default is 360 min: 8 zeus jobs hung to it while the longest success took 220 min. GitHub reports a timed-out job as `cancelled` (zeus run 51117683130), which fails the gate; a timed-out build-first does not skip the build stage. Inside a batch each target is also capped at 90 min (`BUILD_ATTR_TIMEOUT` in `nix-build-attr-v2/build-attrs.sh`): a target over it is killed and annotated as timed out by name, and the batch goes on. A lone target (solo, build-first, unbatched) has no per-target cap, only the job timeout, so put builds that can pass 90 min in `solo`.
  - **build-first**: String, newline-delimited shell globs matched against `<category>.<name>` (for example `packages.rust-test-deps`). Matching targets are built in a first job stage (`build-first`); the rest of the matrix starts only after that stage finishes, whatever its result. Name shared, expensive derivations that other checks depend on: a check that needs one blocks on the nix daemon's lock for it while holding a runner slot, so a single-stage matrix wastes slots, and GitHub does not start matrix jobs in `include` order, so ordering alone does not help. The cost: checks that do not depend on the shared build also wait for the first stage. Nothing is added or dropped. A pattern that matches nothing (already cached, or misspelled) logs a notice and is otherwise ignored.
  - **batch-size**: Number. Defaults to `0`. Pack small build targets into batch jobs of this many targets each, so each one stops paying for its own runner, checkout, Nix setup and evaluation. A batch builds its targets one after another, keeps going past a failure, and annotates each failed target by name. `0` keeps one job per target. Images, build-first targets, targets with a `meta.ci.runner` hint, and `solo` matches always keep their own job.
  - **solo**: String, newline-delimited globs matched against `<category>.<name>` (for example `checks.seed-reproducible`). Those targets keep their own job when `batch-size` is set. Name the long builds: a batch runs its targets in sequence, so one slow target delays the rest of its batch.
  - **detect-runs-on**: Runner label(s) for the **detect** job only, which runs the one whole-flake evaluation of the run (same format as `runs-on`). Empty uses `priority-runs-on`, then `runs-on`. Point it at an eval lane (for example `["self-hosted","eval"]`) so only that pool evaluates the flake while build jobs consume detect's derivations (seven#1682, ADR 079 Decision 4).
  - **priority-runs-on**: Runner label(s) for **build-first** and any job that still resolves through it (same format; empty = `runs-on`). Point it at a small always-warm pool so detect and build-first do not queue behind other runs' heavy builds before the matrix fans out (zeus#6708). A `meta.ci.runner` hint still wins for a build-first target. The pool must be warm-store (host nix-daemon) when detect runs there.
  - **gate-runs-on**: Runner label(s) for the final **`✅ nix gate`** verdict job only. Default `["self-hosted","light"]`. The verdict needs no Nix and runs `if: always()`, so when a newer push cancels a run the old run's gate must still finish before the concurrency group frees the successor (sector7#604). Empty falls back to `priority-runs-on`, then `runs-on`.
  - **leave-main-only**: Boolean, default `false`. When `true`, drop flake targets whose `meta.ci.gate` is `"main"` from the PR build matrix and list them in the run summary as left to main. Pass `leave-main-only: ${{ github.event_name == 'pull_request' }}` on PR workflows; push and `workflow_dispatch` runs still build those targets.
  - **warm-gate**, **warm-base-sha**, **warm-context**: fail a PR's detect fast, naming the warm run, when a target its base branch warms with `nix-warm.yml` is uncached here and the base is still warming the same out path (zeus#6731). A PR that changes the target builds it. Pass `warm-base-sha: ${{ github.event.pull_request.base.sha }}`. A pending warm older than 180 minutes, a failed status read, a success whose output has since been evicted, or a failed or errored warm status, warns and builds instead of failing fast.
  - **affected-base**: build only what a change affects (zeus#6708). Detect evaluates the still-uncached targets at this commit and drops each one whose out path is unchanged, since the base built it. Pass `affected-base: ${{ github.event.pull_request.base.sha }}`; leave it empty on push runs, which build the whole matrix. A target missing or unevaluable at the base is kept; if the base cannot be evaluated at all, the whole matrix builds with a warning. The run summary prints how many targets were kept.
- **Caller permissions**: `contents: read`, `id-token: write`, `packages: write`, `statuses: read`. A called workflow can only narrow the caller's token, so a caller without `statuses: read` fails at startup once it pins a sector7 that has the warm gate.
- **Optional secrets**:
  - **BINARY_CACHE_TOKEN**: Attic token with push permission for `binary-cache-name`
- **Per-derivation runner (`meta.ci.runner`)**: A derivation can pick the runner class its `build` / `build-first` job runs on, next to `meta.ci.skip`: set `meta.ci.runner` to a label string (`"heavy"`, becomes `["heavy"]`) or a list of labels (`["self-hosted" "heavy"]`, used verbatim). Without it the job uses `runs-on`. Nothing is guessed: a string does not gain `self-hosted`, so write the full list for ARC runners. It is a label only, not a CPU/memory request; each runner class's resources are set by its scale set. An empty value, a non-string label or any other type fails `detect`, naming the attribute, rather than falling back to `runs-on`. Because the hint comes from the flake under test, a PR can route its own build jobs to any runner class the caller's fleet offers; only use it where those classes are equally trusted. `max-parallel` stays one cap across all classes. **Detect** uses `detect-runs-on` (then `priority-runs-on`, then `runs-on`); the gate uses `gate-runs-on` (default light); image jobs use `runs-on`.
- **Per-derivation gate (`meta.ci.gate`)**: Set `meta.ci.gate = "main"` on a check or package that only the default branch's run should build. With `leave-main-only: true` on PR runs, detect drops those targets and names them in the run summary; without it they build on every event like any other target. Any other value fails `detect` naming the attribute.
- **Build without re-evaluating**: Detect attaches each matrix target's `drv_path` from nix-eval-jobs. Build jobs run `nix build '<drv>^*'` when that derivation is valid in the runner store, otherwise they build the flake attribute through nix-fast-build as before (seven#1682). The `compute-flake-build-matrix` action derives nix-eval-jobs `--workers` and `--max-memory-size` from the pod's cgroup memory limit unless its inputs `eval-workers` / `eval-max-memory-mib` are set.
- **Gate**: A final job named `✅ nix gate` always runs and fails unless every other job succeeded or was skipped. Require that one check (shown as `<caller job id> / ✅ nix gate`, for example `nix / ✅ nix gate`) in branch protection rather than the per-output matrix jobs, whose names change with the flake. It runs on `gate-runs-on` (default `["self-hosted","light"]`), not on the heavy build pool. See [Required check for Renovate and automerge](#required-check-for-renovate-and-automerge) for what a green gate does and does not cover.
- **Matrix limit**: GitHub refuses a matrix over 256 jobs, so each matrix keeps at most 256 targets (build-first in the caller's order, then checks before packages, then by name). If any target is left out, the gate fails and names them. What was built reaches the binary cache, so use **Re-run all jobs** or push to continue. **Re-run failed jobs** only repeats the gate.
- **Concurrency**: One group per PR or ref. On a pull request a newer push cancels the older run (Jack, 2026-12-24). On every other event (main, tags, dispatch) a running job is never canceled: GitHub keeps it plus only the newest pending run, so pushes coalesce and each finished run covers everything pushed so far.

### ♨️ `nix-warm.yml`

- **Path**: `.github/workflows/nix-warm.yml` (callable-only)
- **Purpose**: Build one shared, expensive target (for example `packages.rust-test-deps`) on the base branch and push it to the binary cache, posting a commit status `<status-context>` (`warming|warmed <out path>`) around the build. Pair it with `nix.yml`'s `warm-gate` (zeus#6731).
- **Inputs**: `repository`, `ref`, `target` (`<category>.<name>`), optional `system`, `status-context` (default `nix-warm`), the `binary-cache-*` inputs, and secret `BINARY_CACHE_TOKEN`.
- **Caller**: a push-to-main workflow with `permissions: {contents: read, statuses: write}` and a concurrency group with `cancel-in-progress: false`.

#### Required check for Renovate and automerge

Mark exactly one check as required: **`nix / ✅ nix gate`**. That is the caller's job id (`nix`, the job that has `uses: jmmaloney4/sector7/.github/workflows/nix.yml@…`), then `/`, then the job name. A caller whose job has another id gets `<that id> / ✅ nix gate`; the job name `✅ nix gate` is fixed, with no matrix in it. It is the required context on sector7's own `main` (read from the branch protection and a commit's check runs on 2026-12-03, not assumed). Do not require the per-output jobs (`nix / 👷‍♂️ checks.x86_64-linux.…`): their names follow the flake, so a new check is never covered and a removed one blocks forever.

Green means, for the runner's system (`detect` evaluates `packages.*` and `checks.*` for one system), that every output not marked `meta.ci.skip` either built or was already in a binary cache or the runner's store, and nothing was left out. It is red when:

- `detect`, `build-first`, `build` or `build-and-push-images` ended `failure` or `cancelled`, including a `build` skipped because `detect` failed (the gate lists `detect` in `needs`); an output that fails to evaluate during detect stays in the matrix without `drv_path` and its build job evaluates it again, failing if the error is real (sector7#588);
- `detect` deferred any target over GitHub's matrix limit, or reported no deferred count at all.

Skipped is green on purpose, and that includes the case where every output was already cached: the matrix is then empty, `build` is skipped, and the gate passes. That is sound because cache status means the exact derivation, inputs and all, already built successfully; a failed build is never in the cache. This is also why a stale fixed-output hash cannot hide behind a cache: changing the hash changes the derivation, which is then uncached, built, and red. Its limits: other systems' outputs, `devShells` and other categories are not built, and `meta.ci.skip` outputs are skipped by design. The gate's verdict logic (`compute-flake-build-matrix/gate-verdict.sh`) is covered by `checks.gha-nix-matrix`, including the skipped, failed, deferred and missing-count cases.

#### Minimal consumer workflow (copy-paste)

```yaml
name: '❄️ nix'
on:
  workflow_dispatch:
  pull_request:
  push:
    branches:
    - main

permissions:
  contents: read
  id-token: write

jobs:
  nix:
    uses: jmmaloney4/sector7/.github/workflows/nix.yml@main
    with:
      repository: ${{ github.repository }}
      ref: ${{ github.ref }}
```

#### Multi-platform (self-hosted) example

```yaml
jobs:
  nix:
    strategy:
      matrix:
        include:
          - name: linux
            runs-on: '["self-hosted","heavy","linux","x64"]'
          - name: darwin
            runs-on: '["self-hosted","heavy","macos","arm64"]'
    uses: jmmaloney4/sector7/.github/workflows/nix.yml@main
    with:
      runs-on: ${{ matrix.runs-on }}
      repository: ${{ github.repository }}
      ref: ${{ github.ref }}
```

#### Attic-backed binary cache example

```yaml
jobs:
  nix:
    uses: jmmaloney4/sector7/.github/workflows/nix.yml@main
    with:
      runs-on: '["self-hosted","heavy","room-of-requirement"]'
      repository: ${{ github.repository }}
      ref: ${{ github.ref }}
      binary-cache-url: ${{ vars.ATTIC_CACHE_URL }}
      binary-cache-public-key: ${{ vars.ATTIC_CACHE_PUBLIC_KEY }}
      binary-cache-endpoint: ${{ vars.ATTIC_SERVER_URL }}
      binary-cache-name: ${{ vars.ATTIC_CACHE_NAME }}
    secrets:
      BINARY_CACHE_TOKEN: ${{ secrets.ATTIC_CACHE_TOKEN }}
```

This contract keeps the reusable workflow generic:

- placement stays in the caller's `runs-on`
- the caller decides which cache to use
- Sector7 only wires the supplied cache into `nix.conf`, cache probing, and post-build Attic pushes
- On runners with a host Nix daemon socket (`/nix/var/nix/daemon-socket/socket`), `nix-setup` uses the host store (`NIX_REMOTE=daemon`) and skips in-pod install. Input **`host-daemon-cores`** (default `8`) is the `cores` value written into the daemon's `nix.conf` for that job so each build gets `NIX_BUILD_CORES` equal to that per-build share, not the node's whole CPU quota (seven#1992). Ignored when no host daemon is present.
- `nix-setup` runs `attic watch-store -j 1` and `push-attic-cache` runs `attic push -j 1 --stdin`. The attic client defaults to 5 parallel uploads; atticd has no server-side limit, so unbounded concurrency OOMs the cache (room-of-requirement/seven#81)
- `push-attic-cache` treats the upload as a cache write, not the check: the whole step (patched-client resolution, realizing outputs, waiting on a concurrent push of the same path, and uploads) is bounded by input **`deadline-seconds`** (default `180`) via `timeout(1)`; on expiry it warns `Attic push timed out` naming the phase and stays green (sector7#598). Step output **`outcome`** is `pushed`, `timed-out`, `failed`, or `skipped`. Push failures after one retry still warn and stay green; a failure to realize the outputs fails the step.
- `nix-setup` runs the watcher under `supervise-attic-watch-store.sh`: `ulimit -d` (2 GiB by default, `ATTIC_WATCH_MAX_DATA_KB`) caps its heap and the supervisor restarts it if the cap kills it. The attic client buffers a whole NAR in an unbounded channel when the upload lags (upstream zhaofengli/attic#233), which grew it to the heavy runner pod's `memory.max` (~5 GiB) and took `Runner.Listener` down with it ("runner lost communication"; room-of-requirement/seven#378). A path that blows the cap is not pushed by that job.
- Both `nix-setup` (`watch-store`) and `push-attic-cache` (`attic push`) resolve their client through `nix-setup/resolve-attic-client.sh`: the root flake's `packages.<system>.attic-client` (stock attic plus `patches/attic-bounded-nar-channel.patch`, upstream zhaofengli/attic#362, which makes the NAR channel bounded so the dump waits for the upload and nothing is dropped), else nixpkgs' `attic-client` (then the cap above is the only protection). The patched build compiles once per node store, is bounded by `ATTIC_PATCHED_BUILD_TIMEOUT` (900 s) and never fails the step. Measured on x86_64-linux pushing one 1500 MB path to a local atticd: peak client RSS 1460-1516 MB stock, 35-36 MB patched; wall time equal when each runs first (55 s stock, 60 s patched). Drop the patch when #362 or #373 reaches nixpkgs' attic.

Attic remains the default cache backend. The reusable `nix.yml` / `push-nix-image.yml` workflows are unchanged.

### Opt-in niks3 push helpers

Composite actions (usable from a caller workflow without changing Sector7's reusable workflows):

- `.github/actions/push-niks3-cache` — realize one flake output and `niks3 push --stdin`
- `.github/actions/nix-setup` `cache-push-backend` + `niks3-*` inputs — incremental `niks3 push --stdin` from inotify on `/nix/store` (Linux), analog of `attic watch-store`

niks3 authenticates with a bearer token via `--auth-token-path` (not Attic HS256 JWTs, not `--auth-token` on argv). The CLI also accepts `NIKS3_SERVER_URL` and `NIKS3_AUTH_TOKEN_FILE`.

**Push only.** Do not pass the niks3-test URL as `extra-substituters` / `binary-cache-url`. Stock Nix substitution from this server is currently broken. The trusted public key for a later substituter trial is `niks3-test-1:cCyJ4sfbrAM8LbVW4IWX7kyAsx5CemWkld7XBlZaR0Y=`. NAR bodies are uploaded as path-style HTTP PUTs to `s3.roomofrequirement.xyz`.

Test server (hagrid, Tailnet only): `https://niks3-test.mellori-delta.ts.net`. Trial approved 2026-10-14, goal of eventually replacing Attic (`room-of-requirement/seven#81`, seven ADR 023).

`nix-setup` input `cache-push-backend`:

| Value             | Incremental pusher                                                                                |
| ----------------- | ------------------------------------------------------------------------------------------------- |
| `attic` (default) | `attic watch-store -j 1` when Attic creds are set. Existing callers unchanged.                    |
| `niks3`           | niks3 stdin/inotify pusher when niks3 endpoint + token are set. Attic watch-store does not start. |
| `both`            | Start each helper whose creds are present.                                                        |

```yaml
- uses: jmmaloney4/sector7/.github/actions/nix-setup@main
  with:
    runs-on: ${{ matrix.runs-on }}
    cache-push-backend: niks3
    niks3-endpoint: https://niks3-test.mellori-delta.ts.net
    niks3-auth-token-path: ${{ runner.temp }}/niks3-auth-token

- uses: jmmaloney4/sector7/.github/actions/push-niks3-cache@main
  with:
    flake-attr: ${{ matrix.attr }}
    niks3-endpoint: https://niks3-test.mellori-delta.ts.net
    niks3-auth-token-path: ${{ runner.temp }}/niks3-auth-token
```

Write the bearer token to `niks3-auth-token-path` in an earlier step (`umask 077`). Alternatively pass `niks3-auth-token` and the helper writes a job-scoped file itself. Fork PRs with an empty token skip the push, matching Attic.

Do not use `Mic92/niks3-action` / `niks3-hook` here: those register a Nix `post-build-hook`, which on these multi-user daemon runners runs as root and fails the build on upload errors. Same reason `nix-setup` uses `attic watch-store` instead of a post-build-hook.

### The `.sector7` checkout: `eager-checkout`

Every reusable workflow here checks sector7 out at `.sector7` before it runs its own actions, from the workflow's own commit (`job.workflow_repository` and `job.workflow_sha`), so a caller's pin on the workflow pins every action it runs (zeus#5442). That step is the composite action `.github/actions/eager-checkout` (cavinsresearch/zeus#7549). It is not `actions/checkout` with `sparse-checkout`: that one fetches with `--filter=blob:none` and lets `git checkout` fetch the blobs lazily, a second network call with no deadline and no retry, which failed zeus's `nix.yml` three times on 2026-12-18 after about five minutes each (`SSL connection timeout`, then `could not fetch … from promisor remote`).

- One `git fetch --depth=1` of the commit with no filter, so the commit, its trees and all of its blobs arrive together (about 1 MB for sector7), under a 120 s deadline. Three attempts, 5 s and then 15 s apart: 6 min 20 s at the worst, against the 5 min the old step spent on one unbounded call.
- The same sparse layout as before: only `/.github/actions/` lands on disk. That stays on purpose, because `nix-setup/resolve-attic-client.sh` builds the patched attic client from `flake.nix` when the checkout has one and takes nixpkgs' when it does not.
- Then four checks, each failing the step and removing the checkout: the repository is not a partial clone, asked before the checkout, which is the first command that could wait on the network for an object; HEAD is the requested commit; a walk over every object of the commit (`git rev-list --objects --missing=print`) finds none missing; and the copy of the action that ran is the one the commit ships, file for file (below).
- `ref` must be a full commit SHA and `path` a plain directory path under the workspace, with no `.` or `..` segment, so the workspace itself cannot be named. Both are refused before any fetch, and so is a file, or a directory that is not a git checkout, already at `path`: it is left alone. A checkout there is replaced.
- The token (`github.token` by default) is read once and unset. The fetch process gets the header derived from it, as a git config entry after any the job's environment already holds; no other command of the step sees it, and nothing of it is written under `.git`. sector7 is public, so any valid token reads it.
- When the step fails, nothing is left at `path`, and the error says so. The error is a workflow command on stdout, where the runner reads it, so it is also an annotation on the step.

Inputs:

- **repository** (required): `owner/repo`.
- **ref** (required): the full commit SHA.
- **path**: `.sector7`. A directory under the workspace.
- **sparse-checkout**: `/.github/actions/`. Non-cone patterns, one per line; empty checks out the whole tree.
- **token**: `${{ github.token }}`. Read access to the repository, given to the fetch alone.

The workflows reference the action by SHA, because a step's `uses:` takes no expressions and the action has to exist before the checkout that would provide it:

```yaml
- name: check out sector7 at this workflow's commit
  uses: jmmaloney4/sector7/.github/actions/eager-checkout@<sha> # main
  with:
    repository: ${{ job.workflow_repository }}
    ref: ${{ job.workflow_sha }}
```

So the pin lags the workflow file by one commit, as the `push-nix-image.yml` pin in `nix.yml` does, until Renovate bumps it. A change to the action therefore goes as two commits in one pull request: the action's change, then the workflows re-pinned to that commit. The action holds the two together. Its last check compares the copy that ran (`GITHUB_ACTION_PATH`) with `.github/actions/eager-checkout` in the checked-out commit, as git blob hashes and paths, so a workflow still pinned to another commit of the action fails its first step. A change to the action then cannot reach `main` without having run in a job.

`checks.gha-eager-checkout` runs the action's tests (`test-main.sh`, against local `file://` origins) and `check-workflows.sh`, which fails if an `actions/checkout` step in a workflow file has `path: .sector7` again, or if the workflows do not use one commit of the action. It reads each step as text, comment lines aside.

### 📦 `pnpm.yml`

- **Path**: `.github/workflows/pnpm.yml` (callable-only)
- **Purpose**: Publish pnpm packages to GitHub Container Registry (GHCR) with automatic version analysis
- **Required inputs**:
  - **repository**: Repository to checkout (`owner/repo`), typically `${{ github.repository }}`
  - **ref**: Git ref to build, typically `${{ github.ref }}`
- **Optional inputs**:
  - **runs-on**: Defaults to `["self-hosted","heavy"]`. Runner label (e.g., `ubuntu-latest`) or a self-hosted label list. Self-hosted ARC runners must include a tier label: `light` or `heavy` (for example `["self-hosted","heavy"]`).
  - **dry_run**: Run in dry-run mode (show analysis without publishing) - defaults to `false`

#### Minimal consumer workflow (copy-paste)

```yaml
name: '📦 pnpm'
on:
  workflow_dispatch:
  push:
    branches:
    - main
    tags:
    - 'v*'

permissions:
  contents: read
  packages: write

jobs:
  pnpm:
    uses: jmmaloney4/sector7/.github/workflows/pnpm.yml@main
    with:
      repository: ${{ github.repository }}
      ref: ${{ github.ref }}
      dry_run: ${{ !startsWith(github.ref, 'refs/tags/v') }}
```

**Note**: This workflow automatically analyzes package versions and only publishes packages that have version changes. It uses the `analyze-pnpm-packages` action to determine which packages need publishing.

### ☁️ `pulumi.yml`

- **Path**: `.github/workflows/pulumi.yml` (callable-only)
- **Purpose**: Preview and deploy Pulumi stacks. Preview artifacts are uploaded; this workflow does not post a PR comment.
- **Required inputs**:
  - **repository**: Repository to checkout (`owner/repo`), typically `${{ github.repository }}`
  - **ref**: Git ref to build, typically `${{ github.ref }}`
  - **google_workload_identity_provider**: GCP Workload Identity Provider resource
  - **google_service_account_email**: GCP service account email
  - **pulumi_backend_url**: GCS bucket URL for Pulumi backend (e.g., `gs://my-bucket-name`)
  - **nodejs_package_manager**: `pnpm`, `npm`, or `none`
- **Optional inputs**:
  - **runs-on**: Runner label (defaults to `["self-hosted","heavy"]`). For multiple labels, pass a JSON array string like `["self-hosted","heavy","linux","x64"]`.
  - **pr_number**: Declared unused. Accepted for caller compatibility; the workflow never reads it and nothing posts a comment.
  - **is_fork**: Whether the PR comes from a fork. When true, Attic push credentials are blanked even if a token is supplied.
  - **ignore_projects**: Comma-separated list of Pulumi project paths to skip when detecting stacks
  - **stacks**: Comma-separated stack names the run covers (for example `prod`); empty means every stack. A name that matches no stack, or a filter that leaves no stack, fails the run. Use it to scope a scheduled `live` drift run to the stacks that deploy from the ref it previews.
  - **binary-cache-url**: Full substituter URL for an extra binary cache (for example `https://attic.example.com/cache`)
  - **binary-cache-public-key**: Trusted public key for that binary cache
  - **binary-cache-endpoint**: Attic server root URL used for `attic login` before cache pushes
  - **binary-cache-name**: Attic cache name used for cache pushes
  - **drift_mode**: `off` (default), `code`, or `live`. See [Drift alerts](#drift-alerts).
  - **drift_no_refresh_projects**: Comma-separated project paths that `live` previews without a refresh.
  - **preview_only**: Boolean. Default **`true`**. When true, every caller event (PR, `main` push, `v*` tag, `workflow_dispatch`) still runs `pulumi preview` and uploads artifacts, but **never** `pulumi up`. Consumers must pass `preview_only: false` to enable stage/prod deploys.
  - **max-parallel**: Number. Defaults to `256`, the matrix limit. How many stack jobs run at once. Set it lower to keep one run from taking every slot of a shared runner pool: a repo with many stacks otherwise lands a burst of preview jobs at once and queues everyone else's jobs behind it (seven, ~15 at a time on ci-priority).
  - **detect-timeout-minutes**, **stack-timeout-minutes**, **drift-issues-timeout-minutes**: Job timeouts for detect-pulumi-stacks, each stack preview/deploy job, and the drift-issues job. Defaults `20`, `60`, and `20`. See [Job timeouts](#job-timeouts).
  - **drift-issues-runs-on**: Runner label(s) for the drift-issues job only (same format as `runs-on`). Default `["self-hosted","light"]`; the job needs no Nix. Empty uses `runs-on`.
- **Optional secrets**:
  - **BINARY_CACHE_TOKEN**: Attic token with push permission for `binary-cache-name`. Ignored for forks (`inputs.is_fork` blanks `attic-token` even if the caller supplies a token).

**Safe by default.** Until a consumer opts in, CI cannot apply. Pass `preview_only: false` only when you intend `pulumi up` on `main` (stage) and `v*` tags (prod).

#### Drift alerts

`drift_mode` turns an out-of-sync stack into a failed check: that stack's matrix job goes red with an error annotation.

| `drift_mode`    | Fails when                                                                  |
| --------------- | --------------------------------------------------------------------------- |
| `off` (default) | Never fails on changes                                                      |
| `code`          | The preview shows changes: the code differs from Pulumi state               |
| `live`          | Same, but the preview refreshes first, so out-of-band changes count as well |

- `live` uses `pulumi preview --refresh`, which reads real infrastructure and writes no state. A stack whose resources cannot be refreshed safely goes in `drift_no_refresh_projects` and gets the `code` check.
- A preview whose change count cannot be read fails as `unknown`, so a broken JSON preview cannot pass.
- A stack this run has just deployed with `pulumi up` is not failed.
- Use `push` to `main` for `code`, and add a `schedule` trigger for `live` to catch changes made outside Pulumi.

`drift_issues: true` also files drift as GitHub issues. The caller must grant `issues: write`.

- Each drifted `(project, stack)` gets one issue, labeled `pulumi-drift`. The label is created if it is missing.
- A drifted stack is `drift`, `unknown` or `preview-failed`.
- The issue body shows each mode's latest status and the resources that would change. Its state is kept in a marker comment.
- While drift persists, each run updates the body. A comment is posted only when a mode's status changes.
- The issue closes when every mode that reported a problem has a clean run again. A clean `code` run cannot close drift that only `live` saw.
- Only runs on the default branch count, and a stack the run deployed is ignored.
- Reconcile is commit-SHA-aware: the hidden marker stores a per-mode `sha` from the workflow run that last updated that mode, and the marker survives the issue closing. A result whose commit is behind the stored one, or diverged with an older committer time, is skipped instead of closing, updating or (when the issue was closed by a newer run) reopening, so a slow stale run cannot override a newer result. Skipped stacks are counted and listed as `skipped (stale run)` in the drift-issues job summary. Run results must carry a `sha` (`record` refuses to write one without). Only markers written before this guard omit `sha`, and those still reconcile normally. Ordering uses the GitHub compare API (`contents: read`); a 404 (a force-pushed-away commit) accepts the result with a warning, any other API error fails the job. The latest closed issue for a (project, stack) is chosen by creation order (not last-updated, which a comment on an older closed issue would bump) from one page of the 100 most recently created closed drift issues shared by all stacks; a mode that the open issue has not recorded yet is ordered against that closed marker too. If a stack's closed issue is not on that page the guard cannot see it and a stale result may open an issue as before; the job logs a notice naming the stack when the page was full.
- Only the final `📋 drift issues` job has `issues: write`.

```yaml
permissions:
  contents: read
  id-token: write
  actions: write
  issues: write
jobs:
  pulumi:
    uses: jmmaloney4/sector7/.github/workflows/pulumi.yml@<sha>
    with:
      drift_mode: ${{ github.event_name == 'schedule' && 'live' || 'code' }}
      drift_issues: true
      # ...
```

#### Migrating existing callers (sector7#410)

`preview_only` now defaults to `true` (`c18c673`). A caller that used to deploy on `main` or `v*` tags now only previews unless it passes `preview_only: false`.

To keep the new default explicit in a consumer workflow (so a later `workflow_call` default change cannot silently start applying):

```yaml
# 2026-10-16: pin the sector7#410 default (preview only; no pulumi up).
preview_only: true
```

| Caller event                  | `preview_only: true` (default) | `preview_only: false`                                  |
| ----------------------------- | ------------------------------ | ------------------------------------------------------ |
| `pull_request`                | preview + artifacts            | preview + artifacts (no up; not main / not a `v*` tag) |
| `push` to `main`              | preview + artifacts            | preview, then `pulumi up` for `stage`                  |
| `push` of `v*` tag            | preview + artifacts            | preview, then `pulumi up` for `prod`                   |
| `workflow_dispatch` on `main` | preview + artifacts            | same as `push` to `main`                               |

Concurrency: preview-only runs on `main` / `v*` tags use the **preview** group. The deploy group is used only when `preview_only` is false *and* the ref is `main` or a `v*` tag. (`github.event_name` in this called workflow is the **caller** event, never `workflow_call`.)

Permissions cannot be conditional in GitHub Actions, so `deployments: write` stays on the job even for preview-only runs. This workflow does not call the GitHub Deployments API; the grant is unused unless a future step does.

#### Minimal consumer workflow (copy-paste)

```yaml
name: '☁️ pulumi'
on:
  push:
    branches:
    - main
  pull_request:
  workflow_dispatch:

permissions:
  contents: read
  packages: read
  actions: write
  deployments: write
  id-token: write
  issues: write
  pull-requests: write

jobs:
  pulumi:
    uses: jmmaloney4/sector7/.github/workflows/pulumi.yml@main
    with:
      repository: ${{ github.repository }}
      ref: ${{ github.ref }}
      google_workload_identity_provider: ${{ vars.GCP_WORKLOAD_IDENTITY_PROVIDER }}
      google_service_account_email: ${{ vars.GCP_SERVICE_ACCOUNT_EMAIL }}
      pulumi_backend_url: gs://${{ vars.PULUMI_BACKEND_BUCKET }}
      nodejs_package_manager: pnpm  # Required: "pnpm", "npm", or "none"
      # Default is true (previews only; zero chance of pulumi up).
      # Uncomment to enable stage/prod deploys:
      # preview_only: false
      # 2026-10-16: explicit pin of the sector7#410 default (optional; same as omitting).
      # preview_only: true

      # pr_number is declared on the reusable workflow but unused (nothing posts a comment).
      pr_number: ${{ (github.event_name == 'pull_request' || github.event_name == 'pull_request_target') && github.event.pull_request.number || 0 }}
      is_fork: ${{ (github.event_name == 'pull_request' || github.event_name == 'pull_request_target') && github.event.pull_request.head.repo.fork }}
```

**Required inputs:**

- `nodejs_package_manager`: Package manager for Node.js dependencies. Valid values:
  - `"pnpm"`: Use pnpm (recommended for most projects)
  - `"npm"`: Use npm
  - `"none"`: Skip dependency installation (for non-Node.js Pulumi projects)

**Optional `node_modules`** (default `"nix"`): where each job's `node_modules` comes from.

- `"nix"` (default): run `ci-node-modules-link` from the caller's `.#ci-pulumi`. It links the caller's Nix-built `node_modules` tree (read-only store paths) into the checkout instead of installing. That removes 0.45-0.66 GB of runner disk writes per preview job (measured on zeus and seven, room-of-requirement/seven#1068). Callers get the command from jackpkgs by setting `jackpkgs.nodejs.ciNodeModulesLink = true` (jackpkgs#527). It requires `nodejs_package_manager: pnpm`. The job **fails**, and never falls back to an install, if the shell lacks the command or the command refuses (for example, its lockfile differs from the one the tree was built from).
- `"pnpm"`: install with `nodejs_package_manager` on every job (`pnpm install --frozen-lockfile` or `npm ci`). This is the opt-out, and the mode an `npm` caller must pass.
- With `nodejs_package_manager: "none"`, neither mode does anything.

**Caller flake contract:** The workflow requires a `ci-pulumi` dev shell in the caller repository. That shell must provide `pulumi`, `jq`, and the selected Node.js package manager (`pnpm` or `npm`); with `node_modules: nix` (the default), it must also provide `ci-node-modules-link` when `nodejs_package_manager` is `"pnpm"`. When `nodejs_package_manager` is `"none"`, no Node.js package manager is required.

**Note**: Ensure each Pulumi stack defines `gcp:project` in its stack configuration to specify the target GCP project.

### 🤖 `claude.yml`

- **Path**: `.github/workflows/claude.yml` (callable-only)
- **Purpose**: Automated Claude AI assistant for GitHub issues and comments
- **Important**: Put all event-based `if:` conditions in the caller workflow. The reusable workflow runs under `workflow_call` and does not have access to original event payloads.
- **Required inputs**:
  - **repository**: Repository to checkout (`owner/repo`), typically `${{ github.repository }}`
  - **ref**: Git ref to build, typically `${{ github.ref }}`
- **Optional inputs**:
  - **runs-on**: Defaults to `["self-hosted","heavy"]`. Runner label (e.g., `ubuntu-latest`) or a self-hosted label list. Self-hosted ARC runners must include a tier label: `light` or `heavy` (for example `["self-hosted","heavy"]`).

#### Minimal consumer workflow (copy-paste)

```yaml
name: 🤖 claude

on:
  issue_comment:
    types: [created]
  pull_request_review_comment:
    types: [created]
  issues:
    types: [opened, assigned]
  pull_request_review:
    types: [submitted]

permissions:
  contents: read
  pull-requests: read
  issues: read
  id-token: write
  actions: read

jobs:
  claude:
    # Gate on event context in the caller
    if: |
      (github.event_name == 'issue_comment' &&
       (contains(github.event.comment.body, '@claude') || contains(github.event.comment.body, '@Claude') || contains(github.event.comment.body, '@CLAUDE')) &&
       !(contains(github.event.comment.body, 'claude review') || contains(github.event.comment.body, 'Claude review') || contains(github.event.comment.body, 'CLAUDE REVIEW'))) ||
      (github.event_name == 'pull_request_review_comment' &&
       (contains(github.event.comment.body, '@claude') || contains(github.event.comment.body, '@Claude') || contains(github.event.comment.body, '@CLAUDE')) &&
       !(contains(github.event.comment.body, 'claude review') || contains(github.event.comment.body, 'Claude review') || contains(github.event.comment.body, 'CLAUDE REVIEW'))) ||
      (github.event_name == 'pull_request_review' &&
       (contains(github.event.review.body, '@claude') || contains(github.event.review.body, '@Claude') || contains(github.event.review.body, '@CLAUDE')) &&
       !(contains(github.event.review.body, 'claude review') || contains(github.event.review.body, 'Claude review') || contains(github.event.review.body, 'CLAUDE REVIEW'))) ||
      (github.event_name == 'issues' &&
       ((contains(github.event.issue.body, '@claude') || contains(github.event.issue.body, '@Claude') || contains(github.event.issue.body, '@CLAUDE')) ||
        (contains(github.event.issue.title, '@claude') || contains(github.event.issue.title, '@Claude') || contains(github.event.issue.title, '@CLAUDE'))) &&
       !((contains(github.event.issue.body, 'claude review') || contains(github.event.issue.body, 'Claude review') || contains(github.event.issue.body, 'CLAUDE REVIEW')) ||
         (contains(github.event.issue.title, 'claude review') || contains(github.event.issue.title, 'Claude review') || contains(github.event.issue.title, 'CLAUDE REVIEW'))))
    uses: jmmaloney4/sector7/.github/workflows/claude.yml@main
    with:
      repository: ${{ github.repository }}
      ref: ${{ github.ref }}
    secrets:
      CLAUDE_CODE_OAUTH_TOKEN: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
```

### 👀 `claude-review.yml`

- **Path**: `.github/workflows/claude-review.yml` (callable-only)
- **Purpose**: Automated Claude AI code review triggered by "claude review" comments
- **Important**: Gate on event context in the caller workflow. The reusable workflow runs under `workflow_call` and cannot read `github.event.comment.*`.
- **Required inputs**:
  - **repository**: Repository to checkout (`owner/repo`), typically `${{ github.repository }}`
  - **ref**: Git ref to build, typically `${{ github.ref }}`
- **Optional inputs**:
  - **runs-on**: Defaults to `["self-hosted","heavy"]`. Runner label (e.g., `ubuntu-latest`) or a self-hosted label list. Self-hosted ARC runners must include a tier label: `light` or `heavy` (for example `["self-hosted","heavy"]`).
- **Required secrets**:
  - **CLAUDE_CODE_OAUTH_TOKEN**: Claude Code OAuth token for authentication

#### Minimal consumer workflow (copy-paste)

```yaml
name: 👀 claude review

on:
  issue_comment:
    types: [created]
  pull_request_review_comment:
    types: [created]

permissions:
  contents: read
  pull-requests: read
  issues: read
  id-token: write
  actions: read

jobs:
  claude-review:
    # Only run when someone comments "claude review" on a pull request
    if: |
      (github.event_name == 'issue_comment' &&
       github.event.issue.pull_request &&
       (contains(github.event.comment.body, 'claude review') || contains(github.event.comment.body, 'Claude review') || contains(github.event.comment.body, 'CLAUDE REVIEW')) &&
       !contains(github.event.comment.body, 'no claude review') &&
       !contains(github.event.comment.body, 'disable claude review') &&
       !contains(github.event.comment.body, 'claude review is not needed')) ||
      (github.event_name == 'pull_request_review_comment' &&
       (contains(github.event.comment.body, 'claude review') || contains(github.event.comment.body, 'Claude review') || contains(github.event.comment.body, 'CLAUDE REVIEW')) &&
       !contains(github.event.comment.body, 'no claude review') &&
       !contains(github.event.comment.body, 'disable claude review') &&
       !contains(github.event.comment.body, 'claude review is not needed'))

    uses: jmmaloney4/sector7/.github/workflows/claude-review.yml@main
    with:
      repository: ${{ github.repository }}
      ref: ${{ github.ref }}
    secrets:
      CLAUDE_CODE_OAUTH_TOKEN: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
```

### 🧾 `adr-management.yml`

- **Path**: `.github/workflows/adr-management.yml` (callable-only)
- **Purpose**: Reserve ADR numbers and comment on PRs when ADR numbers conflict. By default a placeholder ADR file is pushed to the base branch; with `reservation_ref` the numbers are claimed in a registry on a branch the bot owns instead, and the base branch is never written ([reservation registry](#reservation-registry-reservation_ref))
- **Important**: This workflow runs under `workflow_call`, so the caller must pass PR context (`pr_number`, `pr_url`, and a PR head `ref`).
- **Required inputs**:
  - **repository**: Repository to checkout (`owner/repo`), typically `${{ github.repository }}`
  - **ref**: PR head ref to operate on (recommended: `refs/pull/${{ github.event.pull_request.number }}/head`)
  - **pr_number**: Pull request number (for commenting)
  - **pr_url**: Pull request URL (for placeholder content)
- **Optional inputs**:
  - **runs-on**: Runner label(s) (defaults to `["self-hosted","heavy"]`). Self-hosted ARC runners must include a tier label: `light` or `heavy`.
  - **base_ref**: Base branch/ref to compare against (defaults to `main`)
  - **adr_glob**: ADR file glob to watch (defaults to `docs/internal/designs/*.md`, this repo's ADR directory; pass the consumer's)
  - **post-generate-command**: Optional bash run after the placeholder stub is written and before commit (forwarded to `create-adr-placeholder`; default empty)
  - **commit_message**: Custom commit message for the placeholder commit (default empty)
  - **reservation_ref**: Branch that holds the reservation registry (e.g. `adr-reservations`; default empty). When set, no placeholder is written; see [reservation registry](#reservation-registry-reservation_ref)
  - **expected_head**: Full sha of the pull request head this run is for (default empty). On `pull_request` and `pull_request_target` callers the workflow defaults to `github.event.pull_request.head.sha`. Non-PR `workflow_call` callers in reservation mode must pass this explicitly; the action refuses an empty value rather than guessing from `github.event.after`.

The reusable workflow's `Create and push placeholder` step calls the composite action
`.github/actions/create-adr-placeholder` (also usable directly from a caller workflow) and forwards the `post-generate-command` input to it.

#### Placeholder stub shape (formatter-clean)

Stubs are written to match what **mdformat** and **treefmt** expect on a clean tree:

- YAML front matter with `id`, `title`, `status: proposed`, and `date` (UTC `YYYY-MM-DD`).
- `title` is a YAML plain scalar when safe; quoted only when YAML would mis-parse it (for example titles containing `: `, trailing `:`, whitespace-free titles that contain a digit, bool/null-like tokens, or other YAML 1.1 edge cases). Plain titles such as `Plain Title` stay unquoted.
- A blank line after the closing `---`, then `# ADR <n>: <title>`, another blank line, metadata lines, the related PR link, and the standard placeholder body.
- A trailing newline at end of file.

#### Composite action: `create-adr-placeholder`

- **Path**: `.github/actions/create-adr-placeholder`
- **Inputs** (in addition to `adr_files`, `pr_url`, and the existing optional fields): **`post-generate-command`** (default empty).

When non-empty, the action runs the value as a **bash** command in the consumer checkout after writing stub(s) and before commit/push. Empty skips the hook. If the command fails, the action exits without committing or pushing. After a successful hook, staging is limited to the stub file(s) this action wrote plus paths the hook created or modified; pre-existing dirty or untracked files the hook did not touch stay unstaged. The hook expects a clean checkout and does not preserve pre-existing staged changes.

Example hook (also cited in `action.yml`):

```yaml
- uses: jmmaloney4/sector7/.github/actions/create-adr-placeholder@main
  with:
    adr_files: /tmp/new_adrs.txt
    pr_url: ${{ github.event.pull_request.html_url }}
    pr_number: ${{ github.event.pull_request.number }}
    base_branch: main
    post-generate-command: nix fmt && python scripts/generate_internal_indexes.py
```

When you call `adr-management.yml`, pass the same `post-generate-command` value on the workflow's `with:` map (see below) instead of invoking the composite action directly.

#### Reservation registry: `reservation_ref`

Set `reservation_ref` when a bot commit on the base branch is unwanted. A consumer that merges only through a merge train is requeued by every commit that lands on the base branch while its batch is gating, so for it a placeholder per ADR costs more than the number it reserves. In this mode the base branch is never written, and `commit_message` and `post-generate-command` are not used.

- **Registry**: `reservations.tsv` on the reservation branch, an orphan branch created on the first claim. One row per number claimed by an open pull request: the number, the path of the ADR file that pull request adds, the pull request number, and the date reserved (UTC). Read it with `gh api "repos/<owner>/<repo>/contents/reservations.tsv?ref=adr-reservations" --jq .content | base64 -d`.
- **A number is taken** when a file with it is on `base_ref`, or when another open pull request holds a row for it. The status comment names the holder (`reserved by #7514` with its path, or `already on main` with the file there) and the job fails.
- **One claim, one push**: a run replaces the whole file in a single fast-forward-only push, so two runs that want one number cannot both get it. The run that loses the push reads the registry again (up to five times), finds the winner's row, and reports the conflict without writing.
- **Rows are dropped** once they protect nothing: the number has reached `base_ref`, the pull request is no longer open, or the pull request no longer adds the file (it was renamed, renumbered, or removed). For other open pull requests, each run asks GitHub whether the owner still adds the reserved path (`gh api .../pulls/<n>/files`, `status` is `added`, `renamed`, or `copied`); one lookup per owner per run. A truncated listing that omits the reserved path is inconclusive and the row is kept. Every run drops whatever it reads, so a number is not held by a closed pull request. A path-filtered trigger may delay that drop until another pull request's run lists the stale owner, or until the owner closes or its number reaches `base_ref`. Every row a run drops is listed in the `released_numbers` output (comma-separated, sorted; empty when nothing was released).
- **Sticky status comment**: after each run the workflow posts or updates one pull request comment marked `<!-- adr-status-bot -->`. The step runs with `if: always()`. When no conflict was reported and the conflict-check step's outcome is not `success` (the check failed, was cancelled, or an earlier step prevented it from succeeding), the comment body is `**ADR check did not finish.** A step before the conflict check failed, so no number was checked; see the job log`. When `released_numbers` is non-empty, comments that report a passed conflict check append ``  Released previously reserved ADR number(s) <numbers> from `<reservation_ref>`. `` That release sentence is not added when the comment reports a conflict, a failed reservation, a skipped stale reservation, or an unfinished check.
- **A superseded run writes nothing**: when the pull request's head has moved on by the time a run is about to write, the run for the newer head owns the claim and the comment says so. A head that cannot be read fails the job instead of reading as not moved.
- **The checkout must be the pull request's head**: the workflow passes `expected_head`, the head the event named, and the action fails before writing when its checkout is neither that commit nor the pull request's current head. Otherwise a caller that checked out something else (the merge ref, say) would read as superseded on every run and never reserve anything.
- **Not enforced at merge**: like the placeholder stub, the registry is checked when this workflow runs for a pull request, not when the pull request merges.
- **Delete the reservation branch and every claim is lost.** The next claim recreates it as an orphan branch, so a number held by an open pull request looks free until that pull request's next run claims it again.

The step needs a token that can push the reservation branch (`contents: write`). A run whose token is read-only, such as a pull request from a fork under the `pull_request` event, fails the reservation step; the comment says nothing was written.

The step is the composite action `.github/actions/reserve-adr-numbers`. Its inputs are `adr_files` (a file listing the ADR files the pull request adds, one per line; may be empty), `base_ref`, `reservation_ref`, `adr_glob`, `pr_number`, `expected_head` (the full sha of the pull request head the run is for), and `pr_url`, and it needs `GH_TOKEN` and `GH_REPO` in the environment. It runs in a checkout of the pull request head with the base branch fetched. Its outputs are `has_conflict`, `message` (the Markdown that names the holder), `reserved_numbers`, `released_numbers` (comma-separated, sorted ADR numbers this run dropped from the registry, including rows held by this pull request or another; empty when none were released), and `stale`.

#### Minimal consumer workflow (copy-paste)

```yaml
name: ADR Management

on:
  pull_request_target:
    types: [opened, synchronize, reopened, ready_for_review]

permissions:
  contents: write
  pull-requests: write

jobs:
  adr-management:
    if: github.actor != 'github-actions[bot]'
    uses: jmmaloney4/sector7/.github/workflows/adr-management.yml@main
    with:
      runs-on: ubuntu-latest
      repository: ${{ github.repository }}
      ref: refs/pull/${{ github.event.pull_request.number }}/head
      base_ref: ${{ github.event.pull_request.base.ref }}
      adr_glob: 'docs/internal/decisions/*.md'
      pr_number: ${{ github.event.pull_request.number }}
      pr_url: ${{ github.event.pull_request.html_url }}
      # post-generate-command: nix fmt && python scripts/generate_internal_indexes.py
      # reservation_ref: adr-reservations  # claim numbers in the registry; no stub on the base branch
```

#### Security: `pull_request_target` and fork PRs

This workflow uses `pull_request_target` so it runs even when a PR branch has
merge conflicts with the base branch. Unlike `pull_request`, `pull_request_target`
always runs in the context of the base branch — with write permissions and access
to repository secrets — **even for PRs opened from forks**.

This is the ["pwn request"](https://securitylab.github.com/resources/github-actions-preventing-pwn-requests/)
attack surface: a malicious fork PR could try to abuse the write token that
`pull_request_target` provides.

**Why this workflow is relatively safe:**

The ADR workflow only reads file *names* from the PR head — it never executes
any code from the PR branch. The only privileged operation is pushing a
placeholder commit to the base branch, or with `reservation_ref` a commit to
the reservation branch. There is no `npm install`, `make`, or shell execution
of PR-provided content. (`post-generate-command` is the caller's own command,
not the pull request's.)

**Residual risk:**

A malicious PR could craft ADR filenames designed to exploit shell handling in
the conflict-check or placeholder scripts (path traversal, injection via unusual
characters). The scripts include path safety checks to mitigate this. In the
reservation registry a file path is repeated in a commit message and a PR
comment, so a path outside `[A-Za-z0-9._-]` segments ending in `.md` is
refused rather than escaped. That rule is for the files a pull request adds. A
file already on the base branch is only read: whatever it is called, its
number is taken; the status comment names it as
`(omitted: not a path this action can repeat)` when its path is outside that
rule.

**Available mitigations (recommended for public repos):**

1. **Require approval for fork PRs** — Go to **Settings → Actions → General →
   Fork pull request workflows** and select _"Require approval for all outside
   collaborators"_. This forces a maintainer to manually approve each fork PR
   before any workflow runs, directly preventing untrusted code from triggering
   a `pull_request_target` workflow.

2. **Branch protection on the base branch** — Ensure the base branch has push
   restrictions enabled so that only the Actions bot (or specific actors) can
   push to it. This limits blast radius if the write token is misused.

3. **Private repos** — Fork PRs from non-members are not possible by default in
   private repositories, which eliminates this attack vector entirely.

For internal/private repos where all contributors are trusted, the risk profile
is the same as a standard `pull_request` workflow.

## sector7 repo maintenance

### Nested self-pins

Reusable workflows pin nested `uses:` targets (for example `push-nix-image.yml` inside `nix.yml`) by full commit SHA so a caller's workflow pin fixes the whole closure (zeus#5442). On pull requests, workflow **`nested-pins.yml`** runs **`check-nested-pins.sh`**: every nested pin of `jmmaloney4/sector7` must be a commit on the PR's history whose `.github/` tree matches that commit — a stale pin fails with which file changed and must be bumped.

### Release tool (`scripts/release/release.py`)

For numbered `v0.N.P` cuts, **`scripts/release/release.py`** prepares the changelog pull request and publishes the annotated tag and GitHub release. Dry run is the default (no branches, commits, tags, or releases); pass **`--apply`** to execute.

| Subcommand | Purpose |
| ---------- | ------- |
| `prepare --version v0.N.P [--date YYYY-MM-DD] [--check NAME] [--apply]` | Refuses unless the tree is clean at `origin/main`, the tag is absent locally and on origin, the check (default `nix / ✅ nix gate`) is green on HEAD, and `CHANGELOG.md` has non-empty `## [Unreleased]` with no `## [<version>]` yet. `--apply` creates branch `release-tool/<version>`, moves Unreleased under `## [<version>] - <date>`, commits, pushes, and opens the PR. |
| `publish --version v0.N.P --commit SHA [--check NAME] [--apply]` | Refuses unless the tree is clean, `SHA` is a **merge commit** (two parents) on `origin/main` with the check green, the tag is absent, and `CHANGELOG.md` at `SHA` has empty Unreleased and a non-empty version section. `--apply` creates the annotated tag, pushes it, and creates the GitHub release from that section's notes. |

Exit codes: `0` ok, `1` refusal (message names the rule), `2` usage error. Each subprocess times out after 60 seconds. Validated by flake check **`checks.release-tool`**.

## Job timeouts

Every job of a reusable workflow here has a `timeout-minutes`, set from a caller-overridable input. GitHub's default is 360 minutes, and a hung job holds its runner (and the Kueue slot behind it) for all of it: on 2026-12-23 `push-image` jobs hung over two hours on nix's blocking garbage-collector lock, and 27 seven pulumi stack jobs held runners for up to 2 h 14 min (room-of-requirement/seven#1633). The defaults are hang backstops, about twice the p95 of recent successful runs, not performance budgets. A timed-out job is reported as `cancelled`.

| Workflow                                                | Input                                                                             | Default     | Covers                                                                                                                                                          |
| ------------------------------------------------------- | --------------------------------------------------------------------------------- | ----------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `push-nix-image.yml`                                    | `timeout-minutes`                                                                 | 45          | `push-image`                                                                                                                                                    |
| `nix.yml`                                               | `detect-timeout-minutes`, `build-timeout-minutes`, `gate-timeout-minutes`         | 90, 240, 10 | detect, build-first/build, gate                                                                                                                                 |
| `nix.yml`                                               | `publish-timeout-minutes`                                                         | 60          | each `publish-listed-images` job. `build-and-push-images` is a `uses:` job and takes no timeout; `push-nix-image.yml` bounds it, from the pin `nix.yml` carries |
| `nix-warm.yml`                                          | `timeout-minutes`                                                                 | 240         | `warm`                                                                                                                                                          |
| `pulumi.yml`                                            | `detect-timeout-minutes`, `stack-timeout-minutes`, `drift-issues-timeout-minutes` | 20, 60, 20  | detect, each stack job, drift issues                                                                                                                            |
| `pnpm.yml`                                              | `check-timeout-minutes`, `publish-timeout-minutes`                                | 20, 60      | analyze and verify-lockfile; each publish job                                                                                                                   |
| `rust.yml`                                              | `timeout-minutes`                                                                 | 60          | each of cargo check, test and clippy                                                                                                                            |
| `adr-management.yml`                                    | `timeout-minutes`                                                                 | 20          | `manage-adrs`                                                                                                                                                   |
| `add-to-project.yml`, `claude.yml`, `claude-review.yml` | `timeout-minutes`                                                                 | 60          | the one job                                                                                                                                                     |

`stack-timeout-minutes` also bounds a caller's `pulumi up` (`preview_only: false`), and cancelling an apply mid-way leaves pending operations in the stack. The 60 min default is sized from preview-only runs (under 13 min); a caller whose applies can run longer must raise it explicitly when it bumps its pin.

The `pulumi-setup-v2` action's gcloud probe (`nix develop .#ci-pulumi --command ...`) runs under `timeout -k 30 600`. A timeout takes the same branch as a devshell without gcloud: the job installs the Cloud SDK with `setup-gcloud` and goes on.

## Usage Notes

- All workflows are designed to be called from other repositories using the `uses:` syntax
- Required inputs must be provided by the calling workflow
- Workflows automatically checkout the specified repository and ref
- For production use, consider pinning to specific releases instead of `@main`
