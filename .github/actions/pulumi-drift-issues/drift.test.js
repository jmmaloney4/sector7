// node --test: record() and reconcile() against an in-memory GitHub fake.
"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("fs");
const os = require("os");
const path = require("path");

const drift = require("./drift.js");

const RUN = "https://github.com/o/r/actions/runs/1";
const SHA_NEWER = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const SHA_STALE = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const SHA_LATEST = "cccccccccccccccccccccccccccccccccccccccc";

function fakeGithub({ defaultBranch = "main", compare = null, commits = null } = {}) {
  const issues = [];
  const comments = [];
  const labels = new Set();
  const notices = [];
  const warnings = [];
  let next = 1;
  let tick = 0;
  const defaultCompare =
    compare ??
    (async ({ basehead }) => {
      const [base, head] = basehead.split("...");
      if (base === SHA_NEWER && head === SHA_STALE) return { data: { status: "behind" } };
      if (base === SHA_STALE && head === SHA_NEWER) return { data: { status: "ahead" } };
      if (base === head) return { data: { status: "identical" } };
      return { data: { status: "ahead" } };
    });
  const defaultCommits =
    commits ??
    (async ({ ref }) => ({
      data: {
        commit: {
          committer: {
            date:
              ref === SHA_STALE
                ? "2026-01-01T00:00:00Z"
                : "2026-01-02T00:00:00Z",
          },
        },
      },
    }));
  const rest = {
    repos: {
      get: async () => ({ data: { default_branch: defaultBranch } }),
      compareCommitsWithBasehead: defaultCompare,
      getCommit: defaultCommits,
    },
    issues: {
      getLabel: async ({ name }) => {
        if (!labels.has(name)) {
          const e = new Error("Not Found");
          e.status = 404;
          throw e;
        }
        return { data: { name } };
      },
      createLabel: async ({ name }) => labels.add(name),
      // Honours state/labels, sort (created|updated) and direction, like GitHub.
      listForRepo: async ({ state, labels: l, sort = "created", direction = "desc", per_page = 30 }) => ({
        data: issues
          .filter((i) => i.state === state && i.labels.includes(l))
          .sort((a, b) => (direction === "asc" ? a[sort] - b[sort] : b[sort] - a[sort]))
          .slice(0, per_page),
      }),
      create: async ({ title, body, labels: ls }) => {
        const issue = {
          number: next++,
          title,
          body,
          labels: ls,
          state: "open",
          created: tick,
          updated: tick++,
        };
        issues.push(issue);
        return { data: issue };
      },
      update: async ({ issue_number, body, state }) => {
        const i = issues.find((x) => x.number === issue_number);
        if (body !== undefined) i.body = body;
        if (state) i.state = state;
        i.updated = tick++;
      },
      createComment: async ({ issue_number, body }) =>
        comments.push({ issue_number, body }),
    },
  };
  const github = {
    rest,
    paginate: async (fn, { state, labels: l }) =>
      issues.filter((i) => i.state === state && i.labels.includes(l)),
  };
  return {
    github,
    issues,
    // A comment, label edit or reaction: bumps updated_at, never created_at.
    touch: (n) => {
      issues.find((x) => x.number === n).updated = tick++;
    },
    // A closed drift issue for another key, as pages of churn leave behind.
    addClosed: (body) => {
      issues.push({
        number: next++,
        title: "Pulumi drift: other",
        body,
        labels: [drift.LABEL],
        state: "closed",
        created: tick,
        updated: tick++,
      });
    },
    comments,
    labels,
    notices,
    warnings,
    core: {
      info() {},
      notice(m) {
        notices.push(m);
      },
      warning(m) {
        warnings.push(m);
      },
    },
  };
}

const context = { repo: { owner: "o", repo: "r" } };

function writeResults(results) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "drift-"));
  results.forEach((r, i) =>
    fs.writeFileSync(path.join(dir, `${i}.json`), JSON.stringify(r)),
  );
  return dir;
}

