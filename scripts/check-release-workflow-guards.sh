#!/bin/bash
# Fail unless a release candidate run of release.yml can publish nothing.
#
# A candidate is `workflow_dispatch` with candidate=true on a branch. This reads the workflow text
# (stdlib python, no YAML library: the file is regular, and the script fails if it cannot find what
# it expects) and checks:
#   1. every job is either `guarded` (job-level `if:` holding all three publish conditions) or
#      reachable by a candidate run; every step of a guarded job is out of reach;
#   2. in what a candidate run can reach (the unguarded jobs, and unguarded steps of them): no
#      `gh`, `git push`, `git tag`, `git remote`, `git commit`, the API host, or `curl`/`wget` POST-style
#      calls, and only `actions/checkout` and `actions/upload-artifact` as `uses:`;
#   3. the `candidate` job exists, is unguarded, has `permissions: contents: read` only, no GH_TOKEN
#      and no `github.token`; the publishing jobs (smoke, release, linux) exist and are guarded;
#   4. the workflow triggers are only `push` and `workflow_dispatch` (no pull_request_target and no
#      other trigger a fork could reach).
# Usage: check-release-workflow-guards.sh [workflow-file]
set -euo pipefail

FILE="${1:-$(cd "$(dirname "$0")/.." && pwd)/.github/workflows/release.yml}"
[ -f "$FILE" ] || { echo "check-release-workflow-guards: $FILE not found" >&2; exit 66; }
command -v python3 >/dev/null || { echo "check-release-workflow-guards: python3 is required" >&2; exit 69; }

python3 - "$FILE" <<'PY'
import re, sys

path = sys.argv[1]
lines = open(path, encoding="utf-8").read().split("\n")
errors = []

GUARD_PARTS = [
    "github.ref_type == 'tag'",
    "startsWith(github.ref, 'refs/tags/v')",
    "inputs.candidate != true",
]
PUBLISHING_JOBS = ["smoke", "release", "linux"]
ALLOWED_USES = ("actions/checkout@", "actions/upload-artifact@")
FORBIDDEN = [
    (r"(^|[^A-Za-z0-9_-])gh\s", "gh CLI"),
    (r"\bgit\s+(push|tag|remote|commit|config|am|merge|rebase)\b", "git write command"),
    (r"api\.github\.com|GITHUB_API_URL", "GitHub API host"),
    (r"\b(curl|wget)\b", "curl/wget"),
    (r"\bGH_TOKEN\b|\bGITHUB_TOKEN\b|github\.token|secrets\.GITHUB_TOKEN", "GitHub token"),
]


def is_comment(l):
    return l.lstrip().startswith("#")


# ---- triggers -------------------------------------------------------------
try:
    on_i = lines.index("on:")
except ValueError:
    sys.exit("check-release-workflow-guards: no top-level 'on:' in %s" % path)
triggers = []
for l in lines[on_i + 1:]:
    if l and not l.startswith(" "):
        break
    m = re.match(r"^  ([A-Za-z_]+):", l)
    if m:
        triggers.append(m.group(1))
if sorted(triggers) != ["push", "workflow_dispatch"]:
    errors.append("triggers must be exactly push and workflow_dispatch, found: %s" % triggers)

# ---- jobs -----------------------------------------------------------------
try:
    jobs_i = lines.index("jobs:")
except ValueError:
    sys.exit("check-release-workflow-guards: no top-level 'jobs:' in %s" % path)
body = lines[jobs_i + 1:]
jobs, cur = {}, None
for l in body:
    if l and not l.startswith(" "):
        break
    m = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", l)
    if m:
        cur = m.group(1)
        jobs[cur] = []
    elif cur is not None:
        jobs[cur].append(l)


def split_job(jl):
    """Return (header lines, [step lines])."""
    header, steps, cur_step, in_steps = [], [], None, False
    for l in jl:
        if not in_steps:
            if l == "    steps:":
                in_steps = True
            else:
                header.append(l)
            continue
        if l.startswith("      - "):
            cur_step = [l]
            steps.append(cur_step)
        elif cur_step is not None:
            cur_step.append(l)
    return header, steps


