// Pulumi drift issues: one GitHub issue per drifted (project, stack).
//
// record() runs in each stack's matrix job and writes that stack's result as a
// JSON file. reconcile() runs once after the matrix and brings the repo's
// `pulumi-drift` issues in line with the results:
//
//   drift, unknown or preview-failed  -> open an issue (or update the open one)
//   clean                             -> record it; close the issue once every
//                                        mode that reported a problem is clean
//   deployed                          -> ignored (the run applied the stack)
//
// The issue body carries its own state in a marker comment, so reconcile needs
// no other storage. Modes are tracked separately: a clean `code` run proves
// nothing about drift that only a `live` (refreshed) run can see, so it cannot
// close an issue opened by `live`. Comments are posted only when a mode's status
// changes, so a stack that stays drifted under a daily schedule does not spam.
//
// Only results from the repository's default branch count: a preview of a
// branch says nothing about what is deployed.
//
// Ordering (sector7#488): runs overlap, and a run on an older commit can finish
// after a newer one. Every mode's entry in the marker records the commit it came
// from, and a result is applied only if its commit is the same as or a
// descendant of the recorded one (GitHub compare API). A result that is behind
// (or diverged and older) is dropped before anything is opened, updated or
// closed, so the marker's sha only ever moves forward. The marker survives the
// issue closing, so the same check covers "no open issue": a late stale drift
// result must not reopen what a newer clean run just closed.
//
// Runs under actions/github-script (CommonJS, Node built into the runner), so
// callers need no gh, jq or python on the runner.

"use strict";

const fs = require("fs");
const path = require("path");

const MARKER = "sector7-pulumi-drift";
const LABEL = "pulumi-drift";
const PROBLEM = new Set(["drift", "unknown", "preview-failed"]);
const STATUSES = new Set([...PROBLEM, "clean", "deployed"]);
const MODES = new Set(["code", "live"]);
const MAX_CHANGES = 25;

function resultStatus({ previewOutcome, driftStatus, deployed }) {
  if (deployed) return "deployed";
  if (previewOutcome !== "success") return "preview-failed";
  return driftStatus === "clean" || driftStatus === "drift"
    ? driftStatus
    : "unknown";
}

// The resources a `pulumi preview --json` file would change, or null if unreadable.
function previewChanges(file) {
  let steps;
  try {
    steps = JSON.parse(fs.readFileSync(file, "utf8")).steps;
  } catch {
    return null;
  }
  if (!Array.isArray(steps)) return null;
  return steps
    .filter((s) => s && !["same", "read", "refresh"].includes(s.op))
    .map((s) => {
      const parts = String(s.urn || "").split("::");
      return {
        op: String(s.op),
        type: parts[parts.length - 2] || "?",
        name: parts[parts.length - 1] || "?",
      };
    });
}

function record(env) {
  const mode = env.DRIFT_MODE;
  if (!MODES.has(mode)) {
    throw new Error(`drift issues need drift_mode code or live, got "${mode}"`);
  }
  // A result with no commit cannot be ordered, so it cannot be spelled.
  if (!env.SHA) {
    throw new Error("drift issues need SHA (the commit the result came from)");
  }
  const status = resultStatus({
    previewOutcome: env.PREVIEW_OUTCOME,
    driftStatus: env.DRIFT_STATUS,
    deployed: env.UP_STAGE === "success" || env.UP_PROD === "success",
  });
  const changes =
    status === "drift" ? previewChanges(env.PREVIEW_JSON) || [] : [];
  const result = {
    project: env.PROJECT,
    stack: env.STACK,
    mode,
    status,
    changeCount: env.CHANGE_COUNT === "" ? null : Number(env.CHANGE_COUNT),
    changes: changes.slice(0, MAX_CHANGES),
    moreChanges: Math.max(0, changes.length - MAX_CHANGES),
    ref: env.REF,
    sha: env.SHA,
    runUrl: env.RUN_URL,
  };
  fs.mkdirSync(env.OUT_DIR, { recursive: true });
  fs.writeFileSync(
    path.join(env.OUT_DIR, `${env.SAFE_NAME}__${env.STACK}.json`),
    JSON.stringify(result, null, 2),
  );
  return result;
}

function readResults(dir) {
  const out = [];
  const walk = (d) => {
    if (!fs.existsSync(d)) return;
    for (const e of fs.readdirSync(d, { withFileTypes: true })) {
      const p = path.join(d, e.name);
      if (e.isDirectory()) walk(p);
      else if (e.name.endsWith(".json")) out.push(JSON.parse(fs.readFileSync(p, "utf8")));
    }
  };
  walk(dir);
  for (const r of out) {
    if (
      !r.project ||
      !r.stack ||
      !MODES.has(r.mode) ||
      !STATUSES.has(r.status) ||
      typeof r.sha !== "string" ||
      r.sha === ""
    ) {
      throw new Error(`malformed drift result: ${JSON.stringify(r)}`);
    }
  }
  return out;
}

