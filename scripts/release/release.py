#!/usr/bin/env python3
"""Prepare a release changelog pull request and tag its merged commit.

Interface
  prepare --version v0.N.P [--date YYYY-MM-DD] [--check NAME] [--apply]
      Refuses unless the tree is clean at origin/main, the tag exists neither
      locally nor on origin, the required GitHub check (default "nix / ✅ nix
      gate") is green on that commit, and CHANGELOG.md has a non-empty
      "## [Unreleased]" section and no "## [<version>]" heading. Dry run
      (default) fetches origin refs, prints the changelog diff and every
      action, touches no working-tree files, and creates no branches,
      commits, tags, or releases. --apply creates
      branch release-tool/<version>, moves Unreleased under
      "## [<version>] - <date>", commits, pushes and opens the pull request.
  publish --version v0.N.P --commit SHA [--check NAME] [--apply]
      Refuses unless the tree is clean, SHA is a merge commit (2 parents) on
      origin/main with the check green, the tag exists neither locally nor on
      origin, and CHANGELOG.md at SHA has an empty Unreleased and a non-empty
      <version> section. Dry run fetches origin refs and prints every action,
      creating nothing. --apply creates the annotated tag at SHA, pushes it,
      and creates the GitHub release "Release N" from the section notes.

Each subprocess times out after 60 seconds. Exit 0 on success, 1 on a refusal,
2 on a usage error.
"""

from __future__ import annotations

import argparse
import difflib
import json
import re
import shlex
import subprocess
import sys
from dataclasses import dataclass
from datetime import date, datetime, timezone
from pathlib import Path
from typing import Protocol

DEFAULT_CHECK = "nix / ✅ nix gate"
COMMAND_TIMEOUT_SECONDS = 60
VERSION_RE = re.compile(r"^v0\.([1-9]\d*)\.(0|[1-9]\d*)$", re.ASCII)
HEADING_RE = re.compile(r"^## \[(?P<name>[^\]]+)\].*$")
ORIGIN_RE = re.compile(r"github\.com[:/](?P<slug>[^/\s]+/[^/\s]+?)(?:\.git)?/?$")


class Refusal(Exception):
    """A release rule refused the action; the message says which rule."""


@dataclass
class Result:
    code: int
    out: str
    err: str


class CommandRunner(Protocol):
    def run(self, argv: list[str]) -> Result: ...


class Runner:
    """Run commands in the target repository with a timeout."""

    def __init__(self, cwd: Path, timeout: float = COMMAND_TIMEOUT_SECONDS):
        self.cwd = cwd
        self.timeout = timeout

    def run(self, argv: list[str]) -> Result:
        try:
            proc = subprocess.run(
                argv,
                cwd=self.cwd,
                text=True,
                capture_output=True,
                check=False,
                timeout=self.timeout,
            )
        except subprocess.TimeoutExpired as exc:
            out = _as_text(exc.stdout)
            err = _as_text(exc.stderr)
            message = f"command timed out after {self.timeout:g}s: {shlex.join(argv)}"
            return Result(124, out, f"{err.rstrip()}\n{message}".strip())
        return Result(proc.returncode, proc.stdout, proc.stderr)


def _as_text(value: str | bytes | None) -> str:
    if value is None:
        return ""
    if isinstance(value, bytes):
        return value.decode(errors="replace")
    return value


def validate_version(version: str) -> tuple[int, int]:
    match = VERSION_RE.fullmatch(version)
    if match is None:
        raise Refusal(f"{version!r} is not a release name (v0.N.P, e.g. v0.1.0)")
    return int(match.group(1)), int(match.group(2))


def validate_date(text: str) -> str:
    try:
        parsed = date.fromisoformat(text)
    except ValueError:
        raise Refusal(f"{text!r} is not a date (YYYY-MM-DD)") from None
    if parsed.isoformat() != text:
        raise Refusal(f"{text!r} is not a date (YYYY-MM-DD)")
    return text


def release_title(version: str) -> str:
    n, p = validate_version(version)
    return f"Release {n}" if p == 0 else f"Release {n}.{p}"


def _heading_name(line: str) -> str | None:
    match = HEADING_RE.match(line)
    return match.group("name") if match else None


def _section_range(lines: list[str], name: str) -> tuple[int, int] | None:
    matches = [i for i, line in enumerate(lines) if _heading_name(line) == name]
    if not matches:
        return None
    if len(matches) > 1:
        raise Refusal(f"CHANGELOG.md has more than one '## [{name}]' heading")
    start = matches[0]
    end = next(
        (
            i
            for i in range(start + 1, len(lines))
            if _heading_name(lines[i]) is not None
        ),
        len(lines),
    )
    return start, end