const res = (over) => ({
  project: "deploy/app",
  stack: "prod",
  mode: "live",
  status: "drift",
  changeCount: 2,
  changes: [{ op: "update", type: "kubernetes:apps/v1:Deployment", name: "web" }],
  moreChanges: 0,
  ref: "refs/heads/main",
  sha: SHA_NEWER,
  runUrl: RUN,
  ...over,
});

const run = (gh, results) =>
  drift.reconcile({
    github: gh.github,
    context,
    core: gh.core,
    dir: writeResults(results),
  });

test("resultStatus maps step outcomes, never to clean by default", () => {
  assert.equal(drift.resultStatus({ previewOutcome: "success", driftStatus: "clean" }), "clean");
  assert.equal(drift.resultStatus({ previewOutcome: "success", driftStatus: "drift" }), "drift");
  assert.equal(drift.resultStatus({ previewOutcome: "success", driftStatus: "" }), "unknown");
  assert.equal(drift.resultStatus({ previewOutcome: "failure", driftStatus: "clean" }), "preview-failed");
  assert.equal(drift.resultStatus({ previewOutcome: "success", driftStatus: "drift", deployed: true }), "deployed");
});

test("record writes the result with the preview's changes", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "rec-"));
  const json = path.join(dir, "p.json");
  fs.writeFileSync(json, JSON.stringify({ steps: [
    { op: "same", urn: "urn:pulumi:prod::app::t::a" },
    { op: "update", urn: "urn:pulumi:prod::app::kubernetes:core/v1:ConfigMap::cm" },
  ] }));
  const r = drift.record({
    DRIFT_MODE: "code", PREVIEW_OUTCOME: "success", DRIFT_STATUS: "drift", CHANGE_COUNT: "1",
    PREVIEW_JSON: json, PROJECT: "deploy/app", STACK: "prod", SAFE_NAME: "deploy__app",
    REF: "refs/heads/main", SHA: SHA_NEWER, RUN_URL: RUN, OUT_DIR: path.join(dir, "out"),
  });
  assert.deepEqual(r.changes, [{ op: "update", type: "kubernetes:core/v1:ConfigMap", name: "cm" }]);
  assert.ok(fs.existsSync(path.join(dir, "out", "deploy__app__prod.json")));
  assert.throws(() => drift.record({ DRIFT_MODE: "off" }), /code or live/);
});

test("drift opens one labelled issue; a repeat is quiet; clean closes it", async () => {
  const gh = fakeGithub();
  let s = await run(gh, [res({}), res({ project: "deploy/ok", status: "clean" })]);
  assert.deepEqual(s.opened, ["deploy/app (prod)"]);
  assert.equal(gh.issues.length, 1, "a clean stack opens nothing");
  assert.ok(gh.labels.has("pulumi-drift"));
  assert.match(gh.issues[0].body, /`update` kubernetes:apps\/v1:Deployment `web`/);

  s = await run(gh, [res({})]);
  assert.deepEqual(s.unchanged, ["deploy/app (prod)"]);
  assert.equal(gh.comments.length, 0, "unchanged drift posts no comment");
  assert.equal(gh.issues.length, 1, "no duplicate issue");

  s = await run(gh, [res({ status: "clean", changeCount: 0 })]);
  assert.deepEqual(s.closed, ["deploy/app (prod)"]);
  assert.equal(gh.issues[0].state, "closed");
});

test("a clean code run cannot close drift that only live saw", async () => {
  const gh = fakeGithub();
  await run(gh, [res({ mode: "live" })]);
  const s = await run(gh, [res({ mode: "code", status: "clean", changeCount: 0 })]);
  assert.deepEqual(s.unchanged, ["deploy/app (prod)"]);
  assert.equal(gh.issues[0].state, "open");
});

test("both modes drifting need both clean to close", async () => {
  const gh = fakeGithub();
  await run(gh, [res({ mode: "code" })]);
  await run(gh, [res({ mode: "live" })]);
  assert.equal(gh.comments.length, 1, "live joining is a status change");
  await run(gh, [res({ mode: "code", status: "clean" })]);
  assert.equal(gh.issues[0].state, "open");
  await run(gh, [res({ mode: "live", status: "clean" })]);
  assert.equal(gh.issues[0].state, "closed");
});

