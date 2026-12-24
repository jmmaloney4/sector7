import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, beforeAll } from "vitest";

/**
 * Run a test file from its own empty working directory.
 *
 * `NixOutput` and `NixImage` write their command-log stems and repo-root
 * sidecars under `.pulumi/command-logs`, relative to the cwd. Test files run in
 * parallel workers that share the package's cwd, and each used to delete that
 * one directory in `afterAll`, so one file's cleanup raced the other's writes
 * (`ENOTEMPTY` on the removal, or a sidecar write landing in a directory that
 * had just been deleted). A private cwd per file removes the shared state
 * rather than retrying around it.
 */
export function useIsolatedCwd(): void {
	let original = "";
	let dir = "";
	beforeAll(() => {
		original = process.cwd();
		dir = mkdtempSync(join(tmpdir(), "sector7-test-cwd-"));
		process.chdir(dir);
	});
	afterAll(() => {
		process.chdir(original);
		rmSync(dir, { recursive: true, force: true });
	});
}
