import { spawnSync } from "node:child_process";
import {
	chmodSync,
	existsSync,
	mkdirSync,
	mkdtempSync,
	readFileSync,
	rmSync,
	writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, describe, expect, it } from "vitest";

// Integration test for scripts/nix-image-push.sh in push mode (sector7#572).
//
// The script runs for real; `nix` is a stub on PATH. The stub models the three
// things that matter to the defect:
//   - the image JSON lives at STORE_PATH, a file the test can delete ("the
//     host GC ran between the build step and this one");
//   - `nix build <repo>#<attr> --out-link L` recreates that file (a rebuild)
//     and points L at it, as a real out-link would;
//   - `skopeo copy nix:<path>` fails like skopeo does when the file is gone
//     ("Invalid source name ...: no such file or directory"), and records
//     whether a GC root was standing on the path at that instant.
// A real GC cannot run in a unit test, so "rooted" is observed as "a symlink to
// the path exists in the directory the script chose for roots, at copy time".

const SCRIPT_PATH = fileURLToPath(
	new URL("../scripts/nix-image-push.sh", import.meta.url),
);
const STUB_BASH = spawnSync("bash", ["-c", "command -v bash"], {
	encoding: "utf8",
}).stdout.trim();

const tempDirs: string[] = [];
function makeTempDir(prefix: string): string {
	const dir = mkdtempSync(join(tmpdir(), prefix));
	tempDirs.push(dir);
	return dir;
}

afterEach(() => {
	for (const dir of tempDirs.splice(0)) {
		try {
			rmSync(dir, { recursive: true, force: true });
		} catch {
			/* best effort */
		}
	}
});

interface Harness {
	/** Directory holding the fake "store", the stub bin and the stub's log. */
	dir: string;
	/** Fake image JSON path (STORE_PATH). Absent = collected by GC. */
	storePath: string;
	log: string;
	run: (env?: Record<string, string>) => ReturnType<typeof spawnSync>;
}

// The nix stub (see helpers/fake-nix-for-push.sh). Kept out of this file so the
// shell is not parsed as a template literal.
const NIX_STUB = readFileSync(
	fileURLToPath(new URL("./helpers/fake-nix-for-push.sh", import.meta.url)),
	"utf8",
);

function makeHarness(opts: { present: boolean }): Harness {
	const dir = makeTempDir("nix-image-push-");
	const binDir = join(dir, "bin");
	mkdirSync(binDir);
	writeFileSync(join(binDir, "nix"), `#!${STUB_BASH}\n${NIX_STUB}\n`);
	chmodSync(join(binDir, "nix"), 0o755);
	const storePath = join(dir, "store", "abc123-image-my-image.json");
	if (opts.present) {
		mkdirSync(join(dir, "store"));
		writeFileSync(storePath, "{}");
	}
	const log = join(dir, "stub.log");
	writeFileSync(log, "");
	return {
		dir,
		storePath,
		log,
		run: (env = {}) =>
			spawnSync("bash", [SCRIPT_PATH], {
				encoding: "utf8",
				env: {
					PATH: `${binDir}:${process.env.PATH ?? ""}`,
					HOME: dir,
					TMPDIR: dir,
					IMAGE_NAME: "my-image",
					IMAGE_TAG: "dev",
					ARTIFACT_REGISTRY_URL: "ghcr.io/acme",
					AUTH_MODE: "ghcr",
					GITHUB_USER: "u",
					GITHUB_TOKEN: "t",
					SCRIPT_MODE: "push",
					STORE_PATH: storePath,
					NIX_ATTR: "packages.x86_64-linux.my-image",
					REPO_ROOT: "/repo",
					COMMAND_LOG_STEM: join(dir, "logs"),
					STUB_LOG: log,
					STUB_ROOT_DIRS: "",
					...env,
				},
			}),
	};
}

// The script merges stderr into stdout (tee) once logging starts, so a refusal
// after that point is on stdout; one before it is on stderr. Assert on both.
const out = (r: { stdout: unknown; stderr: unknown }) =>
	`${r.stdout}${r.stderr}`;
const lines = (h: Harness) =>
	readFileSync(h.log, "utf8").split("\n").filter(Boolean);
const copyCount = (h: Harness) =>
	lines(h).filter((l) => l.startsWith("COPY ")).length;