def _has_entries(lines: list[str]) -> bool:
    for line in lines:
        stripped = line.strip()
        if not stripped or re.match(r"^#{3,}\s", stripped):
            continue
        return True
    return False


def move_unreleased(text: str, version: str, day: str) -> str:
    lines = text.splitlines()
    if not lines:
        raise Refusal("CHANGELOG.md is empty")
    if _section_range(lines, version) is not None:
        raise Refusal(f"CHANGELOG.md already has a '## [{version}]' heading")
    found = _section_range(lines, "Unreleased")
    if found is None:
        raise Refusal("CHANGELOG.md has no '## [Unreleased]' heading")
    start, end = found
    body = lines[start + 1 : end]
    if not _has_entries(body):
        raise Refusal(
            "'Unreleased' in CHANGELOG.md is empty; there is nothing to release"
        )
    while body and not body[0].strip():
        body.pop(0)
    while body and not body[-1].strip():
        body.pop()
    out_lines = lines[: start + 1] + ["", f"## [{version}] - {day}", ""] + body
    if end < len(lines):
        out_lines += [""] + lines[end:]
    result = "\n".join(out_lines)
    if text.endswith("\n"):
        result += "\n"
    return result


def release_notes(text: str, version: str) -> str:
    lines = text.splitlines()
    found = _section_range(lines, "Unreleased")
    if found is None:
        raise Refusal("CHANGELOG.md has no '## [Unreleased]' heading")
    start, end = found
    if _has_entries(lines[start + 1 : end]):
        raise Refusal(
            "'Unreleased' in CHANGELOG.md is not empty; move its entries first"
        )
    found = _section_range(lines, version)
    if found is None:
        raise Refusal(f"CHANGELOG.md has no '## [{version}]' heading")
    start, end = found
    body = lines[start + 1 : end]
    if not _has_entries(body):
        raise Refusal(f"CHANGELOG.md section '## [{version}]' is empty")
    return "\n".join(body).strip()


def _redact_url(url: str) -> str:
    """Strip credentials from a URL before printing it in an error."""
    url = re.sub(r"(://)[^/\s]+@", r"\1***@", url)
    return re.sub(r"^[^/\s]+@", "***@", url)


def repo_slug(runner: CommandRunner) -> str:
    result = runner.run(["git", "remote", "get-url", "origin"])
    if result.code != 0:
        raise Refusal(
            f"origin remote is missing: {result.err.strip() or result.out.strip()}"
        )
    url = result.out.strip()
    match = ORIGIN_RE.search(url)
    if match is None:
        raise Refusal(
            f"cannot parse a GitHub repository from origin URL {_redact_url(url)!r}"
        )
    return match.group("slug")


def resolve_commit(runner: CommandRunner, revision: str) -> str:
    result = runner.run(["git", "rev-parse", "--verify", f"{revision}^{{commit}}"])
    if result.code != 0:
        raise Refusal(
            f"{revision!r} is not a commit in this repository: "
            f"{result.err.strip() or result.out.strip()}"
        )
    return result.out.strip()


def check_clean(runner: CommandRunner) -> None:
    result = runner.run(["git", "status", "--porcelain"])
    if result.code != 0:
        raise Refusal(f"git status failed: {result.err.strip() or result.out.strip()}")
    if result.out.strip():
        raise Refusal(f"working tree is dirty:\n{result.out.rstrip()}")


def check_tag_absent(runner: CommandRunner, version: str) -> None:
    local = runner.run(["git", "tag", "--list", version])
    if local.code != 0:
        raise Refusal(
            f"cannot list local tags: {local.err.strip() or local.out.strip()}"
        )
    if local.out.strip():
        raise Refusal(f"tag {version} already exists locally")
    remote = runner.run(
        ["git", "ls-remote", "--tags", "origin", f"refs/tags/{version}"]
    )
    if remote.code != 0:
        raise Refusal(
            f"cannot list remote tags: {remote.err.strip() or remote.out.strip()}"
        )
    if remote.out.strip():
        raise Refusal(f"tag {version} already exists on origin")


def check_on_main(runner: CommandRunner, commit: str, origin_main: str) -> None:
    result = runner.run(["git", "merge-base", "--is-ancestor", commit, origin_main])
    if result.code == 1:
        raise Refusal(f"commit {commit} is not on origin/main")
    if result.code != 0:
        raise Refusal(
            f"cannot check main ancestry: {result.err.strip() or result.out.strip()}"
        )


