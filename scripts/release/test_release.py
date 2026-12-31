#!/usr/bin/env python3
"""Tests for release.py, including one refusal test per rule."""

from __future__ import annotations

import contextlib
import io
import json
import sys
import tempfile
import unittest
from collections.abc import Callable
from pathlib import Path
from typing import cast

import release

MAIN_SHA = "a" * 40
HEAD_SHA = "b" * 40
PARENT_SHA = "c" * 40
VERSION = "v0.1.0"
DAY = "2027-01-04"
BRANCH = "release-tool/v0.1.0"
SLUG = "jmmaloney4/sector7"
ORIGIN = f"git@github.com:{SLUG}.git"
CHECK = release.DEFAULT_CHECK

CHANGELOG = """# Changelog

## [Unreleased]

Intro paragraph.

### Added

- Something new.

### Removed

- Something old.
"""

EXPECTED_MOVED = """# Changelog

## [Unreleased]

## [v0.1.0] - 2027-01-04

Intro paragraph.

### Added

- Something new.

### Removed

- Something old.
"""

RELEASED = """# Changelog

## [Unreleased]

## [v0.1.0] - 2027-01-04

### Added

- Something new.
"""


HandlerResult = (
    release.Result | tuple[int, str, str] | Callable[[list[str]], release.Result]
)


class FakeRunner:
    """Prefix-matched canned command results, recording every call."""

    def __init__(self, handlers: list[tuple[list[str], HandlerResult]] | None = None):
        self.handlers: list[tuple[list[str], HandlerResult]] = list(handlers or [])
        self.calls: list[list[str]] = []

    def on(self, prefix: list[str], result: HandlerResult) -> FakeRunner:
        self.handlers.insert(0, (list(prefix), result))
        return self

    def run(self, argv: list[str]) -> release.Result:
        self.calls.append(list(argv))
        for prefix, result in self.handlers:
            if argv[: len(prefix)] == prefix:
                if isinstance(result, release.Result):
                    return result
                if isinstance(result, tuple):
                    code, out, err = cast(tuple[int, str, str], result)
                    return release.Result(code, out, err)
                return result(argv)
        return release.Result(127, "", "unexpected command: " + " ".join(argv))

    def commands(self) -> list[str]:
        return [" ".join(call) for call in self.calls]

    def ran(self, prefix: list[str]) -> bool:
        return any(call[: len(prefix)] == prefix for call in self.calls)


def ci_page(runs: list[dict]) -> release.Result:
    page = {"total_count": len(runs), "check_runs": runs}
    return release.Result(0, json.dumps([page]), "")


def ci_run(
    name: str = CHECK,
    status: str = "completed",
    conclusion: str | None = "success",
    run_id: int = 1,
    stamp: str = "2026-12-30T10:00:00Z",
) -> dict:
    return {
        "id": run_id,
        "name": name,
        "status": status,
        "conclusion": conclusion,
        "completed_at": stamp if status == "completed" else None,
        "started_at": stamp,
    }


def prepare_runner() -> FakeRunner:
    return FakeRunner(
        [
            (["git", "status", "--porcelain"], (0, "", "")),
            (
                ["git", "rev-parse", "--verify", "origin/main^{commit}"],
                (0, MAIN_SHA + "\n", ""),
            ),
            (
                ["git", "rev-parse", "--verify", "HEAD^{commit}"],
                (0, MAIN_SHA + "\n", ""),
            ),
            (["git", "tag", "--list", VERSION], (0, "", "")),
            (["git", "branch", "--list", BRANCH], (0, "", "")),
            (
                ["git", "ls-remote", "--tags", "origin", f"refs/tags/{VERSION}"],
                (0, "", ""),
            ),
            (
                ["git", "ls-remote", "--heads", "origin", f"refs/heads/{BRANCH}"],
                (0, "", ""),
            ),
            (["git", "remote", "get-url", "origin"], (0, ORIGIN + "\n", "")),
            (["gh", "api"], ci_page([ci_run()])),
            (["git", "fetch"], (0, "", "")),
            (["git", "switch"], (0, "", "")),
            (["git", "add"], (0, "", "")),
            (["git", "commit"], (0, "", "")),
            (["git", "push"], (0, "", "")),
            (["gh", "pr", "create"], (0, "https://github.com/x/y/pull/1\n", "")),
        ]
    )


