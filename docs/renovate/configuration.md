# Configuring Renovate Presets

Everything the presets set, and where to change it. The sources are
[`renovate/*.json`](../../renovate/); a consumer repo inherits them by extending
`all.json` and can override any value in its own `.github/renovate.json5`.

- [Shared defaults](#shared-defaults-defaultjson)
- [Schedules](#schedules)
- [Automerge & rate limits](#automerge--rate-limits)
- [Stability delay & digest pinning](#stability-delay--digest-pinning)
- [PR groups](#pr-groups-minor-patch-automergejson)
- [Major updates](#major-updates-major-updatesjson)
- [Security alerts](#security-alerts-securityjson)
- [Lock-file maintenance](#lock-file-maintenance-lock-maintenancejson)
- [Custom managers](#custom-managers)
- [Overriding in a consumer repo](#overriding-in-a-consumer-repo)

## Shared defaults (`default.json`)

The base every consumer inherits.

| Key                         | Value                                                                                                                                                                   | Role                                                                                                                                                           |
| --------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `extends`                   | `config:best-practices`, `:semanticCommits`, `helpers:pinGitHubActionDigestsToSemver`, `:enableVulnerabilityAlertsWithLabel(security)`, `:pinAllExceptPeerDependencies` | Renovate's recommended baseline + semantic commit messages + digest-pin GitHub Actions to a semver comment + vuln alerts + pin all deps except peer deps.      |
| `timezone`                  | `America/Chicago`                                                                                                                                                       | Anchors every `schedule` window.                                                                                                                               |
| `schedule`                  | `["before 4:00 am"]`                                                                                                                                                    | Global daily update window. See [Schedules](#schedules).                                                                                                       |
| `prHourlyLimit`             | `2`                                                                                                                                                                     | At most 2 new PRs an hour (2026-12-24: 8 garden PRs at once queued ~240 heavy CI jobs).                                                                        |
| `prConcurrentLimit`         | `3`                                                                                                                                                                     | At most 3 open Renovate PRs at a time; the rest wait under Rate-Limited.                                                                                       |
| `rebaseWhen`                | `conflicted`                                                                                                                                                            | Only rebase a branch when it actually conflicts (avoids churn).                                                                                                |
| `automergeType`             | `pr`                                                                                                                                                                    | How a merge would happen if a consumer re-enabled automerge: Renovate merges the PR itself (not GitHub native auto-merge). Shared presets leave automerge off. |
| `automergeStrategy`         | `merge`                                                                                                                                                                 | Merge commit, matching the house preference. Unused while automerge is off.                                                                                    |
| `platformAutomerge`         | `false`                                                                                                                                                                 | Do **not** use GitHub's native auto-merge.                                                                                                                     |
| `rangeStrategy`             | `pin`                                                                                                                                                                   | Pin exact versions rather than widening ranges.                                                                                                                |
| `minimumReleaseAge`         | `4 days`                                                                                                                                                                | Stability delay before an update is proposed.                                                                                                                  |
| `internalChecksFilter`      | `strict`                                                                                                                                                                | Hold updates that haven't cleared internal checks (e.g. the stability delay) instead of opening them early.                                                    |
| `pinDigests`                | `true`                                                                                                                                                                  | Pin image/action digests and keep them refreshed.                                                                                                              |
| `dependencyDashboard`       | `true`                                                                                                                                                                  | Maintain the "Renovate Dashboard 🤖" tracking issue.                                                                                                           |
| `dependencyDashboardTitle`  | `Renovate Dashboard 🤖`                                                                                                                                                 | Title of that issue.                                                                                                                                           |
| `dependencyDashboardLabels` | `["chore/deps"]`                                                                                                                                                        | Labels on that issue.                                                                                                                                          |
| `labels`                    | `["chore/deps", "renovate"]`                                                                                                                                            | Default labels on every PR.                                                                                                                                    |
| `commitMessagePrefix`       | `deps: `                                                                                                                                                                | Commit/PR title prefix.                                                                                                                                        |
| `commitMessageAction`       | `update`                                                                                                                                                                | Verb in the commit message.                                                                                                                                    |
| `prHeader` / `prFooter`     | (boilerplate)                                                                                                                                                           | Header/footer text on every PR body.                                                                                                                           |
| `nix.enabled`               | `true`                                                                                                                                                                  | Turn on Renovate's built-in Nix manager.                                                                                                                       |

### Repo-wide `packageRules` in `default.json`

These apply across all ecosystems (not per-group):

| Match                                                              | Effect                    | Why                                                                                                            |
| ------------------------------------------------------------------ | ------------------------- | -------------------------------------------------------------------------------------------------------------- |
| `jmmaloney4/sector7` action refs (`/^jmmaloney4\/sector7($\|\/)/`) | `minimumReleaseAge: null` | First-party refs skip the stability delay. They are **still digest-pinned** via the global `pinDigests: true`. |
| `matchDepTypes: ["requires-python"]`                               | `enabled: false`          | `requires-python` is managed by hand per project as a capped minor range (e.g. `>=3.13,<3.14`).                |
| `**/docs/**`                                                       | `enabled: false`          | Archived reference material, not actively maintained.                                                          |
| `**/dbt_packages/**`                                               | `enabled: false`          | Vendored dbt package code, not maintained here.                                                                |

## Schedules

- **Global:** `schedule: ["before 4:00 am"]` in `default.json`, in `America/Chicago`. Renovate creates, updates, and merges branches only inside this daily window.
- **All PR groups inherit the global schedule.** As of the cleanup in
  `minor-patch-automerge.json`, there are **no per-group `schedule` overrides** —
  every group runs `before 4:00 am`.
- **Lock-file maintenance** runs weekly: `before 4:00 am on Sunday`.
- **Security / vulnerability alerts bypass the schedule** — Renovate raises them
  as soon as an advisory lands, regardless of the window.

To change the window for everyone, edit `schedule` in `default.json`. To change
it for one consumer, set `schedule` in that repo's config.

## Automerge & rate limits

**Automerge is off in every shared preset.** Hosted Renovate cannot refresh
fixed-output-derivation hashes, so extending these presets does not automerge.
`automergeType: "pr"` and `platformAutomerge: false` in `default.json` only
describe how a merge would happen if a consumer re-enabled automerge; they do
not merge anything on their own.

Kill switches (all `automerge: false`):

- Top-level `automerge` plus a last `packageRules` catch-all
  `{ matchPackageNames: ["*"], automerge: false }` in `all.json`
- Every ecosystem group in `minor-patch-automerge.json` (legacy filename —
  grouping only; it does not automerge)
- `vulnerabilityAlerts` in `default.json` and `security.json`
- `lockFileMaintenance` in `lock-maintenance.json`
- All major updates in `major-updates.json`

Which updates automerge: **none** from these presets. A consumer can still
re-enable automerge in its own config (repo `packageRules` are appended after
presets, so they can beat `all.json`'s catch-all). Nested keys such as
`lockFileMaintenance` and `vulnerabilityAlerts` are not flipped by that
catch-all; they are already `false` on those objects.

If a consumer does re-enable automerge, `automergeType: "pr"` +
`platformAutomerge: false` means **Renovate itself** merges during one of its
own runs, and only once the branch is **fully green**. See
[faq → Why didn't my automerge PR merge?](./faq.md#why-didnt-my-automerge-pr-merge).

**Rate limits.** `prHourlyLimit: 2` and `prConcurrentLimit: 3`. They were `0`
(unlimited) until 2026-12-24, when eight garden dependency PRs opened inside one
hour and queued about 240 heavy CI jobs at once. `0` is the explicit "no limit"
sentinel, and *deleting* the keys does not mean unlimited: Renovate would fall
back to its built-in defaults (`2`/hour, `10` concurrent). A repo that needs
more overrides them in its own config; the `schedule` (`before 4:00 am`
America/Chicago) already keeps new PRs off-peak.

## Stability delay & digest pinning

- `minimumReleaseAge: "4 days"` with `internalChecksFilter: "strict"` holds each
  update until its release is 4 days old; until then it sits under **Pending
  Status Checks** on the dashboard. sector7's own action refs are exempt
  (`minimumReleaseAge: null`).
- `pinDigests: true` pins Docker image and GitHub Action digests (e.g.
  `actions/checkout@v4.2.0@<sha256>`) and refreshes them. Combined with
  `helpers:pinGitHubActionDigestsToSemver`, actions are pinned to a digest with a
  human-readable semver comment. sector7's own refs are **also** digest-pinned
  (they only skip the stability delay, not the pinning).

## PR groups (`minor-patch-automerge.json`)

This filename is **legacy**. The file still buckets minor, patch, and (for
Actions) digest updates into ecosystem groups so related bumps travel together
in one PR. **It does not automerge.** Every group sets `automerge: false`.
**All inherit the global `before 4:00 am` schedule.** The catch-all
JS/TS group is declared first so the specific groups below it win for their
packages.

| Group                       | Matches                                                                      | Update types             | Automerge   | Extra labels          |
| --------------------------- | ---------------------------------------------------------------------------- | ------------------------ | ----------- | --------------------- |
| **JS/TS Dependencies**      | manager `npm` (catch-all)                                                    | minor, patch, pin        | ❌ (manual) | `deps/npm`            |
| **Rust Dependencies**       | manager `cargo`, datasource `crate`                                          | minor, patch             | ❌ (manual) | —                     |
| **Python Dependencies**     | `pip_requirements`/`pip_setup`/`pipenv`/`poetry`/`pep621`, datasource `pypi` | minor, patch             | ❌ (manual) | —                     |
| **Node.js Core**            | `@types/node`, `node`, `ts-node`                                             | minor, patch             | ❌ (manual) | —                     |
| **TypeScript Dependencies** | `typescript`, `@types/*`                                                     | minor, patch             | ❌ (manual) | —                     |
| **Arrow Ecosystem**         | `arrow*`, `parquet*`                                                         | minor, patch             | ❌ (manual) | —                     |
| **Docker Images**           | datasource `docker`                                                          | minor, patch             | ❌ (manual) | `deps/docker`         |
| **Helm Releases**           | datasource `helm`                                                            | minor, patch             | ❌ (manual) | `deps/helm`           |
| **GitHub Actions**          | manager `github-actions`, datasources `github-tags`/`github-digest`          | minor, patch, **digest** | ❌ (manual) | `deps/github-actions` |
| **Pulumi Dependencies**     | `@pulumi/*`, `pulumi*`                                                       | minor, patch             | ❌ (manual) | `deps/pulumi`         |
| **Nix Dependencies**        | manager `nix`                                                                | minor, patch             | ❌ (manual) | —                     |
| **Nix PyPI Dependencies**   | datasource `pypi` in `nix/**/*.nix`                                          | minor, patch             | ❌ (manual) | `deps/nix/pypi`       |
| **Nix GitHub Dependencies** | datasource `github-releases` in `nix/**/*.nix`                               | minor, patch             | ❌ (manual) | `deps/nix/github`     |

There is also a non-group rule: Pulumi npm updates touching a `pnpm-lock.yaml`
get `postUpdateOptions: ["pnpmDedupe"]` so the lockfile is deduplicated after the
bump.

> The former **Testing Dependencies** group (`jest`, `@types/jest`) was removed —
> we use vitest, which already flows into the **JS/TS Dependencies** catch-all.

## Major updates (`major-updates.json`)

| Setting            | Value                                                  | Role                                          |
| ------------------ | ------------------------------------------------------ | --------------------------------------------- |
| `matchUpdateTypes` | `["major"]`                                            | Applies to every major bump in any ecosystem. |
| `groupName`        | `null`                                                 | **Ungrouped** — each major gets its own PR.   |
| `automerge`        | `false`                                                | Always needs a human.                         |
| `prPriority`       | `10`                                                   | Surfaced above routine updates.               |
| `reviewers`        | `["jmmaloney4"]`                                       | Requests review.                              |
| `labels`           | `major-update`, `deps/major`, `chore/deps`, `renovate` | For triage.                                   |

## Security alerts (`security.json`)

`vulnerabilityAlerts` is enabled with `automerge: false` and labels `security`,
`vulnerability`, `deps/security`, `renovate`. Security updates **bypass the
schedule** but still need a human merge. (The same block is also present in
`default.json`; this preset keeps it usable standalone.)

## Lock-file maintenance (`lock-maintenance.json`)

`lockFileMaintenance` is enabled, `automerge: false`, scheduled
`before 4:00 am on Sunday` (weekly). A nested rule sets `allowedVersions: ">=0"`
for the `nix` manager so lock refreshes aren't version-constrained. This nested
key is not overridden by `packageRules`, which is why it is set false here and
not only in `all.json`.

## Custom managers

These presets teach Renovate to find dependencies that its built-in managers
miss. They only **detect**; the detected updates flow through the groups above.

| Preset                          | Detects                                                                                                           | Annotation / pattern                                                                                                                                                                                                                |
| ------------------------------- | ----------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `nix.json`                      | `fetchPypi` packages, `mkHelmChartFromGitHub` chart versions, and `nix run github:owner/repo/<ref>` pins in `.sh` | Structural regex over `nix/**/*.nix` and shell scripts. Nix SRI hashes are matched but **not** rewritten — recompute by hand before merge (`docs/internal/designs/023-renovate-nix-manual-hash-recompute.md`).                      |
| `pulumi.json`                   | Versions in `Pulumi.*.yaml`                                                                                       | Inline comment `# renovate: datasource=… depName=… registryUrl=…` above a `…Version: x.y.z` line.                                                                                                                                   |
| `docker-images.json`            | Container-image string literals in `.ts` sources                                                                  | Inline `// renovate: datasource=docker [versioning=…]` on the line above the `"repo:tag"` literal. Digest pinned + refreshed via `pinDigests`.                                                                                      |
| `yaml-manifests.json`           | Container images and Helm chart versions in `.yaml`                                                               | Images: `# renovate: datasource=docker` above an `image:` line. Helm: `# renovate: datasource=helm depName=<chart> [registryUrl=<url>] [versioning=<scheme>]` above a `version:` line — **fields are order-sensitive** (see below). |
| `sector7-release-tarballs.json` | `@jmmaloney4/sector7` release-tarball URLs in `package.json`                                                      | Rewrites the GitHub Release asset URL; lockfile regen left to Renovate's normal flow. `minimumReleaseAge: null` (internal).                                                                                                         |

> **RE2 / Helm annotation order.** Renovate compiles `customManagers`
> `matchStrings` with **RE2, which has no lookahead** (`(?=…)`). The Helm manager
> therefore requires its annotation fields in fixed order —
> `datasource=helm depName=<chart> [registryUrl=<url>] [versioning=<scheme>]`.
> Out-of-order fields won't match. See
> [faq → Why does my Helm annotation not match?](./faq.md#why-does-my-helm-annotation-not-match).

## Overriding in a consumer repo

Settings declared directly in a repo's `.github/renovate.json5` override anything
inherited from a preset (Renovate merge precedence). Typical overrides:

```json5
{
  extends: ["github>jmmaloney4/sector7//renovate/all.json"],
  // run any time instead of only before 4am
  schedule: ["at any time"],
  // raise this repo's concurrency cap above the preset's 3
  prConcurrentLimit: 5,
}
```

See [workflows](./workflows.md) for adopting the presets, pinning to a release,
and adding a new group.
