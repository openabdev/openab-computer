#!/usr/bin/env python3
"""Gate A verifier and hosted-Swift fallback watchdog (issues #341, #342)."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import sys
import urllib.request
from typing import Any

ALLOWED_ASSOCIATIONS = {"OWNER", "MEMBER", "COLLABORATOR"}
FALLBACK_LABEL = "ci-selfhosted"
HOSTED_SWIFT_JOB_NAME = "Swift build & test"
QUEUE_FALLBACK_SECS = 15 * 60


def parse_iso(ts: str) -> dt.datetime:
    if ts.endswith("Z"):
        ts = ts[:-1] + "+00:00"
    return dt.datetime.fromisoformat(ts).astimezone(dt.timezone.utc)


def gate_a_eligible(pr: dict[str, Any], repo: str) -> tuple[bool, str]:
    """Authoritative Gate A check (shared by watchdog and gate job; dispatcher bash is fail-fast pre-filter).
    Return (eligible, reason) enforcing Gate A: same-repo branch + trusted author."""
    if pr.get("state") != "open":
        return False, f"PR state is {pr.get('state')!r}, not 'open'"
    head_repo = ((pr.get("head") or {}).get("repo") or {}).get("full_name")
    if head_repo != repo:
        return False, f"fork PR rejected ({head_repo!r} != {repo!r})"
    assoc = pr.get("author_association")
    if assoc not in ALLOWED_ASSOCIATIONS:
        return False, f"author_association {assoc!r} not in {sorted(ALLOWED_ASSOCIATIONS)}"
    return True, "ok"


def verify_dispatch_pr(pr: dict[str, Any], repo: str, expected_sha: str) -> tuple[bool, str]:
    """Re-verify Gate A, ci-selfhosted label, and exact head SHA binding."""
    ok, reason = gate_a_eligible(pr, repo)
    if not ok:
        return False, reason
    labels = {lbl.get("name") for lbl in pr.get("labels") or []}
    if FALLBACK_LABEL not in labels:
        return False, f"missing required label {FALLBACK_LABEL!r}"
    actual_sha = (pr.get("head") or {}).get("sha")
    if actual_sha != expected_sha:
        return False, f"head SHA mismatch ({actual_sha!r} != {expected_sha!r})"
    return True, "ok"


def needs_hosted_fallback(
    *,
    now: dt.datetime,
    pr: dict[str, Any],
    repo: str,
    jobs: list[dict[str, Any]],
) -> tuple[bool, str]:
    """Decide whether an open PR's hosted Swift job stalled (>15m queued) or was cancelled."""
    labels = {lbl.get("name") for lbl in pr.get("labels") or []}
    if FALLBACK_LABEL in labels:
        return False, "already labelled ci-selfhosted"
    ok, reason = gate_a_eligible(pr, repo)
    if not ok:
        return False, reason
    swift_jobs = [j for j in jobs if j.get("name") == HOSTED_SWIFT_JOB_NAME]
    if not swift_jobs:
        return False, "no hosted Swift job found"
    job = swift_jobs[0]
    status = job.get("status")
    conclusion = job.get("conclusion")
    if status == "completed" and conclusion == "cancelled":
        return True, "hosted Swift job was cancelled"
    if status == "queued" and job.get("created_at"):
        age_secs = (now - parse_iso(job["created_at"])).total_seconds()
        if age_secs > QUEUE_FALLBACK_SECS:
            return True, f"hosted Swift job queued for {int(age_secs)}s (> {QUEUE_FALLBACK_SECS}s)"
        return False, f"hosted Swift job queued for {int(age_secs)}s (<= {QUEUE_FALLBACK_SECS}s)"
    return False, f"hosted Swift job status={status!r} conclusion={conclusion!r}"


class GitHubClient:
    def __init__(self, token: str) -> None:
        self.token = token

    def request(self, method: str, path: str, body: dict[str, Any] | None = None) -> Any:
        url = f"https://api.github.com{path}"
        data = json.dumps(body).encode() if body is not None else None
        headers = {
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {self.token}",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "openab-computer-swift-watchdog/1.0",
        }
        if data is not None:
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        with urllib.request.urlopen(req, timeout=20) as resp:
            raw = resp.read().decode()
            return json.loads(raw) if raw else None


def cmd_verify_dispatch(gh: GitHubClient, repo: str, pr_number: int, head_sha: str) -> int:
    pr = gh.request("GET", f"/repos/{repo}/pulls/{pr_number}")
    ok, reason = verify_dispatch_pr(pr, repo, head_sha)
    if not ok:
        print(f"::error::Self-hosted dispatch gate refused PR #{pr_number}: {reason}", file=sys.stderr)
        return 1
    print(f"Gate A verified for PR #{pr_number} at {head_sha}")
    return 0


def cmd_watch(gh: GitHubClient, repo: str) -> int:
    now = dt.datetime.now(dt.timezone.utc)
    prs = gh.request("GET", f"/repos/{repo}/pulls?state=open&per_page=30")
    for pr in prs:
        num = pr["number"]
        sha = (pr.get("head") or {}).get("sha")
        if not sha:
            continue
        runs = gh.request(
            "GET",
            f"/repos/{repo}/actions/workflows/ci.yml/runs?head_sha={sha}&event=pull_request&per_page=5",
        ).get("workflow_runs", [])
        if not runs:
            continue
        run_id = runs[0]["id"]
        jobs = gh.request("GET", f"/repos/{repo}/actions/runs/{run_id}/jobs?per_page=50").get("jobs", [])
        trigger, reason = needs_hosted_fallback(now=now, pr=pr, repo=repo, jobs=jobs)
        print(f"PR #{num} ({sha[:7]}): fallback={trigger} ({reason})")
        if trigger:
            gh.request("POST", f"/repos/{repo}/issues/{num}/labels", {"labels": [FALLBACK_LABEL]})
            # GITHUB_TOKEN label events do not cascade to pull_request_target(labeled); dispatch directly (F1).
            gh.request(
                "POST",
                f"/repos/{repo}/actions/workflows/swift-selfhosted.yml/dispatches",
                {"ref": "main", "inputs": {"pr_number": str(num), "head_sha": sha}},
            )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)
    p_verify = sub.add_parser("verify-dispatch")
    p_verify.add_argument("--repo", required=True)
    p_verify.add_argument("--pr", type=int, required=True)
    p_verify.add_argument("--sha", required=True)
    p_watch = sub.add_parser("watch")
    p_watch.add_argument("--repo", required=True)
    args = parser.parse_args()

    token = os.environ["GH_TOKEN"]
    gh = GitHubClient(token)
    if args.cmd == "verify-dispatch":
        return cmd_verify_dispatch(gh, args.repo, args.pr, args.sha)
    return cmd_watch(gh, args.repo)


if __name__ == "__main__":
    sys.exit(main())