def publish_runner() -> FakeRunner:
    return FakeRunner(
        [
            (["git", "status", "--porcelain"], (0, "", "")),
            (
                ["git", "rev-parse", "--verify", "origin/main^{commit}"],
                (0, MAIN_SHA + "\n", ""),
            ),
            (
                ["git", "rev-parse", "--verify", f"{MAIN_SHA}^{{commit}}"],
                (0, MAIN_SHA + "\n", ""),
            ),
            (["git", "merge-base", "--is-ancestor", MAIN_SHA, MAIN_SHA], (0, "", "")),
            (
                ["git", "rev-list", "--parents", "-n", "1", MAIN_SHA],
                (0, f"{MAIN_SHA} {HEAD_SHA} {PARENT_SHA}\n", ""),
            ),
            (["git", "tag", "--list", VERSION], (0, "", "")),
            (
                ["git", "ls-remote", "--tags", "origin", f"refs/tags/{VERSION}"],
                (0, "", ""),
            ),
            (["git", "remote", "get-url", "origin"], (0, ORIGIN + "\n", "")),
            (["gh", "api"], ci_page([ci_run()])),
            (["git", "show", f"{MAIN_SHA}:CHANGELOG.md"], (0, RELEASED, "")),
            (["git", "fetch"], (0, "", "")),
            (["git", "tag", "-a"], (0, "", "")),
            (["git", "push"], (0, "", "")),
            (
                ["gh", "release", "create"],
                (0, "https://github.com/x/y/releases/tag/v0.1.0\n", ""),
            ),
        ]
    )


class ReleaseTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self._tmp.name)
        (self.repo / "CHANGELOG.md").write_text(CHANGELOG, encoding="utf-8")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def run_prepare(
        self,
        runner: FakeRunner,
        *,
        version: str = VERSION,
        day: str = DAY,
        apply: bool = False,
        check: str = CHECK,
    ) -> list[str]:
        lines: list[str] = []
        release.prepare(
            version=version,
            day=day,
            check=check,
            apply=apply,
            runner=runner,
            repo=self.repo,
            out=lines.append,
        )
        return lines

    def run_publish(
        self,
        runner: FakeRunner,
        *,
        version: str = VERSION,
        commit: str = MAIN_SHA,
        apply: bool = False,
        check: str = CHECK,
    ) -> list[str]:
        lines: list[str] = []
        release.publish(
            version=version,
            commit=commit,
            check=check,
            apply=apply,
            runner=runner,
            out=lines.append,
        )
        return lines

    def assertRefused(self, pattern: str, call) -> None:
        with self.assertRaises(release.Refusal) as caught:
            call()
        self.assertRegex(str(caught.exception), pattern)