def check_merge_commit(runner: CommandRunner, commit: str) -> None:
    result = runner.run(["git", "rev-list", "--parents", "-n", "1", commit])
    if result.code != 0:
        raise Refusal(
            f"cannot read parents of {commit}: {result.err.strip() or result.out.strip()}"
        )
    parts = result.out.split()
    if not parts or parts[0] != commit:
        raise Refusal(f"cannot read parents of {commit}")
    parents = len(parts) - 1
    if parents != 2:
        raise Refusal(
            f"commit {commit} has {parents} parent(s); expected a merge commit "
            "(2 parents). Pass the pull request's merge commit."
        )


def check_ci(runner: CommandRunner, slug: str, commit: str, name: str) -> None:
    result = runner.run(
        [
            "gh",
            "api",
            "--paginate",
            "--slurp",
            f"repos/{slug}/commits/{commit}/check-runs?per_page=100",
        ]
    )
    if result.code != 0:
        raise Refusal(
            f"cannot read check runs on {commit}: {result.err.strip() or result.out.strip()}"
        )
    try:
        data = json.loads(result.out)
    except json.JSONDecodeError:
        raise Refusal(f"cannot parse check-runs response for {commit}") from None
    pages = data if isinstance(data, list) else [data]
    runs = [
        run
        for page in pages
        if isinstance(page, dict)
        for run in page.get("check_runs", [])
    ]
    matches = [run for run in runs if run.get("name") == name]
    if not matches:
        raise Refusal(
            f"CI check {name!r} is missing on {commit}; wait for it to run and try again"
        )
    # Check-run ids are monotonic, and a queued rerun can report null
    # timestamps; ordering by time would let an older completed run win.
    latest = max(matches, key=lambda run: run.get("id", 0))
    status = latest.get("status") or "unknown"
    if status != "completed":
        raise Refusal(
            f"CI check {name!r} on {commit} is {status}, not completed; "
            "wait for it to finish and run again"
        )
    conclusion = latest.get("conclusion")
    if conclusion != "success":
        raise Refusal(
            f"CI check {name!r} on {commit} concluded {conclusion}, not success"
        )


def _hint(label: str, commands: list[list[str]]) -> str:
    return "\n".join([f"{label}:"] + ["  " + shlex.join(argv) for argv in commands])


def _action(runner: CommandRunner, out, argv: list[str], apply: bool) -> Result:
    out("+ " + shlex.join(argv))
    if not apply:
        return Result(0, "", "")
    result = runner.run(argv)
    if result.code != 0:
        raise Refusal(
            f"command failed ({result.code}): {shlex.join(argv)}\n"
            f"{result.err.strip() or result.out.strip()}"
        )
    if result.out.strip():
        out(result.out.rstrip())
    return result


def prepare(
    *,
    version: str,
    day: str,
    check: str,
    apply: bool,
    runner: CommandRunner,
    repo: Path,
    out=print,
) -> None:
    validate_version(version)
    validate_date(day)
    check_clean(runner)
    if not apply:
        out(
            "dry run: the fetch below runs; no files, branches, tags, or releases change"
        )
    _action(runner, out, ["git", "fetch", "origin", "main"], True)
    origin_main = resolve_commit(runner, "origin/main")
    head = resolve_commit(runner, "HEAD")
    if head != origin_main:
        raise Refusal(
            f"HEAD {head} is not origin/main {origin_main}; check out and update main"
        )
    check_tag_absent(runner, version)
    branch = f"release-tool/{version}"
    local_branch = runner.run(["git", "branch", "--list", branch])
    if local_branch.code != 0:
        raise Refusal(
            f"cannot list branches: {local_branch.err.strip() or local_branch.out.strip()}"
        )
    if local_branch.out.strip():
        raise Refusal(f"branch {branch} already exists locally")
    remote_branch = runner.run(
        ["git", "ls-remote", "--heads", "origin", f"refs/heads/{branch}"]
    )
    if remote_branch.code != 0:
        raise Refusal(
            f"cannot list remote branches: {remote_branch.err.strip() or remote_branch.out.strip()}"
        )
    if remote_branch.out.strip():
        raise Refusal(f"branch {branch} already exists on origin")
    slug = repo_slug(runner)
    check_ci(runner, slug, head, check)
    changelog = repo / "CHANGELOG.md"
    if not changelog.is_file():
        raise Refusal(f"{changelog} does not exist")
    old_text = changelog.read_text(encoding="utf-8")
    new_text = move_unreleased(old_text, version, day)
    title = f"docs(changelog): release {version}"
    body = (
        f"Moves `Unreleased` under `## [{version}] - {day}` for the {version} cut. "
        "Prepared by sector7's release tool; the changelog section is the release notes."
    )
    add_args = ["git", "add", "CHANGELOG.md"]
    commit_args = ["git", "commit", "-m", title]
    push_args = ["git", "push", "-u", "origin", f"HEAD:refs/heads/{branch}"]
    pr_args = [
        "gh",
        "pr",
        "create",
        "--base",
        "main",
        "--head",
        branch,
        "--title",
        title,
        "--body",
        body,
    ]
    _action(runner, out, ["git", "switch", "-c", branch], apply)
    out(f"write {changelog.name}:")
    diff = difflib.unified_diff(
        old_text.splitlines(keepends=True),
        new_text.splitlines(keepends=True),
        fromfile="a/CHANGELOG.md",
        tofile="b/CHANGELOG.md",
    )
    text_diff = "".join(diff).rstrip()
    if out is print:
        print(text_diff)
    else:
        out(text_diff)
    if apply:
        changelog.write_text(new_text, encoding="utf-8")
    try:
        _action(runner, out, add_args, apply)
        _action(runner, out, commit_args, apply)
    except Refusal as exc:
        raise Refusal(
            f"{exc}\n"
            + _hint(
                f"branch {branch} exists locally; finish with",
                [add_args, commit_args, push_args, pr_args],
            )
            + "\n"
            + _hint(
                "or clean up with",
                [
                    [
                        "git",
                        "restore",
                        "--source=HEAD",
                        "--staged",
                        "--worktree",
                        "CHANGELOG.md",
                    ],
                    ["git", "switch", "main"],
                    ["git", "branch", "-D", branch],
                ],
            )
        ) from None
    try:
        _action(runner, out, push_args, apply)
    except Refusal as exc:
        raise Refusal(
            f"{exc}\n"
            + _hint(
                f"branch {branch} is committed locally; finish with",
                [push_args, pr_args],
            )
        ) from None
    try:
        _action(runner, out, pr_args, apply)
    except Refusal as exc:
        raise Refusal(
            f"{exc}\n" + _hint(f"branch {branch} is pushed; finish with", [pr_args])
        ) from None


