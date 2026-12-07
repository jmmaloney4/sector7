import { execFileSync } from "node:child_process";
import * as pulumi from "@pulumi/pulumi";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { NixImage } from "../nix-image/nix-image";
import { commandMarker } from "../nix-output/command-marker";
import { cleanupFlakeRoots, makeFlakeRoot } from "./helpers/flake-root";

// The NixOutput child's drv trigger runs `nix eval` through execFileSync.
vi.mock("node:child_process", () => ({ execFileSync: vi.fn() }));

// jmmaloney4/garden#3325: a stored Command stdout without its protocol line
// made the digest apply throw; the throw reached only a stack export, which
// the Node SDK handles without reporting, so previews failed with no message.

const NO_MARKER = "=== push registry/example:dev ===\n=== push complete ===\n";
const WITH_MARKER = `${NO_MARKER}DIGEST_OUTPUT:sha256:abc123\n`;

let stdoutFor = (_name: string): string => WITH_MARKER;

function mock(preview: boolean): void {
	pulumi.runtime.setMocks(
		{
			newResource: (args) => {
				const state = { ...args.inputs } as Record<string, unknown>;
				if (args.type === "command:local:Command") {
					state.stdout = stdoutFor(args.name);
				} else if (args.type === "test:index:Stdout") {
					state.stdout = stdoutFor(args.name);
				}
				return { id: `${args.name}-id`, state };
			},
			call: (args) => args.inputs,
		},
		"project",
		"stack",
		preview,
	);
}

class Stdout extends pulumi.CustomResource {
	declare readonly stdout: pulumi.Output<string>;
	constructor(name: string) {
		super("test:index:Stdout", name, { stdout: undefined });
	}
}

// Settles an Output: its value and whether it is known, or the rejection.
async function settle<T>(
	o: pulumi.Output<T>,
): Promise<{ known: boolean; value?: T; error?: unknown }> {
	// Attach to every promise the Output holds before awaiting any, so a
	// rejection is never briefly unhandled.
	const internal = o as unknown as { promise(): Promise<T> };
	const value = internal.promise();
	const known = o.isKnown;
	const held = o as unknown as Record<string, unknown>;
	for (const p of [known, held.isSecret, held.allResources]) {
		if (p instanceof Promise) p.catch(() => undefined);
	}
	try {
		return { value: await value, known: await known };
	} catch (error) {
		return { known: false, error };
	}
}

let warn: ReturnType<typeof vi.spyOn>;
let error: ReturnType<typeof vi.spyOn>;
let savedRepoRoot: string | undefined;

beforeEach(() => {
	warn = vi.spyOn(pulumi.log, "warn").mockResolvedValue(undefined);
	error = vi.spyOn(pulumi.log, "error").mockResolvedValue(undefined);
	savedRepoRoot = process.env.REPO_ROOT;
	vi.mocked(execFileSync).mockReturnValue("/nix/store/drvhash-x.drv\n");
});

afterEach(() => {
	vi.restoreAllMocks();
	stdoutFor = () => WITH_MARKER;
	if (savedRepoRoot === undefined) delete process.env.REPO_ROOT;
	else process.env.REPO_ROOT = savedRepoRoot;
	cleanupFlakeRoots();
});

describe("commandMarker", () => {
	it("reads the value when the protocol line is present (negative control)", async () => {
		mock(true);
		const r = new Stdout("present");
		const got = await settle(
			commandMarker(r.stdout, "DIGEST_OUTPUT", /sha256:[a-f0-9]+/, r, "t"),
		);
		expect(got).toEqual({ known: true, value: "sha256:abc123" });
		expect(warn).not.toHaveBeenCalled();
		expect(error).not.toHaveBeenCalled();
	});

	it("previews a missing line as unknown, with a warning on the resource", async () => {
		stdoutFor = () => NO_MARKER;
		mock(true);
		const r = new Stdout("preview");
		const got = await settle(
			commandMarker(r.stdout, "DIGEST_OUTPUT", /sha256:[a-f0-9]+/, r, "t"),
		);
		expect(got.known).toBe(false);
		expect(got.error).toBeUndefined();
		expect(warn).toHaveBeenCalledWith(
			expect.stringContaining("no DIGEST_OUTPUT line"),
			r,
		);
		expect(error).not.toHaveBeenCalled();
	});

	it("fails an update on a missing line, logged against the resource", async () => {
		stdoutFor = () => NO_MARKER;
		mock(false);
		const r = new Stdout("update");
		const got = await settle(
			commandMarker(r.stdout, "DIGEST_OUTPUT", /sha256:[a-f0-9]+/, r, "t"),
		);
		expect(got.error).toBeInstanceOf(Error);
		expect(error).toHaveBeenCalledWith(
			expect.stringContaining("no DIGEST_OUTPUT line"),
			r,
		);
		expect(error.mock.calls[0][0]).toContain("pulumi up --replace");
	});

	it("does not take a value that fails its pattern", async () => {
		stdoutFor = () => "DIGEST_OUTPUT:not-a-digest\n";
		mock(true);
		const r = new Stdout("malformed");
		const got = await settle(
			commandMarker(r.stdout, "DIGEST_OUTPUT", /sha256:[a-f0-9]+/, r, "t"),
		);
		expect(got.known).toBe(false);
	});
});

// The update path is covered at the commandMarker level above: on an update the
// component's own registerOutputs rejects inside the SDK, which a test cannot
// handle without masking every unhandled rejection.
describe("commandMarker matching", () => {
	beforeEach(() => mock(true));

	it("finds the marker after a stderr fragment on the same line, as before", async () => {
		stdoutFor = () => "pushing… DIGEST_OUTPUT:sha256:abc123\n";
		const r = new Stdout("midline");
		const got = await settle(
			commandMarker(r.stdout, "DIGEST_OUTPUT", /sha256:[a-f0-9]+/, r, "t"),
		);
		expect(got).toEqual({ known: true, value: "sha256:abc123" });
	});

	it("does not take an empty store path", async () => {
		stdoutFor = () => "STORE_PATH_OUTPUT:\n";
		const r = new Stdout("empty");
		const got = await settle(
			commandMarker(r.stdout, "STORE_PATH_OUTPUT", /\S+/, r, "t"),
		);
		expect(got.known).toBe(false);
		expect(warn).toHaveBeenCalled();
	});
});

describe("NixImage with a stored push stdout that lacks DIGEST_OUTPUT", () => {
	function image(name: string): NixImage {
		const repoRoot = makeFlakeRoot();
		process.env.REPO_ROOT = repoRoot;
		return new NixImage(name, {
			nixAttr: "images.x",
			imageName: "x",
			imageTag: "dev",
			artifactRegistryUrl: "registry.example",
			repoRoot,
			authMode: "gcloud",
			pushGroup: false,
		});
	}

	beforeEach(() => {
		// Only the push Command loses its line; NixOutput's resolve keeps its own.
		stdoutFor = (name) =>
			name.endsWith("-push")
				? NO_MARKER
				: "STORE_PATH_OUTPUT:/nix/store/abc-x\n";
	});

	it("previews digest and imageRef as unknown instead of failing the run", async () => {
		mock(true);
		const img = image("img-preview");
		expect((await settle(img.digest)).known).toBe(false);
		const ref = await settle(img.imageRef);
		expect(ref.known).toBe(false);
		expect(ref.error).toBeUndefined();
		expect(warn).toHaveBeenCalledWith(
			expect.stringContaining("NixImage(img-preview) push"),
			expect.anything(),
		);
	});
});