class PureTests(unittest.TestCase):
    def test_validate_version_accepts_release_names(self) -> None:
        self.assertEqual(release.validate_version("v0.1.0"), (1, 0))
        self.assertEqual(release.validate_version("v0.12.7"), (12, 7))

    def test_validate_version_rejects_bad_names(self) -> None:
        for bad in [
            "1.2.3",
            "v1.0.0",
            "v0.0.1",
            "v0.01.0",
            "v0.1",
            "v0.1.x",
            "v0.1.01",
        ]:
            with self.subTest(bad=bad), self.assertRaises(release.Refusal):
                release.validate_version(bad)

    def test_validate_date(self) -> None:
        self.assertEqual(release.validate_date("2027-01-04"), "2027-01-04")
        for bad in ["2027-1-4", "20270104", "2027-02-30", "Jan 4", ""]:
            with self.subTest(bad=bad), self.assertRaises(release.Refusal):
                release.validate_date(bad)

    def test_release_title(self) -> None:
        self.assertEqual(release.release_title("v0.1.0"), "Release 1")
        self.assertEqual(release.release_title("v0.1.2"), "Release 1.2")
        self.assertEqual(release.release_title("v0.12.1"), "Release 12.1")

    def test_move_unreleased(self) -> None:
        self.assertEqual(
            release.move_unreleased(CHANGELOG, VERSION, DAY), EXPECTED_MOVED
        )

    def test_move_unreleased_keeps_following_release(self) -> None:
        text = "# Changelog\n\n## [Unreleased]\n\n- New.\n\n## [v0.0.1] - 2026-12-01\n\n- Old.\n"
        self.assertEqual(
            release.move_unreleased(text, VERSION, DAY),
            "# Changelog\n\n## [Unreleased]\n\n## [v0.1.0] - 2027-01-04\n\n- New.\n\n"
            "## [v0.0.1] - 2026-12-01\n\n- Old.\n",
        )

    def test_move_unreleased_refuses_existing_version(self) -> None:
        with self.assertRaisesRegex(release.Refusal, "already has"):
            release.move_unreleased(RELEASED, VERSION, DAY)

    def test_move_unreleased_refuses_missing_heading(self) -> None:
        with self.assertRaisesRegex(release.Refusal, "no '## \\[Unreleased\\]'"):
            release.move_unreleased(
                "# Changelog\n\n## [v0.0.1] - 2026-12-01\n\n- Old.\n", VERSION, DAY
            )

    def test_move_unreleased_refuses_empty(self) -> None:
        text = "# Changelog\n\n## [Unreleased]\n\n### Added\n\n## [v0.0.1] - 2026-12-01\n\n- Old.\n"
        with self.assertRaisesRegex(release.Refusal, "is empty"):
            release.move_unreleased(text, VERSION, DAY)

    def test_move_unreleased_refuses_duplicate_heading(self) -> None:
        text = CHANGELOG + "\n## [Unreleased]\n\n- Again.\n"
        with self.assertRaisesRegex(release.Refusal, "more than one"):
            release.move_unreleased(text, VERSION, DAY)

    def test_move_unreleased_refuses_version_heading_with_link(self) -> None:
        text = (
            "# Changelog\n\n## [Unreleased]\n\n- New.\n\n"
            "## [v0.1.0](https://example.com/compare)\n\n- Old.\n"
        )
        with self.assertRaisesRegex(release.Refusal, "already has"):
            release.move_unreleased(text, VERSION, DAY)

    def test_release_notes_accepts_version_heading_without_date(self) -> None:
        text = "# Changelog\n\n## [Unreleased]\n\n## [v0.1.0]\n\n### Added\n\n- x\n"
        self.assertEqual(release.release_notes(text, VERSION), "### Added\n\n- x")

    def test_move_unreleased_refuses_empty_file(self) -> None:
        with self.assertRaisesRegex(release.Refusal, "empty"):
            release.move_unreleased("", VERSION, DAY)

    def test_release_notes(self) -> None:
        self.assertEqual(
            release.release_notes(RELEASED, VERSION), "### Added\n\n- Something new."
        )

    def test_release_notes_refuses_missing_unreleased(self) -> None:
        with self.assertRaisesRegex(release.Refusal, "no '## \\[Unreleased\\]'"):
            release.release_notes("## [v0.1.0] - 2027-01-04\n\n- x\n", VERSION)

    def test_release_notes_refuses_non_empty_unreleased(self) -> None:
        text = EXPECTED_MOVED.replace(
            "## [Unreleased]\n\n", "## [Unreleased]\n\n- Late.\n\n", 1
        )
        with self.assertRaisesRegex(release.Refusal, "not empty"):
            release.release_notes(text, VERSION)

    def test_release_notes_refuses_missing_version(self) -> None:
        text = "# Changelog\n\n## [Unreleased]\n"
        with self.assertRaisesRegex(release.Refusal, "no '## \\[v0.1.0\\]'"):
            release.release_notes(text, VERSION)

    def test_release_notes_refuses_empty_section(self) -> None:
        text = (
            "# Changelog\n\n## [Unreleased]\n\n## [v0.1.0] - 2027-01-04\n\n### Added\n"
        )
        with self.assertRaisesRegex(release.Refusal, "is empty"):
            release.release_notes(text, VERSION)