def publish(
    *,
    version: str,
    commit: str,
    check: str,
    apply: bool,
    runner: CommandRunner,
    out=print,
) -> None:
    validate_version(version)
    check_clean(runner)
    if not apply:
        out(
            "dry run: the fetch below runs; no files, branches, tags, or releases change"
        )
    _action(runner, out, ["git", "fetch", "origin", "main"], True)
    origin_main = resolve_commit(runner, "origin/main")
    sha = resolve_commit(runner, commit)
    check_on_main(runner, sha, origin_main)
    check_merge_commit(runner, sha)
    check_tag_absent(runner, version)
    slug = repo_slug(runner)
    check_ci(runner, slug, sha, check)
    shown = runner.run(["git", "show", f"{sha}:CHANGELOG.md"])
    if shown.code != 0:
        raise Refusal(
            f"CHANGELOG.md does not exist at {sha}: "
            f"{shown.err.strip() or shown.out.strip()}"
        )
    notes = release_notes(shown.out, version)
    title = release_title(version)
    tag_args = ["git", "tag", "-a", version, "-m", f"{title} ({version})", sha]
    push_args = ["git", "push", "origin", f"refs/tags/{version}"]
    release_args = [
        "gh",
        "release",
        "create",
        version,
        "--verify-tag",
        "--title",
        title,
        "--notes",
        notes,
    ]
    _action(runner, out, tag_args, apply)
    try:
        _action(runner, out, push_args, apply)
    except Refusal as exc:
        raise Refusal(
            f"{exc}\n"
            + _hint(
                f"tag {version} exists locally at {sha}; finish with",
                [push_args, release_args],
            )
        ) from None
    try:
        _action(runner, out, release_args, apply)
    except Refusal as exc:
        raise Refusal(
            f"{exc}\n"
            + _hint(f"tag {version} is pushed at {sha}; finish with", [release_args])
        ) from None


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="release.py")
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("prepare", "publish"):
        cmd = sub.add_parser(name)
        cmd.add_argument("--version", required=True)
        cmd.add_argument("--check", default=DEFAULT_CHECK)
        cmd.add_argument("--apply", action="store_true")
        if name == "prepare":
            cmd.add_argument(
                "--date", default=datetime.now(tz=timezone.utc).date().isoformat()
            )
        else:
            cmd.add_argument("--commit", required=True)
    return parser


def main(argv: list[str] | None = None, runner: CommandRunner | None = None) -> int:
    args = build_parser().parse_args(argv)
    repo = Path.cwd()
    runner = runner or Runner(repo)
    try:
        if args.command == "prepare":
            prepare(
                version=args.version,
                day=args.date,
                check=args.check,
                apply=args.apply,
                runner=runner,
                repo=repo,
            )
        else:
            publish(
                version=args.version,
                commit=args.commit,
                check=args.check,
                apply=args.apply,
                runner=runner,
            )
    except Refusal as exc:
        print(f"release: refused: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