test("status changes comment; preview failure is a problem, deployed is ignored", async () => {
  const gh = fakeGithub();
  await run(gh, [res({ status: "preview-failed", changeCount: null })]);
  assert.equal(gh.issues.length, 1);
  await run(gh, [res({ status: "drift" })]);
  assert.equal(gh.comments.length, 1);
  const s = await run(gh, [res({ status: "deployed" })]);
  assert.deepEqual(s, { opened: [], updated: [], closed: [], unchanged: [], skipped: [] });
});

test("results from another branch are ignored (control: same result on main opens)", async () => {
  const gh = fakeGithub();
  await run(gh, [res({ ref: "refs/heads/feature" })]);
  assert.equal(gh.issues.length, 0);
  await run(gh, [res({ ref: "refs/heads/main" })]);
  assert.equal(gh.issues.length, 1);
});

test("another mode's update keeps the drifted mode's resource list", async () => {
  const gh = fakeGithub();
  await run(gh, [res({ mode: "code" })]);
  await run(gh, [res({ mode: "live", status: "preview-failed", changeCount: null, changes: [] })]);
  assert.match(gh.issues[0].body, /The `code` preview would change:/);
  assert.match(gh.issues[0].body, /`web`/);
  // Once code is clean its list goes, while live's failure keeps the issue open.
  await run(gh, [res({ mode: "code", status: "clean", changeCount: 0, changes: [] })]);
  assert.doesNotMatch(gh.issues[0].body, /would change/);
  assert.equal(gh.issues[0].state, "open");
});

test("state round-trips through the issue body", () => {
  const state = { project: "deploy/app", stack: "prod", modes: { live: { status: "drift", changeCount: 1, runUrl: RUN } } };
  assert.deepEqual(drift.parseState(drift.renderBody(state, res({}))), state);
  assert.equal(drift.parseState("no marker here"), null);
});

test("a malformed result fails loudly", async () => {
  const gh = fakeGithub();
  await assert.rejects(run(gh, [res({ status: "weird" })]), /malformed drift result/);
});

test("newer drift then stale clean skips and leaves the issue open", async () => {
  const gh = fakeGithub();
  await run(gh, [res({ sha: SHA_NEWER, status: "drift" })]);
  const s = await run(gh, [
    res({ sha: SHA_STALE, status: "clean", changeCount: 0 }),
  ]);
  assert.deepEqual(s.skipped, ["deploy/app (prod)"]);
  assert.deepEqual(s.closed, []);
  assert.equal(gh.issues[0].state, "open");
  assert.match(gh.notices.join("\n"), /stale result from/);
  const state = drift.parseState(gh.issues[0].body);
  assert.equal(state.modes.live.sha, SHA_NEWER);
  assert.equal(state.modes.live.status, "drift");
});

test("negative control: stale clean on same marker without sha closes (pre-guard behavior)", async () => {
  const gh = fakeGithub();
  await run(gh, [res({ sha: SHA_NEWER, status: "drift" })]);
  const state = drift.parseState(gh.issues[0].body);
  delete state.modes.live.sha;
  gh.issues[0].body = drift.renderBody(state, res({}));
  const s = await run(gh, [
    res({ sha: SHA_STALE, status: "clean", changeCount: 0 }),
  ]);
  assert.deepEqual(s.closed, ["deploy/app (prod)"]);
  assert.equal(gh.issues[0].state, "closed");
});

test("stale drift then newer clean closes", async () => {
  const gh = fakeGithub({
    compare: async ({ basehead }) => {
      const [base, head] = basehead.split("...");
      if (base === SHA_STALE && head === SHA_NEWER) return { data: { status: "ahead" } };
      if (base === SHA_NEWER && head === SHA_STALE) return { data: { status: "behind" } };
      return { data: { status: "identical" } };
    },
  });
  await run(gh, [res({ sha: SHA_STALE, status: "drift" })]);
  const s = await run(gh, [
    res({ sha: SHA_NEWER, status: "clean", changeCount: 0 }),
  ]);
  assert.deepEqual(s.closed, ["deploy/app (prod)"]);
});