class PrepareRefusalTests(ReleaseTestCase):
    def test_refuses_invalid_version(self) -> None:
        self.assertRefused(
            "not a release name",
            lambda: self.run_prepare(prepare_runner(), version="v1.0.0"),
        )

    def test_refuses_invalid_date(self) -> None:
        self.assertRefused(
            "not a date", lambda: self.run_prepare(prepare_runner(), day="2027-1-4")
        )

    def test_refuses_dirty_tree(self) -> None:
        runner = prepare_runner().on(
            ["git", "status", "--porcelain"], (0, " M CHANGELOG.md\n", "")
        )
        self.assertRefused("dirty", lambda: self.run_prepare(runner))

    def test_refuses_status_failure(self) -> None:
        runner = prepare_runner().on(
            ["git", "status", "--porcelain"], (128, "", "not a repo")
        )
        self.assertRefused("git status failed", lambda: self.run_prepare(runner))

    def test_refuses_head_not_origin_main(self) -> None:
        runner = prepare_runner().on(
            ["git", "rev-parse", "--verify", "HEAD^{commit}"], (0, HEAD_SHA + "\n", "")
        )
        self.assertRefused("not origin/main", lambda: self.run_prepare(runner))

    def test_refuses_missing_origin_main(self) -> None:
        runner = prepare_runner().on(
            ["git", "rev-parse", "--verify", "origin/main^{commit}"],
            (128, "", "unknown revision"),
        )
        self.assertRefused("not a commit", lambda: self.run_prepare(runner))

    def test_refuses_local_tag(self) -> None:
        runner = prepare_runner().on(
            ["git", "tag", "--list", VERSION], (0, VERSION + "\n", "")
        )
        self.assertRefused("already exists locally", lambda: self.run_prepare(runner))

    def test_refuses_remote_tag(self) -> None:
        runner = prepare_runner().on(
            ["git", "ls-remote", "--tags", "origin", f"refs/tags/{VERSION}"],
            (0, f"{MAIN_SHA}\trefs/tags/{VERSION}\n", ""),
        )
        self.assertRefused("already exists on origin", lambda: self.run_prepare(runner))

    def test_refuses_tag_list_failure(self) -> None:
        runner = prepare_runner().on(
            ["git", "tag", "--list", VERSION], (1, "", "fatal")
        )
        self.assertRefused("cannot list local tags", lambda: self.run_prepare(runner))

    def test_refuses_remote_tag_list_failure(self) -> None:
        runner = prepare_runner().on(
            ["git", "ls-remote", "--tags", "origin", f"refs/tags/{VERSION}"],
            (128, "", "network down"),
        )
        self.assertRefused("cannot list remote tags", lambda: self.run_prepare(runner))

    def test_refuses_local_branch(self) -> None:
        runner = prepare_runner().on(
            ["git", "branch", "--list", BRANCH], (0, f"* {BRANCH}\n", "")
        )
        self.assertRefused("already exists locally", lambda: self.run_prepare(runner))

    def test_refuses_remote_branch(self) -> None:
        runner = prepare_runner().on(
            ["git", "ls-remote", "--heads", "origin", f"refs/heads/{BRANCH}"],
            (0, f"{MAIN_SHA}\trefs/heads/{BRANCH}\n", ""),
        )
        self.assertRefused("already exists on origin", lambda: self.run_prepare(runner))

    def test_refuses_missing_origin_remote(self) -> None:
        runner = prepare_runner().on(
            ["git", "remote", "get-url", "origin"], (2, "", "No such remote")
        )
        self.assertRefused("origin remote is missing", lambda: self.run_prepare(runner))

    def test_refuses_unparseable_origin(self) -> None:
        runner = prepare_runner().on(
            ["git", "remote", "get-url", "origin"], (0, "/srv/sector7\n", "")
        )
        self.assertRefused(
            "cannot parse a GitHub repository", lambda: self.run_prepare(runner)
        )

    def test_refuses_unparseable_origin_without_leaking_credentials(self) -> None:
        urls = [
            "https://user:secret-token@github.example.com/org/repo.git",
            "user:secret-token@github.example.com:org/repo.git",
        ]
        for url in urls:
            with self.subTest(url=url):
                runner = prepare_runner().on(
                    ["git", "remote", "get-url", "origin"], (0, url + "\n", "")
                )
                with self.assertRaises(release.Refusal) as caught:
                    self.run_prepare(runner)
                message = str(caught.exception)
                self.assertIn("cannot parse a GitHub repository", message)
                self.assertIn("github.example.com", message)
                self.assertNotIn("secret-token", message)
                self.assertNotIn("user:", message)

    def test_refuses_missing_ci_check(self) -> None:
        runner = prepare_runner().on(["gh", "api"], ci_page([ci_run(name="other")]))
        self.assertRefused("is missing", lambda: self.run_prepare(runner))

    def test_refuses_pending_ci_check(self) -> None:
        runner = prepare_runner().on(
            ["gh", "api"], ci_page([ci_run(status="in_progress", conclusion=None)])
        )
        self.assertRefused(
            "in_progress, not completed", lambda: self.run_prepare(runner)
        )

    def test_refuses_failed_ci_check(self) -> None:
        runner = prepare_runner().on(
            ["gh", "api"], ci_page([ci_run(conclusion="failure")])
        )
        self.assertRefused("concluded failure", lambda: self.run_prepare(runner))

    def test_refuses_ci_api_failure(self) -> None:
        runner = prepare_runner().on(["gh", "api"], (1, "", "HTTP 404"))
        self.assertRefused("cannot read check runs", lambda: self.run_prepare(runner))

    def test_refuses_unparseable_ci_response(self) -> None:
        runner = prepare_runner().on(["gh", "api"], (0, "not json", ""))
        self.assertRefused("cannot parse check-runs", lambda: self.run_prepare(runner))

    def test_refuses_missing_changelog(self) -> None:
        (self.repo / "CHANGELOG.md").unlink()
        self.assertRefused("does not exist", lambda: self.run_prepare(prepare_runner()))

    def test_refuses_empty_unreleased(self) -> None:
        (self.repo / "CHANGELOG.md").write_text(
            "# Changelog\n\n## [Unreleased]\n\n### Added\n", encoding="utf-8"
        )
        self.assertRefused("is empty", lambda: self.run_prepare(prepare_runner()))

    def test_refuses_existing_version_heading(self) -> None:
        (self.repo / "CHANGELOG.md").write_text(RELEASED, encoding="utf-8")
        self.assertRefused("already has", lambda: self.run_prepare(prepare_runner()))

    def test_refuses_missing_unreleased_heading(self) -> None:
        (self.repo / "CHANGELOG.md").write_text(
            "# Changelog\n\n## [v0.0.1] - 2026-12-01\n\n- Old.\n", encoding="utf-8"
        )
        self.assertRefused(
            "no '## \\[Unreleased\\]'", lambda: self.run_prepare(prepare_runner())
        )