const key = (project, stack) => `${project}\u0000${stack}`;

function parseState(body) {
  const m = String(body || "").match(
    new RegExp(`<!-- ${MARKER} (\\{.*?\\}) -->`),
  );
  if (!m) return null;
  try {
    const s = JSON.parse(m[1]);
    return s && s.project && s.stack && s.modes ? s : null;
  } catch {
    return null;
  }
}

const STATUS_TEXT = {
  clean: "in sync",
  drift: "**drift**",
  unknown: "**unknown** (the preview's change count could not be read)",
  "preview-failed": "**preview failed**",
};

function renderBody(state, latest) {
  const rows = Object.entries(state.modes)
    .sort(([a], [b]) => a.localeCompare(b))
    .map(
      ([mode, m]) =>
        `| \`${mode}\` | ${STATUS_TEXT[m.status] || m.status} | ${m.changeCount ?? ""} | [run](${m.runUrl}) |`,
    );
  const lines = [
    `Pulumi stack \`${state.project}\` (\`${state.stack}\`) is out of sync with its code on the default branch.`,
    "",
    "| mode | status | changes | last run |",
    "| --- | --- | --- | --- |",
    ...rows,
    "",
    "`code` compares the code with Pulumi state. `live` also refreshes from the real infrastructure, so it catches changes made outside Pulumi.",
  ];
  // Every drifted mode's resource list, kept in state, so an update from another
  // mode never drops the list that motivated the issue.
  for (const [mode, m] of Object.entries(state.modes).sort(([a], [b]) => a.localeCompare(b))) {
    if (m.status !== "drift" || !Array.isArray(m.changes) || m.changes.length === 0) continue;
    lines.push("", `The \`${mode}\` preview would change:`, "");
    for (const c of m.changes) {
      lines.push(`- \`${c.op}\` ${c.type} \`${c.name}\``);
    }
    if (m.moreChanges > 0) lines.push(`- …and ${m.moreChanges} more`);
  }
  lines.push(
    "",
    "To resolve: apply the stack, or change the code to match what is deployed. This issue closes itself when the next run in each mode above is clean.",
    "",
    `<!-- ${MARKER} ${JSON.stringify(state)} -->`,
  );
  return lines.join("\n");
}

// When the issue marker already records a newer result for this mode, ignore an
// older run that finished late (see sector7#488).
async function modeResultIsStale(
  github,
  { owner, repo },
  core,
  recordedSha,
  incomingSha,
) {
  if (!recordedSha || !incomingSha || recordedSha === incomingSha) {
    return false;
  }
  try {
    const { data } = await github.rest.repos.compareCommitsWithBasehead({
      owner,
      repo,
      basehead: `${recordedSha}...${incomingSha}`,
    });
    if (data.status === "behind") return true;
    if (data.status === "diverged") {
      const [incomingCommit, newerRecorded] = await Promise.all([
        github.rest.repos.getCommit({ owner, repo, ref: incomingSha }),
        github.rest.repos.getCommit({ owner, repo, ref: recordedSha }),
      ]);
      const incomingAt = Date.parse(incomingCommit.data.commit.committer.date);
      const recordedAt = Date.parse(newerRecorded.data.commit.committer.date);
      if (incomingAt < recordedAt) return true;
    }
    return false;
  } catch (e) {
    if (e.status === 404) {
      core.warning(
        `drift issues: compare ${recordedSha}...${incomingSha} failed (${e.status}); accepting result`,
      );
      return false;
    }
    throw e;
  }
}