test("compare 404 accepts the result with a warning", async () => {
  const gh = fakeGithub({
    compare: async () => {
      const e = new Error("Not Found");
      e.status = 404;
      throw e;
    },
  });
  await run(gh, [res({ sha: SHA_NEWER, status: "drift" })]);
  await run(gh, [
    res({ sha: SHA_STALE, status: "clean", changeCount: 0 }),
  ]);
  assert.equal(gh.issues[0].state, "closed");
  assert.match(gh.warnings.join("\n"), /compare.*failed/);
});

test("diverged with older incoming sha is skipped", async () => {
  const gh = fakeGithub({
    compare: async () => ({ data: { status: "diverged" } }),
    commits: async ({ ref }) => ({
      data: {
        commit: {
          committer: {
            date:
              ref === SHA_STALE
                ? "2026-01-01T00:00:00Z"
                : "2026-01-02T00:00:00Z",
          },
        },
      },
    }),
  });
  await run(gh, [res({ sha: SHA_NEWER, status: "drift" })]);
  const s = await run(gh, [
    res({ sha: SHA_STALE, status: "clean", changeCount: 0 }),
  ]);
  assert.deepEqual(s.skipped, ["deploy/app (prod)"]);
  assert.equal(gh.issues[0].state, "open");
});

test("modeResultIsStale uses commit.committer.date from getCommit", async () => {
  const gh = fakeGithub({
    compare: async () => ({ data: { status: "diverged" } }),
  });
  const stale = await drift.modeResultIsStale(
    gh.github,
    { owner: "o", repo: "r" },
    gh.core,
    SHA_NEWER,
    SHA_STALE,
  );
  assert.equal(stale, true);
});

test("record stores workflow sha", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "rec-sha-"));
  const r = drift.record({
    DRIFT_MODE: "code",
    PREVIEW_OUTCOME: "success",
    DRIFT_STATUS: "clean",
    CHANGE_COUNT: "0",
    PREVIEW_JSON: path.join(dir, "missing.json"),
    PROJECT: "deploy/app",
    STACK: "prod",
    SAFE_NAME: "deploy__app",
    REF: "refs/heads/main",
    SHA: SHA_NEWER,
    RUN_URL: RUN,
    OUT_DIR: path.join(dir, "out"),
  });
  assert.equal(r.sha, SHA_NEWER);
});

test("state round-trips sha in the marker", () => {
  const state = {
    project: "deploy/app",
    stack: "prod",
    modes: {
      live: { status: "drift", changeCount: 1, runUrl: RUN, sha: SHA_NEWER },
    },
  };
  assert.deepEqual(drift.parseState(drift.renderBody(state, res({}))), state);
});

test("record refuses a result with no commit (cannot be ordered)", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "rec-nosha-"));
  assert.throws(
    () =>
      drift.record({
        DRIFT_MODE: "code",
        PREVIEW_OUTCOME: "success",
        DRIFT_STATUS: "clean",
        PROJECT: "deploy/app",
        STACK: "prod",
        SAFE_NAME: "deploy__app",
        REF: "refs/heads/main",
        RUN_URL: RUN,
        OUT_DIR: path.join(dir, "out"),
      }),
    /need SHA/,
  );
});

test("a result file with no sha fails loudly", async () => {
  const gh = fakeGithub();
  await assert.rejects(run(gh, [res({ sha: null })]), /malformed drift result/);
});

test("stale drift after a newer clean closed the issue does not reopen it", async () => {
  const gh = fakeGithub();
  // Newer commit drifts, then goes clean and closes; the older run reports last.
  await run(gh, [res({ sha: SHA_NEWER, status: "drift" })]);
  await run(gh, [res({ sha: SHA_NEWER, status: "clean", changeCount: 0 })]);
  assert.equal(gh.issues[0].state, "closed");
  const s = await run(gh, [res({ sha: SHA_STALE, status: "drift" })]);
  assert.deepEqual(s.skipped, ["deploy/app (prod)"]);
  assert.deepEqual(s.opened, []);
  assert.equal(gh.issues.length, 1);
  assert.match(gh.notices.join("\n"), /issue closed/);
});