class PrepareBehaviorTests(ReleaseTestCase):
    def test_dry_run_prints_every_action_and_changes_nothing(self) -> None:
        runner = prepare_runner()
        lines = self.run_prepare(runner)
        output = "\n".join(lines)
        self.assertIn(
            "dry run: the fetch below runs; no files, branches, tags, or releases change",
            output,
        )
        self.assertIn("+ git fetch origin main", output)
        self.assertIn("+## [v0.1.0] - 2027-01-04", output)
        self.assertIn("## [Unreleased]", output)
        self.assertIn(f"+ git switch -c {BRANCH}", output)
        self.assertIn("+ git add CHANGELOG.md", output)
        self.assertIn("+ git commit -m 'docs(changelog): release v0.1.0'", output)
        self.assertIn(f"+ git push -u origin HEAD:refs/heads/{BRANCH}", output)
        self.assertIn("+ gh pr create --base main --head", output)
        self.assertEqual(
            (self.repo / "CHANGELOG.md").read_text(encoding="utf-8"), CHANGELOG
        )
        self.assertTrue(runner.ran(["git", "fetch", "origin", "main"]))
        commands = runner.commands()
        self.assertLess(
            commands.index("git fetch origin main"),
            commands.index("git rev-parse --verify origin/main^{commit}"),
        )
        for prefix in [
            ["git", "switch"],
            ["git", "add"],
            ["git", "commit"],
            ["git", "push"],
            ["gh", "pr"],
        ]:
            self.assertFalse(runner.ran(prefix), prefix)

    def test_apply_moves_section_and_opens_pr(self) -> None:
        runner = prepare_runner()
        lines = self.run_prepare(runner, apply=True)
        self.assertEqual(
            (self.repo / "CHANGELOG.md").read_text(encoding="utf-8"), EXPECTED_MOVED
        )
        self.assertIn("write CHANGELOG.md:", lines)
        self.assertTrue(runner.ran(["git", "fetch", "origin", "main"]))
        self.assertTrue(runner.ran(["git", "switch", "-c", BRANCH]))
        self.assertTrue(runner.ran(["git", "add", "CHANGELOG.md"]))
        self.assertTrue(
            runner.ran(["git", "commit", "-m", "docs(changelog): release v0.1.0"])
        )
        self.assertTrue(
            runner.ran(["git", "push", "-u", "origin", f"HEAD:refs/heads/{BRANCH}"])
        )
        self.assertTrue(
            runner.ran(["gh", "pr", "create", "--base", "main", "--head", BRANCH])
        )
        order = [
            runner.commands().index("git fetch origin main"),
            runner.commands().index(f"git switch -c {BRANCH}"),
            runner.commands().index("git add CHANGELOG.md"),
            runner.commands().index("git commit -m docs(changelog): release v0.1.0"),
            runner.commands().index(f"git push -u origin HEAD:refs/heads/{BRANCH}"),
        ]
        self.assertEqual(order, sorted(order))

    def test_commit_failure_prints_recovery_commands(self) -> None:
        runner = prepare_runner().on(["git", "commit"], (1, "", "hook failed"))
        with self.assertRaises(release.Refusal) as caught:
            self.run_prepare(runner, apply=True)
        message = str(caught.exception)
        self.assertIn("command failed", message)
        self.assertIn(f"branch {BRANCH} exists locally", message)
        self.assertIn("git add CHANGELOG.md", message)
        self.assertIn("git commit -m 'docs(changelog): release v0.1.0'", message)
        self.assertIn(f"git push -u origin HEAD:refs/heads/{BRANCH}", message)
        self.assertIn(f"gh pr create --base main --head {BRANCH}", message)
        self.assertIn(
            "git restore --source=HEAD --staged --worktree CHANGELOG.md", message
        )
        self.assertIn(f"git branch -D {BRANCH}", message)

    def test_push_failure_prints_recovery_commands(self) -> None:
        runner = prepare_runner().on(["git", "push"], (1, "", "network"))
        with self.assertRaises(release.Refusal) as caught:
            self.run_prepare(runner, apply=True)
        message = str(caught.exception)
        self.assertIn(f"branch {BRANCH} is committed locally", message)
        self.assertIn(f"git push -u origin HEAD:refs/heads/{BRANCH}", message)
        self.assertIn(f"gh pr create --base main --head {BRANCH}", message)

    def test_pr_create_failure_prints_recovery_command(self) -> None:
        runner = prepare_runner().on(["gh", "pr", "create"], (1, "", "network"))
        with self.assertRaises(release.Refusal) as caught:
            self.run_prepare(runner, apply=True)
        message = str(caught.exception)
        self.assertIn(f"branch {BRANCH} is pushed", message)
        self.assertIn(f"gh pr create --base main --head {BRANCH}", message)

    def test_latest_ci_run_wins(self) -> None:
        runner = prepare_runner().on(
            ["gh", "api"],
            ci_page(
                [
                    ci_run(
                        run_id=1, conclusion="failure", stamp="2026-12-30T09:00:00Z"
                    ),
                    ci_run(
                        run_id=2, conclusion="success", stamp="2026-12-30T11:00:00Z"
                    ),
                ]
            ),
        )
        self.run_prepare(runner)

    def test_latest_queued_ci_run_with_null_timestamps_refuses(self) -> None:
        queued = {
            **ci_run(status="queued", conclusion=None, run_id=2),
            "started_at": None,
        }
        runner = prepare_runner().on(
            ["gh", "api"],
            ci_page(
                [
                    ci_run(
                        run_id=1, conclusion="success", stamp="2026-12-30T09:00:00Z"
                    ),
                    queued,
                ]
            ),
        )
        self.assertRefused("queued, not completed", lambda: self.run_prepare(runner))

    def test_latest_failed_ci_run_refuses(self) -> None:
        runner = prepare_runner().on(
            ["gh", "api"],
            ci_page(
                [
                    ci_run(
                        run_id=1, conclusion="success", stamp="2026-12-30T09:00:00Z"
                    ),
                    ci_run(
                        run_id=2, conclusion="failure", stamp="2026-12-30T11:00:00Z"
                    ),
                ]
            ),
        )
        self.assertRefused("concluded failure", lambda: self.run_prepare(runner))


