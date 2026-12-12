#!/usr/bin/env python3
"""Unit tests for Gate A and self-hosted-default Swift CI fallback watchdog (#341, #342)."""

from __future__ import annotations

import datetime as dt
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import swift_watchdog as sw  # noqa: E402

REPO = "openabdev/openab-computer"
NOW = dt.datetime(2026, 12, 12, 2, 0, 0, tzinfo=dt.timezone.utc)


def make_pr(
    *,
    num: int = 999,
    state: str = "open",
    head_repo: str = REPO,
    assoc: str = "MEMBER",
    labels: list[str] | None = None,
    sha: str = "abc1234",
    updated_at: str = "2026-12-12T01:58:00Z",
) -> dict:
    return {
        "number": num,
        "state": state,
        "head": {"repo": {"full_name": head_repo}, "sha": sha},
        "author_association": assoc,
        "labels": [{"name": n} for n in (labels or [])],
        "updated_at": updated_at,
    }


class SwiftWatchdogTests(unittest.TestCase):
    def test_gate_a_accepts_same_repo_trusted_without_label_and_exact_sha(self) -> None:
        pr = make_pr(assoc="COLLABORATOR", labels=[], sha="deadbeef")
        ok, reason = sw.verify_dispatch_pr(pr, REPO, "deadbeef")
        self.assertTrue(ok, reason)

    def test_gate_a_rejects_fork_pr_and_untrusted_author(self) -> None:
        pr = make_pr(head_repo="contributor/openab-computer")
        ok, reason = sw.verify_dispatch_pr(pr, REPO, "abc1234")
        self.assertFalse(ok)
        self.assertIn("fork PR rejected", reason)

        for ext_assoc in ("NONE", "FIRST_TIME_CONTRIBUTOR"):
            ok2, _ = sw.verify_dispatch_pr(make_pr(assoc=ext_assoc), REPO, "abc1234")
            self.assertFalse(ok2)

    def test_gate_a_rejects_ci_hosted_override_and_stale_sha(self) -> None:
        pr_hosted = make_pr(labels=["ci-hosted"], sha="abc1234")
        ok, reason = sw.verify_dispatch_pr(pr_hosted, REPO, "abc1234")
        self.assertFalse(ok)
        self.assertIn("ci-hosted", reason)

        pr = make_pr(sha="newsha999")
        ok2, reason2 = sw.verify_dispatch_pr(pr, REPO, "oldsha000")
        self.assertFalse(ok2)
        self.assertIn("SHA mismatch", reason2)

    def test_watchdog_triggers_hosted_fallback_on_selfhosted_failure_or_cancelled(self) -> None:
        pr = make_pr()
        for conclusion in ("failure", "cancelled", "timed_out"):
            jobs = [{"name": "Swift build & test (Tart)", "status": "completed", "conclusion": conclusion}]
            trigger, _ = sw.needs_hosted_fallback(now=NOW, pr=pr, repo=REPO, jobs=jobs)
            self.assertTrue(trigger)

    def test_watchdog_triggers_on_tart_queued_over_5m_and_ignores_under_5m(self) -> None:
        pr = make_pr()
        too_short = [{"name": "Swift build & test (Tart)", "status": "queued", "created_at": (NOW - dt.timedelta(minutes=4)).isoformat()}]
        trigger_short, _ = sw.needs_hosted_fallback(now=NOW, pr=pr, repo=REPO, jobs=too_short)
        self.assertFalse(trigger_short)

        too_long = [{"name": "Swift build & test (Tart)", "status": "queued", "created_at": (NOW - dt.timedelta(minutes=6)).isoformat()}]
        trigger_long, _ = sw.needs_hosted_fallback(now=NOW, pr=pr, repo=REPO, jobs=too_long)
        self.assertTrue(trigger_long)

    def test_watchdog_triggers_when_no_selfhosted_run_after_5m(self) -> None:
        pr_recent = make_pr(updated_at="2026-12-12T01:57:00Z")
        t_recent, _ = sw.needs_hosted_fallback(now=NOW, pr=pr_recent, repo=REPO, jobs=[])
        self.assertFalse(t_recent)

        pr_stale = make_pr(updated_at="2026-12-12T01:54:00Z")
        t_stale, _ = sw.needs_hosted_fallback(now=NOW, pr=pr_stale, repo=REPO, jobs=[])
        self.assertTrue(t_stale)

    def test_watchdog_skips_fork_and_already_ci_hosted_pr(self) -> None:
        jobs = [{"name": "Swift build & test (Tart)", "status": "completed", "conclusion": "failure"}]
        fork_trigger, _ = sw.needs_hosted_fallback(now=NOW, pr=make_pr(head_repo="fork/repo"), repo=REPO, jobs=jobs)
        self.assertFalse(fork_trigger)

        hosted_trigger, _ = sw.needs_hosted_fallback(now=NOW, pr=make_pr(labels=["ci-hosted"]), repo=REPO, jobs=jobs)
        self.assertFalse(hosted_trigger)

    def test_cmd_watch_labels_ci_hosted_and_dispatches_hosted_fallback(self) -> None:
        class FakeGH:
            def __init__(self) -> None:
                self.posts: list[tuple[str, dict]] = []

            def request(self, method: str, path: str, body: dict | None = None):
                if method == "GET" and "/pulls?" in path:
                    return [make_pr(assoc="OWNER", sha="abc1234")]
                if method == "GET" and path.endswith("/commits/abc1234/status"):
                    return {
                        "statuses": [{
                            "context": "CI/Swift build & test (self-hosted)",
                            "target_url": "https://github.com/openabdev/openab-computer/actions/runs/555",
                            "updated_at": "2026-12-12T01:59:00Z",
                        }]
                    }
                if method == "GET" and "/actions/runs/555/jobs" in path:
                    return {"jobs": [{"name": "Swift build & test (Tart)", "status": "completed", "conclusion": "failure"}]}
                if method == "POST":
                    self.posts.append((path, body or {}))
                    return {}
                raise AssertionError(f"unexpected {method} {path}")

        gh = FakeGH()
        rc = sw.cmd_watch(gh, REPO)
        self.assertEqual(rc, 0)
        self.assertEqual(len(gh.posts), 2)
        self.assertEqual(
            gh.posts[0],
            (
                f"/repos/{REPO}/actions/workflows/swift-hosted-fallback.yml/dispatches",
                {"ref": "main", "inputs": {"pr_number": "999", "head_sha": "abc1234"}},
            ),
        )
        self.assertEqual(gh.posts[1], (f"/repos/{REPO}/issues/999/labels", {"labels": ["ci-hosted"]}))

    def test_verify_hosted_pr_allows_ci_hosted_and_enforces_gate_a_and_sha(self) -> None:
        ok, reason = sw.verify_hosted_pr(make_pr(labels=["ci-hosted"], assoc="COLLABORATOR", sha="abc1234"), REPO, "abc1234")
        self.assertTrue(ok, reason)

        ok_fork, _ = sw.verify_hosted_pr(make_pr(head_repo="fork/openab-computer", labels=["ci-hosted"]), REPO, "abc1234")
        self.assertFalse(ok_fork)

        ok_ext, _ = sw.verify_hosted_pr(make_pr(assoc="NONE", labels=["ci-hosted"]), REPO, "abc1234")
        self.assertFalse(ok_ext)

        ok_sha, _ = sw.verify_hosted_pr(make_pr(labels=["ci-hosted"], sha="newsha"), REPO, "oldsha")
        self.assertFalse(ok_sha)

    def test_gate_failure_and_run_name_fallback_when_status_has_no_run_id(self) -> None:
        gate_fail_jobs = [{"name": "Re-verify Gate A & SHA binding", "status": "completed", "conclusion": "failure"}]
        trigger, reason = sw.needs_hosted_fallback(now=NOW, pr=make_pr(), repo=REPO, jobs=gate_fail_jobs)
        self.assertTrue(trigger)
        self.assertIn("Re-verify Gate A & SHA binding", reason)

        class FakeGH:
            def __init__(self) -> None:
                self.posts: list[tuple[str, dict]] = []

            def request(self, method: str, path: str, body: dict | None = None):
                if method == "GET" and "/pulls?" in path:
                    return [make_pr(num=777, assoc="OWNER", sha="feedbeef")]
                if method == "GET" and path.endswith("/commits/feedbeef/status"):
                    return {
                        "statuses": [{
                            "context": "CI/Swift build & test (self-hosted)",
                            "target_url": "https://github.com/openabdev/openab-computer/actions/workflows/swift-selfhosted.yml",
                            "updated_at": "2026-12-12T01:59:00Z",
                        }]
                    }
                if method == "GET" and "swift-selfhosted.yml/runs" in path:
                    return {
                        "workflow_runs": [{
                            "id": 888,
                            "display_title": "Swift self-hosted PR #777 (feedbeef)",
                        }]
                    }
                if method == "GET" and "/actions/runs/888/jobs" in path:
                    return {"jobs": gate_fail_jobs}
                if method == "POST":
                    self.posts.append((path, body or {}))
                    return {}
                raise AssertionError(f"unexpected {method} {path}")

        gh = FakeGH()
        self.assertEqual(sw.cmd_watch(gh, REPO), 0)
        self.assertEqual(len(gh.posts), 2)
        self.assertIn("/dispatches", gh.posts[0][0])

    def test_z_suffix_timestamps_and_dispatch_ts_precedence(self) -> None:
        jobs_z = [{"name": "Swift build & test (Tart)", "status": "queued", "created_at": "2026-12-12T01:54:00Z"}]
        trigger_z, _ = sw.needs_hosted_fallback(now=NOW, pr=make_pr(), repo=REPO, jobs=jobs_z)
        self.assertTrue(trigger_z)

        # Comment bumped pr.updated_at, but dispatch_ts is > 5m ago -> still triggers.
        pr_commented = make_pr(updated_at="2026-12-12T01:59:30Z")
        t_disp, _ = sw.needs_hosted_fallback(
            now=NOW,
            pr=pr_commented,
            repo=REPO,
            jobs=[],
            dispatch_ts="2026-12-12T01:54:00Z",
        )
        self.assertTrue(t_disp)

    def test_cmd_watch_isolates_post_errors_and_does_not_strand_on_dispatch_failure(self) -> None:
        class FailingFirstGH:
            def __init__(self) -> None:
                self.posts: list[tuple[str, dict]] = []

            def request(self, method: str, path: str, body: dict | None = None):
                if method == "GET" and "/pulls?" in path:
                    return [
                        make_pr(num=101, assoc="OWNER", sha="sha101"),
                        make_pr(num=102, assoc="OWNER", sha="sha102"),
                    ]
                if method == "GET" and path.endswith("/commits/sha101/status"):
                    return {"statuses": [{"context": "CI/Swift build & test (self-hosted)", "target_url": "https://github.com/openabdev/openab-computer/actions/runs/601"}]}
                if method == "GET" and path.endswith("/commits/sha102/status"):
                    return {"statuses": [{"context": "CI/Swift build & test (self-hosted)", "target_url": "https://github.com/openabdev/openab-computer/actions/runs/602"}]}
                if method == "GET" and "/actions/runs/601/jobs" in path:
                    return {"jobs": [{"name": "Swift build & test (Tart)", "status": "completed", "conclusion": "failure"}]}
                if method == "GET" and "/actions/runs/602/jobs" in path:
                    return {"jobs": [{"name": "Swift build & test (Tart)", "status": "completed", "conclusion": "failure"}]}
                if method == "POST":
                    if body and body.get("inputs", {}).get("pr_number") == "101":
                        raise RuntimeError("simulated dispatch 500")
                    self.posts.append((path, body or {}))
                    return {}
                raise AssertionError(f"unexpected {method} {path}")

        gh = FailingFirstGH()
        rc = sw.cmd_watch(gh, REPO)
        self.assertEqual(rc, 0)
        # PR #101 dispatch failed so label was NOT posted; PR #102 still dispatched and labelled.
        self.assertEqual(len(gh.posts), 2)
        self.assertEqual(
            gh.posts[0],
            (
                f"/repos/{REPO}/actions/workflows/swift-hosted-fallback.yml/dispatches",
                {"ref": "main", "inputs": {"pr_number": "102", "head_sha": "sha102"}},
            ),
        )
        self.assertEqual(gh.posts[1], (f"/repos/{REPO}/issues/102/labels", {"labels": ["ci-hosted"]}))


if __name__ == "__main__":
    unittest.main()