test("negative control: with no closed-issue lookup the stale drift would open a duplicate", async () => {
  // Same sequence, but the closed marker has no sha (legacy): nothing to order by.
  const gh = fakeGithub();
  await run(gh, [res({ sha: SHA_NEWER, status: "drift" })]);
  await run(gh, [res({ sha: SHA_NEWER, status: "clean", changeCount: 0 })]);
  const state = drift.parseState(gh.issues[0].body);
  delete state.modes.live.sha;
  gh.issues[0].body = drift.renderBody(state, res({}));
  const s = await run(gh, [res({ sha: SHA_STALE, status: "drift" })]);
  assert.deepEqual(s.opened, ["deploy/app (prod)"]);
  assert.equal(gh.issues.length, 2);
});

test("a newer drift after the issue closed opens a fresh issue", async () => {
  const gh = fakeGithub();
  await run(gh, [res({ sha: SHA_STALE, status: "drift" })]);
  await run(gh, [res({ sha: SHA_STALE, status: "clean", changeCount: 0 })]);
  const s = await run(gh, [res({ sha: SHA_NEWER, status: "drift" })]);
  assert.deepEqual(s.opened, ["deploy/app (prod)"]);
  assert.equal(gh.issues.length, 2);
  assert.equal(gh.issues[1].state, "open");
});

test("a closed issue's sha for one mode does not block the other mode", async () => {
  const gh = fakeGithub();
  await run(gh, [res({ sha: SHA_NEWER, mode: "code", status: "drift" })]);
  await run(gh, [res({ sha: SHA_NEWER, mode: "code", status: "clean", changeCount: 0 })]);
  const s = await run(gh, [res({ sha: SHA_STALE, mode: "live", status: "drift" })]);
  assert.deepEqual(s.opened, ["deploy/app (prod)"]);
});

test("the closed-issue lookup is skipped when an issue is open (no extra API call)", async () => {
  const gh = fakeGithub();
  await run(gh, [res({ sha: SHA_NEWER, status: "drift" })]);
  const orig = gh.github.rest.issues.listForRepo;
  gh.github.rest.issues.listForRepo = async (a) => {
    assert.notEqual(a.state, "closed");
    return orig(a);
  };
  await run(gh, [res({ sha: SHA_NEWER, status: "drift" })]);
});

test("stale drift cannot downgrade a recorded clean mode on an open issue", async () => {
  const gh = fakeGithub();
  // code drifts at the older commit; live drifts and is later cleaned at the newer one.
  await run(gh, [res({ sha: SHA_STALE, mode: "code", status: "drift" })]);
  await run(gh, [res({ sha: SHA_NEWER, mode: "live", status: "drift" })]);
  await run(gh, [res({ sha: SHA_NEWER, mode: "live", status: "clean", changeCount: 0 })]);
  const s = await run(gh, [res({ sha: SHA_STALE, mode: "live", status: "drift" })]);
  assert.deepEqual(s.skipped, ["deploy/app (prod)"]);
  const state = drift.parseState(gh.issues[0].body);
  assert.equal(state.modes.live.status, "clean");
  assert.equal(state.modes.live.sha, SHA_NEWER);
});

test("touching an older closed issue does not make its older marker win", async () => {
  const gh = fakeGithub();
  // Issue 1 drifts and closes at the older commit; issue 2 does the same at the newer one.
  await run(gh, [res({ sha: SHA_STALE, status: "drift" })]);
  await run(gh, [res({ sha: SHA_STALE, status: "clean", changeCount: 0 })]);
  await run(gh, [res({ sha: SHA_NEWER, status: "drift" })]);
  await run(gh, [res({ sha: SHA_NEWER, status: "clean", changeCount: 0 })]);
  assert.equal(gh.issues.length, 2);
  // A comment on the OLDER closed issue bumps its updated_at past the newer one.
  gh.touch(1);
  const s = await run(gh, [res({ sha: SHA_STALE, status: "drift" })]);
  assert.deepEqual(s.skipped, ["deploy/app (prod)"]);
  assert.deepEqual(s.opened, []);
  assert.equal(gh.issues.length, 2);
});

