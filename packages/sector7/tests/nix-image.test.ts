import { execFileSync } from "node:child_process";
import { readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import * as command from "@pulumi/command";
import * as pulumi from "@pulumi/pulumi";
import {
	afterAll,
	afterEach,
	beforeAll,
	beforeEach,
	describe,
	expect,
	it,
	vi,
} from "vitest";
import { NixImage } from "../nix-image/nix-image";
import { NixImagePushGroup } from "../nix-image/push-group";
import { REPO_ROOT_SIDECAR } from "../nix-output/nix-output";
import { cleanupFlakeRoots, makeFlakeRoot } from "./helpers/flake-root";

vi.mock("node:child_process", () => ({
	execFileSync: vi.fn(),
}));

// The NixOutput child's default changeDetection ("drv") evaluates the
// drvPath via execFileSync during resource construction.
const MOCK_DRV_PATH = "/nix/store/drvhash123-my-image.drv";

type MockResource = {
	type: string;
	name: string;
	inputs: Record<string, unknown>;
};

const resources: MockResource[] = [];

beforeAll(() => {
	pulumi.runtime.setMocks({
		newResource: (args) => {
			const state = args.inputs;

			// For command.local.Command, simulate stdout with appropriate markers.
			// `create` is now a fixed "bash -s" for every script-backed command
			// (the script content is piped via `stdin` instead, so a spurious
			// resolved-path change never forces a replace) — so which script
			// this is has to be identified from stdin's content, not create.
			if (args.type === "command:local:Command") {
				const stdin = state.stdin as string | undefined;

				if (stdin?.includes("Resolve or build a nix flake attribute")) {
					// NixOutput: simulate store path output
					const storePath = "/nix/store/abc123-my-image";
					(state as Record<string, unknown>).stdout =
						`=== Resolved: ${storePath} ===\nSTORE_PATH_OUTPUT:${storePath}\n`;
				} else if (stdin?.includes("Push a nix2container image")) {
					// Push or resolve: simulate digest output
					(state as Record<string, unknown>).stdout =
						"=== Pushed registry/example:dev ===\n=== Digest: sha256:abc123def456 ===\nDIGEST_OUTPUT:sha256:abc123def456\n";
				}
			}

			resources.push({
				type: args.type,
				name: args.name,
				inputs: state as Record<string, unknown>,
			});

			return {
				id: `${args.name}-id`,
				state,
			};
		},
		call: (args) => args.inputs,
	});
});

// See the note in nix-output.test.ts: NixOutput refuses a synthetic
// repoRoot that is not a flake checkout and that disagrees with the
// ambient REPO_ROOT/FLAKE_ROOT (#384).
let TEST_REPO_ROOT = "";
let savedRepoRoot: string | undefined;
let savedFlakeRoot: string | undefined;

afterEach(() => {
	if (savedRepoRoot === undefined) delete process.env.REPO_ROOT;
	else process.env.REPO_ROOT = savedRepoRoot;
	if (savedFlakeRoot === undefined) delete process.env.FLAKE_ROOT;
	else process.env.FLAKE_ROOT = savedFlakeRoot;
	cleanupFlakeRoots();
});

beforeEach(() => {
	savedRepoRoot = process.env.REPO_ROOT;
	savedFlakeRoot = process.env.FLAKE_ROOT;
	TEST_REPO_ROOT = makeFlakeRoot();
	process.env.REPO_ROOT = TEST_REPO_ROOT;
	delete process.env.FLAKE_ROOT;
	resources.length = 0;
	vi.mocked(execFileSync).mockReturnValue(`${MOCK_DRV_PATH}\n`);
});

afterAll(() => {
	rmSync(".pulumi/command-logs", { recursive: true, force: true });
});

function resolveOutput<T>(value: pulumi.Input<T>): Promise<T> {
	return new Promise((resolve) => {
		pulumi.output(value).apply((resolved) => {
			resolve(resolved as T);
			return resolved;
		});
	});
}

function byName(fragment: string): MockResource[] {
	return resources.filter((resource) => resource.name.includes(fragment));
}

describe("NixImage", () => {
	it("creates NixOutput child + push command in build mode", async () => {
		const img = new NixImage("test-build", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "my-image",
			imageTag: "dev",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
		});

		await resolveOutput(img.digest);

		// Should create a NixOutput child
		const nixOutputs = resources.filter(
			(r) =>
				r.type === "sector7:nix:NixOutput" && r.name === "test-build-build",
		);
		expect(nixOutputs).toHaveLength(1);

		// Should create a NixOutput command (build-resolve) and a push command (push)
		const buildCmds = byName("test-build-build-resolve");
		const pushCmds = byName("test-build-push");
		expect(buildCmds).toHaveLength(1);
		expect(pushCmds).toHaveLength(1);

		const pushCmd = pushCmds[0];
		expect(pushCmd.type).toBe("command:local:Command");
		expect(pushCmd.inputs.environment).toMatchObject({
			IMAGE_NAME: "my-image",
			IMAGE_TAG: "dev",
			ARTIFACT_REGISTRY_URL: "us-east1-docker.pkg.dev/my-project/my-repo",
			AUTH_MODE: "gcloud",
			SCRIPT_MODE: "push",
		});

		await expect(resolveOutput(img.gitSha)).resolves.toEqual(
			expect.any(String),
		);
		await expect(resolveOutput(img.gitDirty)).resolves.toEqual(
			expect.any(Boolean),
		);
		await expect(resolveOutput(img.gitBranch)).resolves.toEqual(
			expect.any(String),
		);
	});

	it("creates a resolve command in resolve mode", async () => {
		const img = new NixImage("test-resolve", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "my-image",
			imageTag: "v1.0.0",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
			mode: "resolve",
		});

		await resolveOutput(img.digest);
		await expect(resolveOutput(img.gitSha)).resolves.toEqual(
			expect.any(String),
		);

		// Resolve mode should NOT create a NixOutput child
		const nixOutputs = resources.filter(
			(r) =>
				r.type === "sector7:nix:NixOutput" && r.name.includes("test-resolve"),
		);
		expect(nixOutputs).toHaveLength(0);

		// Should create a single resolve command
		const cmds = byName("test-resolve-resolve");
		expect(cmds).toHaveLength(1);

		const cmd = cmds[0];
		expect(cmd.type).toBe("command:local:Command");

		// The script content is piped via stdin now, not referenced by path in
		// `create` — a fixed `create` is the whole point of the fix.
		expect(cmd.inputs.create).toBe("bash -s");
		const stdin = cmd.inputs.stdin as string;
		expect(stdin).toContain("Push a nix2container image");
		expect(cmd.inputs.environment).toMatchObject({
			IMAGE_NAME: "my-image",
			IMAGE_TAG: "v1.0.0",
			ARTIFACT_REGISTRY_URL: "us-east1-docker.pkg.dev/my-project/my-repo",
			AUTH_MODE: "gcloud",
			SCRIPT_MODE: "resolve",
			COMMAND_LOG_STEM: ".pulumi/command-logs/test-resolve",
		});
	});

	it("parses DIGEST_OUTPUT marker from stdout correctly", async () => {
		const img = new NixImage("test-digest", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "my-image",
			imageTag: "dev",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
		});

		const digest = await resolveOutput(img.digest);
		expect(digest).toBe("sha256:abc123def456");
	});

	it("produces correct imageRef with digest", async () => {
		const img = new NixImage("test-ref", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "my-image",
			imageTag: "dev",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
		});

		const imageRef = await resolveOutput(img.imageRef);
		expect(imageRef).toBe(
			"us-east1-docker.pkg.dev/my-project/my-repo/my-image@sha256:abc123def456",
		);
	});

	it("uses additive triggers with imageTag first when no triggers specified", async () => {
		const img = new NixImage("test-triggers-default", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "my-image",
			imageTag: "dev",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
		});

		await resolveOutput(img.digest);

		// NixOutput child triggers: [nixAttr, drvPath, imageTag]
		const buildCmds = byName("test-triggers-default-build-resolve");
		expect(buildCmds).toHaveLength(1);
		const buildTriggers = buildCmds[0].inputs.triggers as string[];
		expect(buildTriggers).toEqual([
			"packages.x86_64-linux.my-image",
			MOCK_DRV_PATH,
			"dev",
		]);

		// Push command should also have imageTag as trigger
		const pushCmds = byName("test-triggers-default-push");
		expect(pushCmds).toHaveLength(1);
		const pushTriggers = pushCmds[0].inputs.triggers as string[];
		expect(pushTriggers).toEqual(["dev", "/nix/store/abc123-my-image"]);
	});

	it("uses additive triggers: imageTag plus custom triggers", async () => {
		const img = new NixImage("test-triggers-custom", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "my-image",
			imageTag: "dev",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
			triggers: ["custom-trigger-1", "custom-trigger-2"],
		});

		await resolveOutput(img.digest);

		const pushCmds = byName("test-triggers-custom-push");
		expect(pushCmds).toHaveLength(1);
		const triggers = pushCmds[0].inputs.triggers as string[];
		expect(triggers).toEqual([
			"dev",
			"/nix/store/abc123-my-image",
			"custom-trigger-1",
			"custom-trigger-2",
		]);
	});

	it("uses resolve mode additive triggers with imageTag first", async () => {
		const img = new NixImage("test-resolve-triggers", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "my-image",
			imageTag: "v2.0.0",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
			mode: "resolve",
		});

		await resolveOutput(img.digest);

		const cmds = byName("test-resolve-triggers-resolve");
		expect(cmds).toHaveLength(1);

		const triggers = cmds[0].inputs.triggers as string[];
		expect(triggers).toEqual(["v2.0.0"]);
	});

	it("produces correct imageRef in resolve mode", async () => {
		const img = new NixImage("test-resolve-ref", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "my-image",
			imageTag: "v1.0.0",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
			mode: "resolve",
		});

		const imageRef = await resolveOutput(img.imageRef);
		expect(imageRef).toBe(
			"us-east1-docker.pkg.dev/my-project/my-repo/my-image@sha256:abc123def456",
		);
	});

	it("registers outputs imageRef and digest", async () => {
		const img = new NixImage("test-outputs", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "my-image",
			imageTag: "dev",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
		});

		const digest = await resolveOutput(img.digest);
		const imageRef = await resolveOutput(img.imageRef);

		expect(digest).toBeTruthy();
		expect(imageRef).toBeTruthy();
		expect(imageRef).toContain(digest);
	});

	it("uses the sector7:nix:NixImage type token", async () => {
		const img = new NixImage("test-type-token", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "my-image",
			imageTag: "dev",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
		});

		await resolveOutput(img.digest);

		const component = resources.find(
			(r) => r.type === "sector7:nix:NixImage" && r.name === "test-type-token",
		);
		expect(component).toBeDefined();
	});

	it("does not register repoRoot as a tracked input", async () => {
		// repoRoot is an absolute checkout-specific path whose value provably
		// does not affect the build (two clean worktrees of one commit evaluate
		// to the same drvPath). Registering it makes every preview from a
		// different checkout churn `[diff: ~repoRoot]` on unchanged content.
		// Without this test, re-adding it to super() would pass silently.
		const img = new NixImage("test-no-reporoot", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "my-image",
			imageTag: "dev",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
		});

		await resolveOutput(img.digest);

		for (const type of ["sector7:nix:NixImage", "sector7:nix:NixOutput"]) {
			const component = resources.find(
				(r) => r.type === type && r.name.startsWith("test-no-reporoot"),
			);
			expect(component, `${type} should have been registered`).toBeDefined();
			expect(
				Object.keys(component?.inputs ?? {}),
				`${type} must not track repoRoot`,
			).not.toContain("repoRoot");
		}
	});

	it("passes STORE_PATH from NixOutput to push command in build mode", async () => {
		const img = new NixImage("test-store-path", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "my-image",
			imageTag: "dev",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
		});

		await resolveOutput(img.digest);

		const pushCmds = byName("test-store-path-push");
		expect(pushCmds).toHaveLength(1);
		const env = pushCmds[0].inputs.environment as Record<string, unknown>;
		expect(env.STORE_PATH).toBe("/nix/store/abc123-my-image");
	});

	it("gives the push command what it needs to rebuild its own input (#572)", async () => {
		// The push realises its image itself right before copying, because the
		// build step's `--no-link` output is unrooted and can be collected before
		// the push runs. That needs the flake attribute and the build tree.
		const img = new NixImage("test-self-realise", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "my-image",
			imageTag: "dev",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
		});

		await resolveOutput(img.digest);

		const pushCmds = byName("test-self-realise-push");
		expect(pushCmds).toHaveLength(1);
		const env = pushCmds[0].inputs.environment as Record<string, unknown>;
		expect(env.NIX_ATTR).toBe("packages.x86_64-linux.my-image");
		// The tree travels out-of-band, as for NixOutput (ADR-021): never as a
		// tracked input, so it cannot churn across checkouts.
		expect(JSON.stringify(pushCmds[0].inputs)).not.toContain(TEST_REPO_ROOT);
		const sidecar = join(
			".pulumi/command-logs/test-self-realise",
			REPO_ROOT_SIDECAR,
		);
		expect(readFileSync(sidecar, "utf8").trim()).toBe(TEST_REPO_ROOT);
	});

	it("keeps the push command's triggers unchanged, so no consumer replaces (#572)", async () => {
		// `triggers` is what forces a REPLACE on a Command; everything else is an
		// in-place update that re-runs once. Adding to the push's triggers would
		// replace the push in every consumer's next up.
		const img = new NixImage("test-push-triggers", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "my-image",
			imageTag: "dev",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
			triggers: ["extra"],
		});

		await resolveOutput(img.digest);

		const pushCmds = byName("test-push-triggers-push");
		expect(pushCmds[0].inputs.triggers).toEqual([
			"dev",
			"/nix/store/abc123-my-image",
			"extra",
		]);
		expect(pushCmds[0].inputs.create).toBe("bash -s");
	});

	it("registers its push into an explicit push group (build mode)", async () => {
		const group = new NixImagePushGroup();
		expect(group.dependencies()).toHaveLength(0);

		const img = new NixImage("group-build", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "build-img",
			imageTag: "dev",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
			pushGroup: group,
		});
		await resolveOutput(img.digest);

		// The push command was registered, so the group now hands the next push
		// a dependency. (Serial/primer chaining across multiple pushes is
		// covered by the unit tests in nix-image-push-group.test.ts.)
		expect(group.dependencies()).toHaveLength(1);
	});

	it("does not register resolve-mode images into a push group", async () => {
		const group = new NixImagePushGroup();

		const img = new NixImage("group-resolve", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "resolve-only",
			imageTag: "v1.0.0",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
			mode: "resolve",
			pushGroup: group,
		});
		await resolveOutput(img.digest);

		// Resolve mode performs no upload, so it never joins the group.
		expect(group.dependencies()).toHaveLength(0);
	});

	it("still produces a working push when coordination is opted out (pushGroup: false)", async () => {
		const img = new NixImage("group-optout", {
			nixAttr: "packages.x86_64-linux.my-image",
			imageName: "optout",
			imageTag: "dev",
			artifactRegistryUrl: "us-east1-docker.pkg.dev/my-project/my-repo",
			repoRoot: TEST_REPO_ROOT,
			pushGroup: false,
		});

		const digest = await resolveOutput(img.digest);
		expect(digest).toBe("sha256:abc123def456");

		const pushCmds = byName("group-optout-push");
		expect(pushCmds).toHaveLength(1);
	});
});
