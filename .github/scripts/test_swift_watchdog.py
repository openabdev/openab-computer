#!/usr/bin/env python3
"""Unit tests for Gate A and hosted-Swift fallback watchdog (#341, #342)."""

import datetime as dt
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import swift_watchdog as sw  # noqa: E402

REPO = "openabdev/openab-computer"
NOW = dt.datetime(2026, 12, 12, 2, 0, tzinfo=dt.timezone.utc)


def make_pr(
    *,
    state: str = "open",
    head_repo: str = REPO,
    assoc: str = "MEMBER",
    labels: list[str] | None = None,
    sha: str = "deadbeef1234",
) -> dict:
    return {
        "number": 999,
        "state": state,
        "author_association": assoc,
        "head": {"sha": sha, "repo": {"full_name": head_repo}},
        "labels": [{"name": lbl} for lbl in (labels or [])],
    }


class SwiftWatchdogTests(unittest.TestCase):
    def test_gate_a_accepts_same_repo_trusted_labelled_exact_sha(self) -> None:
        pr = make_pr(labels=["ci-selfhosted"], assoc="OWNER")
        ok, reason = sw.verify_dispatch_pr(pr, REPO, "deadbeef1234")
        self.assertTrue(ok, reason)

    def test_gate_a_rejects_fork_pr(self) -> None:
        pr = make_pr(head_repo="attacker/openab-computer", labels=["ci-selfhosted"], assoc="COLLABORATOR")
        ok, reason = sw.verify_dispatch_pr(pr, REPO, "deadbeef1234")
        self.assertFalse(ok)
        self.assertIn("fork PR rejected", reason)

    def test_gate_a_rejects_untrusted_author_association(self) -> None:
        pr = make_pr(labels=["ci-selfhosted"], assoc="CONTRIBUTOR")
        ok, reason = sw.verify_dispatch_pr(pr, REPO, "deadbeef1234")
        self.assertFalse(ok)
        self.assertIn("author_association", reason)

    def test_gate_a_rejects_missing_label(self) -> None:
        pr = make_pr(labels=[], assoc="OWNER")
        ok, reason = sw.verify_dispatch_pr(pr, REPO, "deadbeef1234")
        self.assertFalse(ok)
        self.assertIn("missing required label", reason)

    def test_gate_a_rejects_stale_sha(self) -> None:
        pr = make_pr(labels=["ci-selfhosted"], assoc="MEMBER", sha="newsha999")
        ok, reason = sw.verify_dispatch_pr(pr, REPO, "oldsha111")
        self.assertFalse(ok)
        self.assertIn("SHA mismatch", reason)

    def test_watchdog_triggers_on_cancelled_hosted_swift(self) -> None:
        pr = make_pr()
        jobs = [{"name": "Swift build & test", "status": "completed", "conclusion": "cancelled"}]
        trigger, _ = sw.needs_hosted_fallback(now=NOW, pr=pr, repo=REPO, jobs=jobs)
        self.assertTrue(trigger)

    def test_watchdog_triggers_on_queued_over_15m_and_ignores_under_15m(self) -> None:
        pr = make_pr()
        too_short = [{"name": "Swift build & test", "status": "queued", "created_at": (NOW - dt.timedelta(minutes=10)).isoformat()}]
        trigger_short, _ = sw.needs_hosted_fallback(now=NOW, pr=pr, repo=REPO, jobs=too_short)
        self.assertFalse(trigger_short)

        too_long = [{"name": "Swift build & test", "status": "queued", "created_at": (NOW - dt.timedelta(minutes=16)).isoformat()}]
        trigger_long, _ = sw.needs_hosted_fallback(now=NOW, pr=pr, repo=REPO, jobs=too_long)
        self.assertTrue(trigger_long)

    def test_watchdog_never_labels_fork_or_already_labelled_pr(self) -> None:
        jobs = [{"name": "Swift build & test", "status": "completed", "conclusion": "cancelled"}]
        fork_trigger, _ = sw.needs_hosted_fallback(now=NOW, pr=make_pr(head_repo="fork/repo"), repo=REPO, jobs=jobs)
        self.assertFalse(fork_trigger)

        labelled_trigger, _ = sw.needs_hosted_fallback(now=NOW, pr=make_pr(labels=["ci-selfhosted"]), repo=REPO, jobs=jobs)
        self.assertFalse(labelled_trigger)

        for ext_assoc in ("NONE", "FIRST_TIME_CONTRIBUTOR"):
            ext_trigger, _ = sw.needs_hosted_fallback(now=NOW, pr=make_pr(assoc=ext_assoc), repo=REPO, jobs=jobs)
            self.assertFalse(ext_trigger)

    def test_watchdog_z_suffix_queued_over_15m_f3(self) -> None:
        pr = make_pr(assoc="OWNER")
        # GitHub API returns Z-suffixed UTC timestamps; 16m before NOW (02:00Z -> 01:44:00Z).
        z_jobs = [{"name": "Swift build & test", "status": "queued", "created_at": "2026-12-12T01:44:00Z"}]
        trigger, reason = sw.needs_hosted_fallback(now=NOW, pr=pr, repo=REPO, jobs=z_jobs)
        self.assertTrue(trigger, reason)

    def test_cmd_watch_labels_and_directly_dispatches_selfhosted_f1(self) -> None:
        class FakeGH:
            def __init__(self) -> None:
                self.posts: list[tuple[str, dict]] = []

            def request(self, method: str, path: str, body: dict | None = None):
                if method == "GET" and "/pulls?" in path:
                    return [make_pr(assoc="OWNER", sha="abc1234")]
                if method == "GET" and "/actions/workflows/ci.yml/runs" in path:
                    return {"workflow_runs": [{"id": 555}]}
                if method == "GET" and "/actions/runs/555/jobs" in path:
                    return {"jobs": [{"name": "Swift build & test", "status": "completed", "conclusion": "cancelled"}]}
                if method == "POST":
                    self.posts.append((path, body or {}))
                    return {}
                raise AssertionError(f"unexpected {method} {path}")

        gh = FakeGH()
        rc = sw.cmd_watch(gh, REPO)
        self.assertEqual(rc, 0)
        self.assertEqual(len(gh.posts), 2)
        self.assertEqual(gh.posts[0][0], f"/repos/{REPO}/issues/999/labels")
        self.assertEqual(gh.posts[0][1], {"labels": ["ci-selfhosted"]})
        self.assertEqual(gh.posts[1][0], f"/repos/{REPO}/actions/workflows/swift-selfhosted.yml/dispatches")
        self.assertEqual(gh.posts[1][1], {"ref": "main", "inputs": {"pr_number": "999", "head_sha": "abc1234"}})


if __name__ == "__main__":
    unittest.main()