async function reconcile({ github, context, core, dir }) {
  const results = readResults(dir).filter((r) => r.status !== "deployed");
  const { owner, repo } = context.repo;
  const { data: repoInfo } = await github.rest.repos.get({ owner, repo });
  const defaultRef = `refs/heads/${repoInfo.default_branch}`;
  const counted = results.filter((r) => r.ref === defaultRef);
  if (counted.length < results.length) {
    core.notice(
      `drift issues: ignored ${results.length - counted.length} result(s) not from ${defaultRef}`,
    );
  }
  const summary = { opened: [], updated: [], closed: [], unchanged: [], skipped: [] };
  if (counted.length === 0) return summary;

  try {
    await github.rest.issues.getLabel({ owner, repo, name: LABEL });
  } catch (e) {
    if (e.status !== 404) throw e;
    await github.rest.issues.createLabel({
      owner,
      repo,
      name: LABEL,
      color: "d93f0b",
      description: "A Pulumi stack differs from its code (sector7 drift check)",
    });
  }

  const open = await github.paginate(github.rest.issues.listForRepo, {
    owner,
    repo,
    state: "open",
    labels: LABEL,
    per_page: 100,
  });
  const byKey = new Map();
  for (const issue of open) {
    if (issue.pull_request) continue;
    const s = parseState(issue.body);
    if (s) byKey.set(key(s.project, s.stack), { issue, state: s });
  }

  // The newest closed issue per (project, stack), read lazily and once. Its
  // marker still records the commit that closed it. "Newest" is creation order,
  // not updated order: at most one drift issue per key is open at a time, so
  // the most recently created one holds the latest marker, whereas a comment or
  // label edit on an older closed issue bumps its updated_at and would put an
  // older sha first. Only one page (the 100 most recently created closed drift
  // issues, shared by all keys) is read: a key whose latest closed issue is
  // older than that is treated as having none (the pre-#488 behaviour), and
  // core.notice names the key when the page was full so the gap is visible.
  let closedByKey = null;
  let closedPageFull = false;
  const closedState = async (k) => {
    if (!closedByKey) {
      const { data } = await github.rest.issues.listForRepo({
        owner,
        repo,
        state: "closed",
        labels: LABEL,
        sort: "created",
        direction: "desc",
        per_page: 100,
      });
      closedPageFull = data.length >= 100;
      closedByKey = new Map();
      for (const issue of data) {
        if (issue.pull_request) continue;
        const s = parseState(issue.body);
        if (s && !closedByKey.has(key(s.project, s.stack))) {
          closedByKey.set(key(s.project, s.stack), s);
        }
      }
    }
    const found = closedByKey.get(k) || null;
    if (!found && closedPageFull) {
      core.notice(
        `drift issues: no closed drift issue for ${k} on the newest 100 closed issues; the stale-run guard cannot consult a closed marker for it`,
      );
    }
    return found;
  };

  for (const r of counted) {
    const k = key(r.project, r.stack);
    const existing = byKey.get(k);
    const entry = {
      status: r.status,
      changeCount: r.changeCount,
      runUrl: r.runUrl,
      sha: r.sha,
      ...(r.status === "drift"
        ? { changes: r.changes || [], moreChanges: r.moreChanges || 0 }
        : {}),
    };
    const label = `${r.project} (${r.stack})`;

    if (!existing) {
      if (!PROBLEM.has(r.status)) continue;
      // Open only if no newer result is already on record in a closed issue.
      const closed = await closedState(k);
      const closedSha = closed && closed.modes[r.mode] && closed.modes[r.mode].sha;
      if (
        await modeResultIsStale(github, { owner, repo }, core, closedSha, r.sha)
      ) {
        core.notice(
          `drift issues: stale result from ${r.sha}, newer ${closedSha} already recorded (issue closed) for \`${r.mode}\` on ${label}`,
        );
        summary.skipped.push(label);
        continue;
      }
      const state = { project: r.project, stack: r.stack, modes: { [r.mode]: entry } };
      const { data } = await github.rest.issues.create({
        owner,
        repo,
        title: `Pulumi drift: ${label}`,
        body: renderBody(state, r),
        labels: [LABEL],
      });
      byKey.set(k, { issue: data, state });
      summary.opened.push(label);
      continue;
    }

    const { issue, state } = existing;
    const previous = state.modes[r.mode];
    if (!previous && r.status === "clean") {
      // A mode that never reported a problem has nothing to clear.
      summary.unchanged.push(label);
      continue;
    }
    // A mode the open issue has not recorded yet (the issue was seeded by the
    // other mode) is ordered against the latest closed marker, so a straggler
    // for it cannot slip in just because the new issue is silent about it.
    let recordedSha = previous && previous.sha;
    if (!previous) {
      const closed = await closedState(k);
      recordedSha = closed && closed.modes[r.mode] && closed.modes[r.mode].sha;
    }
    if (
      await modeResultIsStale(
        github,
        { owner, repo },
        core,
        recordedSha,
        r.sha,
      )
    ) {
      core.notice(
        `drift issues: stale result from ${r.sha}, newer ${recordedSha} already recorded for \`${r.mode}\` on ${label}`,
      );
      summary.skipped.push(label);
      continue;
    }
    state.modes[r.mode] = entry;
    const allClean = Object.values(state.modes).every((m) => m.status === "clean");
    await github.rest.issues.update({
      owner,
      repo,
      issue_number: issue.number,
      body: renderBody(state, r),
      ...(allClean ? { state: "closed", state_reason: "completed" } : {}),
    });
    if (allClean) {
      await github.rest.issues.createComment({
        owner,
        repo,
        issue_number: issue.number,
        body: `In sync: the \`${r.mode}\` check is clean in [this run](${r.runUrl}), and no mode reports drift. Closing.`,
      });
      byKey.delete(k);
      summary.closed.push(label);
    } else if (!previous || previous.status !== r.status) {
      await github.rest.issues.createComment({
        owner,
        repo,
        issue_number: issue.number,
        body: `\`${r.mode}\` is now ${STATUS_TEXT[r.status] || r.status} ([run](${r.runUrl})).`,
      });
      summary.updated.push(label);
    } else {
      summary.unchanged.push(label);
    }
  }
  core.info(`drift issues: ${JSON.stringify(summary)}`);
  return summary;
}

module.exports = {
  record,
  reconcile,
  modeResultIsStale,
  parseState,
  renderBody,
  resultStatus,
  previewChanges,
  LABEL,
  MARKER,
};