test("a key's closed issue missing from a full page is noticed, not silent", async () => {
  const other = drift.renderBody(
    { project: "deploy/other", stack: "prod", modes: { live: { status: "clean", sha: SHA_NEWER, runUrl: RUN } } },
    res({}),
  );
  const full = fakeGithub();
  for (let i = 0; i < 100; i++) full.addClosed(other);
  await run(full, [res({ sha: SHA_STALE, status: "drift" })]);
  assert.match(full.notices.join("\n"), /no closed drift issue for .*deploy\/app/);
  // Control: a page that is not full means the key genuinely has no closed issue.
  const short = fakeGithub();
  short.addClosed(other);
  await run(short, [res({ sha: SHA_STALE, status: "drift" })]);
  assert.equal(short.notices.filter((n) => /no closed drift issue/.test(n)).length, 0);
});

test("a mode the open issue never recorded is ordered against the closed marker", async () => {
  const gh = fakeGithub();
  // shaB: code drifts then goes clean, closing the issue with code@shaB recorded.
  await run(gh, [res({ sha: SHA_NEWER, mode: "code", status: "drift" })]);
  await run(gh, [res({ sha: SHA_NEWER, mode: "code", status: "clean", changeCount: 0 })]);
  assert.equal(gh.issues[0].state, "closed");
  // shaC: live drifts and opens a fresh issue whose marker holds only `live`.
  await run(gh, [res({ sha: SHA_LATEST, mode: "live", status: "drift" })]);
  assert.equal(gh.issues[1].state, "open");
  assert.deepEqual(Object.keys(drift.parseState(gh.issues[1].body).modes), ["live"]);
  // A straggler for `code` at the older shaA must not be recorded on the open issue.
  const s = await run(gh, [res({ sha: SHA_STALE, mode: "code", status: "drift" })]);
  assert.deepEqual(s.skipped, ["deploy/app (prod)"]);
  assert.deepEqual(Object.keys(drift.parseState(gh.issues[1].body).modes), ["live"]);
});

test("negative control: with no sha on the closed marker the straggler is recorded", async () => {
  const gh = fakeGithub();
  await run(gh, [res({ sha: SHA_NEWER, mode: "code", status: "drift" })]);
  await run(gh, [res({ sha: SHA_NEWER, mode: "code", status: "clean", changeCount: 0 })]);
  const closed = drift.parseState(gh.issues[0].body);
  delete closed.modes.code.sha;
  gh.issues[0].body = drift.renderBody(closed, res({}));
  await run(gh, [res({ sha: SHA_LATEST, mode: "live", status: "drift" })]);
  const s = await run(gh, [res({ sha: SHA_STALE, mode: "code", status: "drift" })]);
  assert.deepEqual(s.skipped, []);
  assert.equal(drift.parseState(gh.issues[1].body).modes.code.status, "drift");
});

test("diverged with a newer incoming committer time is applied", async () => {
  const gh = fakeGithub({
    compare: async () => ({ data: { status: "diverged" } }),
    commits: async ({ ref }) => ({
      data: {
        commit: {
          committer: {
            date: ref === SHA_NEWER ? "2026-01-02T00:00:00Z" : "2026-01-01T00:00:00Z",
          },
        },
      },
    }),
  });
  await run(gh, [res({ sha: SHA_STALE, status: "drift" })]);
  const s = await run(gh, [res({ sha: SHA_NEWER, status: "clean", changeCount: 0 })]);
  assert.deepEqual(s.closed, ["deploy/app (prod)"]);
});

test("a non-404 compare error is loud, not a silent accept", async () => {
  const gh = fakeGithub({
    compare: async () => {
      const e = new Error("rate limited");
      e.status = 403;
      throw e;
    },
  });
  await run(gh, [res({ sha: SHA_NEWER, status: "drift" })]);
  await assert.rejects(
    run(gh, [res({ sha: SHA_STALE, status: "clean", changeCount: 0 })]),
    /rate limited/,
  );
  assert.equal(gh.issues[0].state, "open");
});
