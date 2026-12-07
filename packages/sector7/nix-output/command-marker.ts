import * as pulumi from "@pulumi/pulumi";

/**
 * Read a protocol value (`DIGEST_OUTPUT:…`, `STORE_PATH_OUTPUT:…`) from a
 * script-backed Command's stdout.
 *
 * The value is the first match of `value` right after `${marker}:`, anywhere
 * in stdout: the scripts merge stderr into stdout, so a stderr fragment with
 * no newline can precede the marker on its line. When there is none:
 *
 * - **preview**: warns against `resource` and yields an unknown. A preview
 *   reads an unchanged Command's stdout from state, which the next update may
 *   rewrite, so it cannot know the value and must not invent one.
 * - **update**: logs an error against `resource`, then fails.
 *
 * Both paths log before they give up, because a bare throw is lost when the
 * only consumer is a stack export: the Node SDK handles that rejection while
 * serializing outputs and never reports it, so the run fails as "run bailed"
 * with no message (jmmaloney4/garden#3325).
 */
export function commandMarker(
	stdout: pulumi.Output<string>,
	marker: string,
	value: RegExp,
	resource: pulumi.Resource,
	what: string,
): pulumi.Output<string> {
	const pattern = new RegExp(`${marker}:(${value.source})`);
	return stdout.apply((out): pulumi.Output<string> => {
		const match = (out ?? "").trim().match(pattern);
		if (match) {
			return pulumi.output(match[1]);
		}
		const missing = `${what}: the command's stdout has no ${marker} line`;
		if (pulumi.runtime.isDryRun()) {
			pulumi.log.warn(
				`${missing}; previewing the value as unknown. The update re-reads it, and fails if it is still missing.`,
				resource,
			);
			return pulumi.output(pulumi.unknown) as pulumi.Output<string>;
		}
		const message =
			`${missing}, so the value cannot be read. The stored stdout was not ` +
			"written by a completed run of this script; replace the command to re-run it " +
			"(`pulumi up --replace <this resource's URN>`).";
		pulumi.log.error(message, resource);
		throw new pulumi.RunError(message);
	});
}
