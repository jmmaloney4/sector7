import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { afterAll, beforeAll, describe, expect, it } from "vitest";

import {
	describeRepoProvenance,
	resolveRepoProvenance,
} from "../nix-output/repo-provenance.ts";

// Real git repositories in a temp dir rather than a mocked `git`: the unit
// under test IS the git reading, so mocking would assert our idea of git's
// exit codes rather than git's.

// Those tests therefore need a real `git` on PATH. It is there in the devshell
// and in the pre-push hook, but NOT inside jackpkgs' `checks.vitest`
// derivation, whose sandbox is built with `buildInputs = [nodejs]` and nothing
// else — `git init` fails there with ENOENT. Skip rather than fail the flake
// check, and rather than mock git to make the check pass on a fiction. The
// degradation test below deliberately does NOT skip: it is the one case that
// is still meaningful without git, and it is the behavior a missing git
// actually exercises. Tracked in jmmaloney4/sector7#386.
const hasGit = (() => {
	try {
		execFileSync("git", ["--version"], { stdio: "ignore" });
		return true;
	} catch {
		return false;
	}
})();

const roots: string[] = [];

// Hermetic git. Two properties of the environment this runs in used to decide
// whether these tests passed, neither of them about the code under test:
//
// - git hooks export GIT_DIR, GIT_INDEX_FILE and friends, which aim every git
//   call at the repository being pushed. The pre-push vitest hook therefore saw
//   its own repository from a temp dir, and the "outside a git repo" test read
//   the pushed commit's sha instead of "unknown". The unit under test inherits
//   process.env, so the variables are removed from it for the whole file.
// - a global commit.gpgsign=true (agent and operator checkouts sign through an
//   ssh agent) made every temp-repo `git commit` fail, because the hook and the
//   test process have no agent. Commits pass `-c commit.gpgsign=false` and a
//   fixed identity, so nothing depends on the caller's git config.
//
// Together these made the hook fail in every agent worktree on a signing host.
const savedGitEnv = new Map<string, string>();
beforeAll(() => {
	for (const key of Object.keys(process.env)) {
		const value = process.env[key];
		if (key.startsWith("GIT_") && value !== undefined) {
			savedGitEnv.set(key, value);
			delete process.env[key];
		}
	}
});

function git(cwd: string, ...args: string[]): string {
	return execFileSync("git", ["-C", cwd, ...args], {
		encoding: "utf8",
		stdio: ["ignore", "pipe", "ignore"],
	}).trim();
}

function makeRepo(): string {
	const root = mkdtempSync(join(tmpdir(), "s7-prov-"));
	roots.push(root);
	execFileSync("git", ["init", "-q", "-b", "main", root], { stdio: "ignore" });
	writeFileSync(join(root, "flake.nix"), "{}\n");
	git(root, "add", "flake.nix");
	git(
		root,
		"-c",
		"commit.gpgsign=false",
		"-c",
		"user.name=t",
		"-c",
		"user.email=t@example.com",
		"commit",
		"-q",
		"-m",
		"init",
	);
	return root;
}

afterAll(() => {
	for (const [key, value] of savedGitEnv) process.env[key] = value;
	for (const r of roots) rmSync(r, { recursive: true, force: true });
});

describe("resolveRepoProvenance", () => {
	it.skipIf(!hasGit)("reads sha, branch and clean state", () => {
		const p = resolveRepoProvenance(makeRepo());
		expect(p.gitSha).toMatch(/^[0-9a-f]{40}$/);
		expect(p.branch).toBe("main");
		expect(p.dirty).toBe(false);
	});

	it.skipIf(!hasGit)("reports a modified tracked file as dirty", () => {
		const root = makeRepo();
		writeFileSync(join(root, "flake.nix"), "{ changed = true; }\n");
		expect(resolveRepoProvenance(root).dirty).toBe(true);
	});

	it.skipIf(!hasGit)("does not report an untracked file as dirty", () => {
		// nix excludes untracked files from a bare-path flake build, so they
		// cannot affect the artifact.
		const root = makeRepo();
		writeFileSync(join(root, "scratch.txt"), "notes\n");
		expect(resolveRepoProvenance(root).dirty).toBe(false);
	});

	it.skipIf(!hasGit)("names a detached HEAD rather than failing", () => {
		const root = makeRepo();
		git(root, "checkout", "-q", "--detach", "HEAD");
		expect(resolveRepoProvenance(root).branch).toBe("(detached)");
	});

	it("degrades to unknown outside a git repo instead of throwing", () => {
		// A non-git build root is unusual but legal; it must not fail a deploy
		// that would otherwise have worked.
		const root = mkdtempSync(join(tmpdir(), "s7-prov-nogit-"));
		roots.push(root);
		const p = resolveRepoProvenance(root);
		expect(p.gitSha).toBe("unknown");
		expect(p.branch).toBe("unknown");
		expect(p.dirty).toBe(false);
	});
});

describe("describeRepoProvenance", () => {
	it("names the sha, branch and dirtiness in one line", () => {
		const s = describeRepoProvenance({
			repoRoot: "/r",
			gitSha: "79678b6bb912ae0e2bc291cab4d22e71258da91f",
			branch: "feat/x",
			dirty: true,
		});
		expect(s).toContain("79678b6bb");
		expect(s).toContain("feat/x");
		expect(s).toContain("dirty");
		expect(s).toContain("/r");
	});

	it("stays quiet for a clean tree", () => {
		expect(
			describeRepoProvenance({
				repoRoot: "/r",
				gitSha: "b2e24e4bb5badef2882898413fd29498b76d6fb6",
				branch: "(detached)",
				dirty: false,
			}),
		).not.toContain("dirty");
	});
});