class PublishRefusalTests(ReleaseTestCase):
    def test_refuses_invalid_version(self) -> None:
        self.assertRefused(
            "not a release name",
            lambda: self.run_publish(publish_runner(), version="v0.0.1"),
        )

    def test_refuses_dirty_tree(self) -> None:
        runner = publish_runner().on(
            ["git", "status", "--porcelain"], (0, " M x\n", "")
        )
        self.assertRefused("dirty", lambda: self.run_publish(runner))

    def test_refuses_unknown_commit(self) -> None:
        runner = publish_runner().on(
            ["git", "rev-parse", "--verify", f"{MAIN_SHA}^{{commit}}"],
            (128, "", "unknown"),
        )
        self.assertRefused("not a commit", lambda: self.run_publish(runner))

    def test_refuses_commit_not_on_main(self) -> None:
        runner = publish_runner().on(
            ["git", "merge-base", "--is-ancestor", MAIN_SHA, MAIN_SHA], (1, "", "")
        )
        self.assertRefused("is not on origin/main", lambda: self.run_publish(runner))

    def test_refuses_commit_that_is_not_a_merge_commit(self) -> None:
        runner = publish_runner().on(
            ["git", "rev-list", "--parents", "-n", "1", MAIN_SHA],
            (0, f"{MAIN_SHA} {HEAD_SHA}\n", ""),
        )
        self.assertRefused(
            "expected a merge commit \\(2 parents\\)", lambda: self.run_publish(runner)
        )

    def test_refuses_local_tag(self) -> None:
        runner = publish_runner().on(
            ["git", "tag", "--list", VERSION], (0, VERSION + "\n", "")
        )
        self.assertRefused("already exists locally", lambda: self.run_publish(runner))

    def test_refuses_remote_tag(self) -> None:
        runner = publish_runner().on(
            ["git", "ls-remote", "--tags", "origin", f"refs/tags/{VERSION}"],
            (0, f"{MAIN_SHA}\trefs/tags/{VERSION}\n", ""),
        )
        self.assertRefused("already exists on origin", lambda: self.run_publish(runner))

    def test_refuses_missing_origin_remote(self) -> None:
        runner = publish_runner().on(
            ["git", "remote", "get-url", "origin"], (2, "", "No such remote")
        )
        self.assertRefused("origin remote is missing", lambda: self.run_publish(runner))

    def test_refuses_missing_ci_check(self) -> None:
        runner = publish_runner().on(["gh", "api"], ci_page([ci_run(name="other")]))
        self.assertRefused("is missing", lambda: self.run_publish(runner))

    def test_refuses_pending_ci_check(self) -> None:
        runner = publish_runner().on(
            ["gh", "api"], ci_page([ci_run(status="queued", conclusion=None)])
        )
        self.assertRefused("queued, not completed", lambda: self.run_publish(runner))

    def test_refuses_failed_ci_check(self) -> None:
        runner = publish_runner().on(
            ["gh", "api"], ci_page([ci_run(conclusion="failure")])
        )
        self.assertRefused("concluded failure", lambda: self.run_publish(runner))

    def test_refuses_missing_changelog_at_commit(self) -> None:
        runner = publish_runner().on(
            ["git", "show", f"{MAIN_SHA}:CHANGELOG.md"],
            (128, "", "path does not exist"),
        )
        self.assertRefused("does not exist at", lambda: self.run_publish(runner))

    def test_refuses_non_empty_unreleased(self) -> None:
        runner = publish_runner().on(
            ["git", "show", f"{MAIN_SHA}:CHANGELOG.md"],
            (
                0,
                "# Changelog\n\n## [Unreleased]\n\n- Late.\n\n## [v0.1.0] - 2027-01-04\n\n- x\n",
                "",
            ),
        )
        self.assertRefused("not empty", lambda: self.run_publish(runner))

    def test_refuses_missing_version_section(self) -> None:
        runner = publish_runner().on(
            ["git", "show", f"{MAIN_SHA}:CHANGELOG.md"],
            (0, "# Changelog\n\n## [Unreleased]\n", ""),
        )
        self.assertRefused("no '## \\[v0.1.0\\]'", lambda: self.run_publish(runner))

    def test_refuses_empty_version_section(self) -> None:
        runner = publish_runner().on(
            ["git", "show", f"{MAIN_SHA}:CHANGELOG.md"],
            (
                0,
                "# Changelog\n\n## [Unreleased]\n\n## [v0.1.0] - 2027-01-04\n\n### Added\n",
                "",
            ),
        )
        self.assertRefused("is empty", lambda: self.run_publish(runner))