def if_line(block, indent):
    pat = re.compile(r"^" + " " * indent + r"(- )?if:\s*(.*)$")
    for l in block:
        m = pat.match(l)
        if m:
            return m.group(2)
    return None


def guarded(expr):
    return expr is not None and all(p in expr for p in GUARD_PARTS)


def scan(label, block, strip_header_if=False):
    text = [l for l in block if not is_comment(l)]
    for i, l in enumerate(text, 1):
        for pat, what in FORBIDDEN:
            # only look at run text and env, not at "name:" labels
            if re.match(r"^\s*(- )?name:", l):
                continue
            if re.search(pat, l):
                errors.append("%s: %s reachable by a candidate run: %s" % (label, what, l.strip()))
        m = re.match(r"^\s*(- )?uses:\s*(\S+)", l)
        if m and not m.group(2).startswith(ALLOWED_USES):
            errors.append("%s: action not allowed in a candidate-reachable job: %s" % (label, m.group(2)))


for want in PUBLISHING_JOBS + ["candidate", "mode"]:
    if want not in jobs:
        errors.append("job '%s' not found" % want)

for name, jl in jobs.items():
    header, steps = split_job(jl)
    job_guard = guarded(if_line(header, 4))
    if name in PUBLISHING_JOBS:
        if not job_guard:
            errors.append("job '%s' can publish and must carry the job-level guard: %s" % (name, " && ".join(GUARD_PARTS)))
        continue  # out of reach of a candidate run (also its steps)
    if job_guard:
        continue
    # reachable by a candidate run: the header, and every step not guarded itself
    scan("job '%s'" % name, header)
    for st in steps:
        if guarded(if_line(st, 8)):
            continue
        label = "job '%s' step '%s'" % (name, (re.search(r"name:\s*(.*)", "\n".join(st)) or [0, "?"])[1].strip())
        scan(label, st)

# ---- the candidate job ----------------------------------------------------
cand = jobs.get("candidate")
if cand is not None:
    header, steps = split_job(cand)
    if guarded(if_line(header, 4)):
        errors.append("job 'candidate' must not carry the publish guard (it would never run)")
    if not any(re.search(r"inputs\.candidate\s*==\s*true", l) and "if:" in l for l in header):
        errors.append("job 'candidate' must run only when inputs.candidate == true")
    if not any("github.ref_type != 'tag'" in l and "if:" in l for l in header):
        errors.append("job 'candidate' must refuse a tag ref (github.ref_type != 'tag')")
    perm = []
    for i, l in enumerate(header):
        if l == "    permissions:":
            for p in header[i + 1:]:
                if p.startswith("      ") and p.strip():
                    perm.append(p.strip())
                else:
                    break
    if perm != ["contents: read"]:
        errors.append("job 'candidate' permissions must be exactly 'contents: read', found %s" % perm)
    if not steps or "Assert" not in "\n".join(steps[0]) or "GITHUB_REF_TYPE" not in "\n".join(steps[0]):
        errors.append("job 'candidate' must start with the step that fails on a tag ref")
    if not any("actions/upload-artifact@" in l for st in steps for l in st if "uses:" in l):
        errors.append("job 'candidate' must end in actions/upload-artifact")

# ---- the publishing jobs assert against candidates ------------------------
for name in ("release", "linux"):
    if name in jobs:
        _, steps = split_job(jobs[name])
        first = "\n".join(steps[0]) if steps else ""
        if "inputs.candidate" not in "\n".join(jobs[name]) or "IS_CANDIDATE" not in first:
            errors.append("job '%s' must start with the step that fails when inputs.candidate is true" % name)

if errors:
    print("check-release-workflow-guards: FAIL (%s)" % path, file=sys.stderr)
    for e in errors:
        print("  - " + e, file=sys.stderr)
    sys.exit(1)
print("check-release-workflow-guards: ok (%d jobs; publishing jobs %s guarded; candidate job clean)" % (len(jobs), ", ".join(PUBLISHING_JOBS)))
PY