describe("nix-image-push.sh push mode (sector7#572)", () => {
	it("rebuilds the image when its store path was collected, then pushes", () => {
		// The litellm failure: build-resolve succeeded, GC ran, push found nothing.
		const h = makeHarness({ present: false });
		expect(existsSync(h.storePath)).toBe(false);

		const r = h.run();

		expect(out(r)).not.toContain("no such file or directory");
		expect(r.status).toBe(0);
		const l = lines(h);
		const build = l.findIndex((x) => x.startsWith("BUILD "));
		const copy = l.findIndex((x) => x.startsWith("COPY "));
		expect(build).toBeGreaterThanOrEqual(0);
		expect(copy).toBeGreaterThan(build);
		expect(l[build]).toContain(
			"installable=/repo#packages.x86_64-linux.my-image",
		);
		expect(r.stdout).toContain("DIGEST_OUTPUT:sha256:");
	});

	it("builds with the same substitution rule as the resolve step", () => {
		const h = makeHarness({ present: true });
		h.run();
		const build = lines(h).find((x) => x.startsWith("BUILD "));
		expect(build).toContain("--option always-allow-substitutes false");
	});

	it("holds a root on the image from before the copy until the script exits", () => {
		const h = makeHarness({ present: true });
		const r = h.run({ STUB_ROOT_DIRS: join(h.dir) });
		expect(r.status).toBe(0);
		const rooted = lines(h).filter((x) => x.startsWith("ROOTED-AT-COPY"));
		expect(rooted).toHaveLength(1);
		// ...and it is not left behind: one root per image would pile up.
		const link = rooted[0].split(" ")[1];
		expect(existsSync(link)).toBe(false);
	});

	it("pushes from a host with no ci-gcroots directory when NIX_REMOTE is not daemon", () => {
		// An operator's `up` from itachi: a multi-user daemon, but this process
		// shares the host's filesystem, so the daemon sees an out-link in a temp
		// dir. There is no /nix/var/ci-gcroots there and the push must not
		// demand one; only a pod (NIX_REMOTE=daemon) needs the host-visible dir.
		const h = makeHarness({ present: true });
		const r = h.run({
			CI_GCROOTS_BASE: join(h.dir, "no-such-dir"),
			STUB_ROOT_DIRS: h.dir,
		});
		expect(r.status).toBe(0);
		expect(out(r)).not.toContain("host-visible");
		expect(lines(h).filter((x) => x.startsWith("ROOTED-AT-COPY"))).toHaveLength(
			1,
		);
		expect(copyCount(h)).toBe(1);
	});

	it("roots under the host-visible gcroots dir on a daemon store", () => {
		const h = makeHarness({ present: true });
		const base = join(h.dir, "ci-gcroots");
		mkdirSync(base);
		const r = h.run({
			NIX_REMOTE: "daemon",
			CI_GCROOTS_BASE: base,
			STUB_ROOT_DIRS: base,
		});
		expect(r.status).toBe(0);
		const rooted = lines(h).filter((x) => x.startsWith("ROOTED-AT-COPY"));
		expect(rooted).toHaveLength(1);
		expect(rooted[0]).toContain(`${base}/`);
		// Removed on exit: nothing of ours is left in the shared directory.
		expect(existsSync(rooted[0].split(" ")[1])).toBe(false);
	});

	it("uses the job's gcroots dir when CI_GCROOTS_JOB_DIR is set", () => {
		const h = makeHarness({ present: true });
		const jobDir = join(h.dir, "job-roots");
		mkdirSync(jobDir);
		const r = h.run({
			NIX_REMOTE: "daemon",
			CI_GCROOTS_BASE: join(h.dir, "does-not-exist"),
			CI_GCROOTS_JOB_DIR: jobDir,
			STUB_ROOT_DIRS: jobDir,
		});
		expect(r.status).toBe(0);
		expect(lines(h).filter((x) => x.startsWith("ROOTED-AT-COPY"))).toHaveLength(
			1,
		);
	});

	it("refuses to push on a daemon store with no host-visible gcroots dir", () => {
		// A root under the pod's tmp is a dangling symlink to the host daemon, so
		// pushing here would reintroduce the window. Refuse, as push-nix-image does.
		const h = makeHarness({ present: true });
		const r = h.run({
			NIX_REMOTE: "daemon",
			CI_GCROOTS_BASE: join(h.dir, "missing"),
		});
		expect(r.status).not.toBe(0);
		expect(out(r)).toContain("host-visible");
		expect(copyCount(h)).toBe(0);
	});

	it("refuses when the rebuilt image is not the one the build step recorded", () => {
		// Pushing it would publish an image Pulumi state does not describe.
		const h = makeHarness({ present: true });
		const other = join(h.dir, "store", "zzz999-image-other.json");
		const r = h.run({ STUB_BUILT_PATH: other });
		expect(r.status).not.toBe(0);
		expect(out(r)).toContain(h.storePath);
		expect(out(r)).toContain(other);
		expect(copyCount(h)).toBe(0);
	});

	it("fails without pushing when the rebuild fails", () => {
		const h = makeHarness({ present: false });
		const r = h.run({ STUB_BUILD_FAIL: "1" });
		expect(r.status).not.toBe(0);
		expect(copyCount(h)).toBe(0);
	});

	it("requires NIX_ATTR in push mode", () => {
		const h = makeHarness({ present: true });
		const r = h.run({ NIX_ATTR: "" });
		expect(r.status).not.toBe(0);
		expect(out(r)).toContain("NIX_ATTR");
		expect(copyCount(h)).toBe(0);
	});

	it("takes the build tree from the repo-root sidecar like the resolve step", () => {
		const h = makeHarness({ present: true });
		const stem = join(h.dir, "logs");
		mkdirSync(stem, { recursive: true });
		writeFileSync(join(stem, "repo-root"), "/sidecar/checkout\n");
		const r = h.run({ REPO_ROOT: "/ambient" });
		expect(r.status).toBe(0);
		const build = lines(h).find((x) => x.startsWith("BUILD "));
		expect(build).toContain("installable=/sidecar/checkout#");
	});

	it("does not build in resolve mode", () => {
		const h = makeHarness({ present: false });
		const r = h.run({ SCRIPT_MODE: "resolve", STORE_PATH: "", NIX_ATTR: "" });
		expect(r.status).toBe(0);
		expect(lines(h).some((x) => x.startsWith("BUILD "))).toBe(false);
	});
});