class PublishBehaviorTests(ReleaseTestCase):
    def test_dry_run_prints_every_action_and_changes_nothing(self) -> None:
        runner = publish_runner()
        lines = self.run_publish(runner)
        output = "\n".join(lines)
        self.assertIn(
            "dry run: the fetch below runs; no files, branches, tags, or releases change",
            output,
        )
        self.assertIn("+ git fetch origin main", output)
        self.assertIn(f"+ git tag -a {VERSION} -m 'Release 1 (v0.1.0)'", output)
        self.assertIn(f"+ git push origin refs/tags/{VERSION}", output)
        self.assertIn(
            f"+ gh release create {VERSION} --verify-tag --title 'Release 1'", output
        )
        self.assertTrue(runner.ran(["git", "fetch", "origin", "main"]))
        commands = runner.commands()
        self.assertLess(
            commands.index("git fetch origin main"),
            commands.index("git rev-parse --verify origin/main^{commit}"),
        )
        for prefix in [
            ["git", "tag", "-a"],
            ["git", "push"],
            ["gh", "release"],
        ]:
            self.assertFalse(runner.ran(prefix), prefix)

    def test_apply_tags_pushes_and_creates_release(self) -> None:
        runner = publish_runner()
        self.run_publish(runner, apply=True)
        self.assertTrue(runner.ran(["git", "fetch", "origin", "main"]))
        self.assertTrue(
            runner.ran(
                ["git", "tag", "-a", VERSION, "-m", "Release 1 (v0.1.0)", MAIN_SHA]
            )
        )
        self.assertTrue(runner.ran(["git", "push", "origin", f"refs/tags/{VERSION}"]))
        self.assertTrue(
            runner.ran(
                [
                    "gh",
                    "release",
                    "create",
                    VERSION,
                    "--verify-tag",
                    "--title",
                    "Release 1",
                    "--notes",
                    "### Added\n\n- Something new.",
                ]
            )
        )
        order = [
            runner.commands().index("git fetch origin main"),
            runner.commands().index(
                f"git tag -a {VERSION} -m Release 1 ({VERSION}) {MAIN_SHA}"
            ),
            runner.commands().index(f"git push origin refs/tags/{VERSION}"),
        ]
        self.assertEqual(order, sorted(order))

    def test_patch_release_title(self) -> None:
        version = "v0.12.3"
        changelog = RELEASED.replace("v0.1.0", version)
        runner = publish_runner()
        runner.on(["git", "tag", "--list", version], (0, "", ""))
        runner.on(
            ["git", "ls-remote", "--tags", "origin", f"refs/tags/{version}"],
            (0, "", ""),
        )
        runner.on(["git", "show", f"{MAIN_SHA}:CHANGELOG.md"], (0, changelog, ""))
        self.run_publish(runner, version=version, apply=True)
        self.assertTrue(
            runner.ran(
                ["git", "tag", "-a", version, "-m", "Release 12.3 (v0.12.3)", MAIN_SHA]
            )
        )

    def test_apply_refuses_when_a_command_fails(self) -> None:
        runner = publish_runner().on(["git", "tag", "-a"], (1, "", "tag exists"))
        self.assertRefused(
            "command failed", lambda: self.run_publish(runner, apply=True)
        )

    def test_tag_push_failure_prints_recovery_commands(self) -> None:
        runner = publish_runner().on(["git", "push"], (1, "", "network"))
        with self.assertRaises(release.Refusal) as caught:
            self.run_publish(runner, apply=True)
        message = str(caught.exception)
        self.assertIn(f"tag {VERSION} exists locally at {MAIN_SHA}", message)
        self.assertIn(f"git push origin refs/tags/{VERSION}", message)
        self.assertIn(f"gh release create {VERSION} --verify-tag", message)

    def test_gh_release_create_failure_prints_recovery_command(self) -> None:
        runner = publish_runner().on(["gh", "release", "create"], (1, "", "network"))
        with self.assertRaises(release.Refusal) as caught:
            self.run_publish(runner, apply=True)
        message = str(caught.exception)
        self.assertIn(f"tag {VERSION} is pushed at {MAIN_SHA}", message)
        self.assertIn(f"gh release create {VERSION} --verify-tag", message)


class RunnerTests(unittest.TestCase):
    def test_timeout_returns_clear_message(self) -> None:
        runner = release.Runner(Path.cwd(), timeout=0.2)
        result = runner.run([sys.executable, "-c", "import time; time.sleep(5)"])
        self.assertEqual(result.code, 124)
        self.assertIn("command timed out after 0.2s", result.err)
        self.assertIn("time.sleep(5)", result.err)


class MainTests(unittest.TestCase):
    def test_refusal_exits_1(self) -> None:
        stdout, stderr = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = release.main(["prepare", "--version", "nope"], runner=FakeRunner())
        self.assertEqual(code, 1)
        self.assertIn("release: refused:", stderr.getvalue())

    def test_usage_error_exits_2(self) -> None:
        with (
            contextlib.redirect_stderr(io.StringIO()),
            self.assertRaises(SystemExit) as caught,
        ):
            release.main(["publish", "--version", VERSION], runner=FakeRunner())
        self.assertEqual(caught.exception.code, 2)


if __name__ == "__main__":
    unittest.main()
