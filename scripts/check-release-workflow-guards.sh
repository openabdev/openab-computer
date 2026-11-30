#!/bin/bash
# Fail unless a release candidate run of release.yml can publish nothing.
#
# A candidate is `workflow_dispatch` with candidate=true on main. This parses the workflow with a real
# YAML parser (PyYAML; comments and formatting cannot fool it) and compares the guard expressions
# exactly, not as substrings. It checks:
#   1. triggers are exactly `push` (tags v* only, no branch or path filter) and `workflow_dispatch`;
#      the default token is `contents: read`; the jobs are exactly mode, smoke, release, linux, candidate;
#   2. smoke, release and linux carry the job-level guard verbatim, smoke needs `mode`, release and linux
#      need `smoke`, every `gh` step and the attestation step in them carries the same guard, and
#      release and linux start with the step that fails when inputs.candidate is true;
#   3. the candidate job: its `if:` is exactly the candidate condition, it needs `mode`, its
#      permissions are exactly `contents: read`, no secret at job level (only step-level env), a first
#      step that fails on a tag or a ref other than main, and it ends in actions/upload-artifact;
#   4. what a candidate run reaches (the `mode` and `candidate` jobs, and the repo scripts they call,
#      followed transitively): no `gh`, `git push|tag|remote|commit|...`, API host, `curl`/`wget`, no
#      GitHub token, and only `actions/checkout` and `actions/upload-artifact` as `uses:`;
#   5. the signing steps shared by `release` and `candidate` have the same script (drift check).
# Usage: check-release-workflow-guards.sh [workflow-file]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FILE="${1:-$ROOT/.github/workflows/release.yml}"
[ -f "$FILE" ] || { echo "check-release-workflow-guards: $FILE not found" >&2; exit 66; }
command -v python3 >/dev/null || { echo "check-release-workflow-guards: python3 is required" >&2; exit 69; }
python3 -c 'import yaml' 2>/dev/null || { echo "check-release-workflow-guards: PyYAML is required (apt install python3-yaml)" >&2; exit 69; }

python3 - "$FILE" "$ROOT" <<'PY'
import os, re, sys
import yaml

path, root = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as f:
    doc = yaml.safe_load(f)
errors = []

PUBLISH_IF = "github.ref_type == 'tag' && startsWith(github.ref, 'refs/tags/v') && inputs.candidate != true"
CANDIDATE_IF = "inputs.candidate == true && github.ref == 'refs/heads/main' && github.ref_type != 'tag'"
ASSERT_RUN = '[ "$IS_CANDIDATE" != true ] || { echo "release: a candidate run must never reach the publishing job" >&2; exit 70; }'
JOBS = {"mode", "smoke", "release", "linux", "candidate"}
PUBLISHING = ("smoke", "release", "linux")
ALLOWED_USES = ("actions/checkout@", "actions/upload-artifact@")
CANDIDATE_JOB_ENV = {"EXPECTED_TEAM_ID", "IS_CANDIDATE", "VERSION_INPUT"}
# Steps that must be the same script in `release` and `candidate`.
SHARED_STEPS = [
    "Test",
    "Playwright pins match upstream",
    "Build universal release binary",
    "Import Developer ID certificates",
    "Sign and notarize app",
    "Build, sign, and notarize installer pkg",
    "Clean signing material",
]
FORBIDDEN = [
    (r"(^|[^A-Za-z0-9_./-])gh(\s|$)", "gh CLI"),
    (r"\bgit\s+(push|tag|remote|commit|config|am|merge|rebase|apply)\b", "git write command"),
    (r"api\.github\.com|GITHUB_API_URL|uploads\.github\.com", "GitHub API host"),
    (r"\b(curl|wget)\b", "curl/wget"),
    (r"\bGH_TOKEN\b|\bGITHUB_TOKEN\b|github\.token", "GitHub token"),
]


def norm_expr(v):
    if not isinstance(v, str):
        return None
    v = v.strip()
    m = re.fullmatch(r"\$\{\{(.*)\}\}", v, re.S)
    if m:
        v = m.group(1)
    return re.sub(r"\s+", " ", v).strip()


def strings(node, skip_name=True):
    """Every string in a job/step structure, except `name:` labels."""
    if isinstance(node, dict):
        for k, v in node.items():
            if skip_name and k == "name":
                continue
            yield from strings(v, skip_name)
    elif isinstance(node, list):
        for v in node:
            yield from strings(v, skip_name)
    elif isinstance(node, str):
        yield node


def code(text):
    """Script text without full-line comments (a trailing comment stays, so it is still scanned)."""
    return "\n".join(l for l in text.split("\n") if not l.lstrip().startswith("#"))


def scan_text(label, text, loopback_ok=False):
    for pat, what in FORBIDDEN:
        for line in code(text).split("\n"):
            if re.search(pat, line):
                # a repo script may probe its own service (curl http://127.0.0.1/healthz); the
                # workflow text itself may not use curl at all
                if loopback_ok and what == "curl/wget" and re.search(r"127\.0\.0\.1|localhost", line):
                    continue
                errors.append("%s: %s reachable by a candidate run: %s" % (label, what, line.strip()))


def needs_of(job):
    n = job.get("needs", [])
    return [n] if isinstance(n, str) else list(n)


def closure(jobs, name, seen=None):
    seen = set() if seen is None else seen
    for n in needs_of(jobs.get(name, {})):
        if n not in seen:
            seen.add(n)
            closure(jobs, n, seen)
    return seen


def step_name(st):
    return st.get("name") or st.get("uses") or "?"


def norm_script(run, release_side):
    t = code(run).replace("\\\n", " ")
    if release_side:
        t = t.replace("oab-computer-$VERSION-universal", "$STEM")
    t = t.replace('"', "")
    return re.sub(r"\s+", " ", t).strip()


# ---- triggers, default permissions, job set -------------------------------
on = doc.get("on", doc.get(True))
if not isinstance(on, dict) or sorted(on) != ["push", "workflow_dispatch"]:
    errors.append("triggers must be exactly push and workflow_dispatch, found: %s" % (sorted(on) if isinstance(on, dict) else on))
else:
    if on["push"] != {"tags": ["v*"]}:
        errors.append("push must be {tags: ['v*']} with no branch or path filter, found: %s" % on["push"])
if doc.get("permissions") != {"contents": "read"}:
    errors.append("top-level permissions must be exactly contents: read, found: %s" % doc.get("permissions"))

jobs = doc.get("jobs") or {}
if set(jobs) != JOBS:
    errors.append("jobs must be exactly %s, found %s" % (sorted(JOBS), sorted(jobs)))

# ---- publishing jobs ------------------------------------------------------
for name in PUBLISHING:
    job = jobs.get(name)
    if job is None:
        continue
    if norm_expr(job.get("if")) != PUBLISH_IF:
        errors.append("job '%s' can publish; its if: must be exactly: %s (found: %s)" % (name, PUBLISH_IF, job.get("if")))
    if name == "smoke":
        if "mode" not in needs_of(job):
            errors.append("job 'smoke' must need 'mode' (a run that failed the mode check must publish nothing)")
    else:
        if "smoke" not in needs_of(job):
            errors.append("job '%s' must need 'smoke'" % name)
        if "mode" not in closure(jobs, name):
            errors.append("job '%s' must depend on 'mode', directly or through smoke" % name)
    if name in ("release", "linux"):
        steps = job.get("steps") or []
        if not steps or steps[0].get("run", "").strip() != ASSERT_RUN:
            errors.append("job '%s' must start with the step that fails when inputs.candidate is true" % name)
        if (job.get("env") or {}).get("IS_CANDIDATE") != "${{ inputs.candidate }}":
            errors.append("job '%s' env IS_CANDIDATE must be ${{ inputs.candidate }}" % name)
        for st in steps:
            publishes = bool(re.search(FORBIDDEN[0][0], code(st.get("run", "")), re.M)) or str(st.get("uses", "")).startswith("actions/attest")
            if publishes and norm_expr(st.get("if")) != PUBLISH_IF:
                errors.append("job '%s' step '%s' publishes and must carry the guard: %s" % (name, step_name(st), PUBLISH_IF))

# ---- the candidate job ----------------------------------------------------
cand = jobs.get("candidate")
if cand is not None:
    if norm_expr(cand.get("if")) != CANDIDATE_IF:
        errors.append("job 'candidate' if: must be exactly: %s (found: %s)" % (CANDIDATE_IF, cand.get("if")))
    if needs_of(cand) != ["mode"]:
        errors.append("job 'candidate' must need exactly 'mode', found %s" % needs_of(cand))
    if cand.get("permissions") != {"contents": "read"}:
        errors.append("job 'candidate' permissions must be exactly {contents: read}, found %s" % cand.get("permissions"))
    if cand.get("environment") != "release":
        errors.append("job 'candidate' must use environment: release (reviewer approval)")
    extra = set(cand.get("env") or {}) - CANDIDATE_JOB_ENV
    if extra:
        errors.append("job 'candidate' env may hold no secret or token at job level; unexpected: %s" % sorted(extra))
    steps = cand.get("steps") or []
    first = steps[0].get("run", "") if steps else ""
    for need in ('"$GITHUB_REF_TYPE" != tag', '"$GITHUB_REF" = refs/heads/main', "exit 70", '"$IS_CANDIDATE" = true'):
        if need not in code(first):
            errors.append("job 'candidate' must start with the assertion step; missing: %s" % need)
    ups = [s for s in steps if str(s.get("uses", "")).startswith("actions/upload-artifact@")]
    if not ups:
        errors.append("job 'candidate' must end in actions/upload-artifact")
    elif str((ups[-1].get("with") or {}).get("retention-days")) != "3":
        errors.append("the candidate artifact must be kept 3 days (retention-days: 3)")
    if steps and steps[-1].get("name") != "Clean signing material":
        errors.append("the last step of job 'candidate' must be 'Clean signing material'")

# ---- what a candidate run reaches -----------------------------------------
mode = jobs.get("mode")
if mode is not None:
    if "refs/heads/main" not in str((mode.get("steps") or [{}])[0].get("run", "")):
        errors.append("job 'mode' must refuse a candidate that is not on refs/heads/main")
    if mode.get("permissions") != {}:
        errors.append("job 'mode' must have permissions: {}")

scripts_seen = set()


def scan_script(rel, why):
    if rel in scripts_seen:
        return
    scripts_seen.add(rel)
    full = os.path.join(root, rel)
    if not os.path.isfile(full):
        return
    text = open(full, encoding="utf-8", errors="replace").read()
    scan_text("script %s (called by %s)" % (rel, why), text, loopback_ok=True)
    for m in re.finditer(r"scripts/[A-Za-z0-9_.-]+", text):
        scan_script(m.group(0), rel)


for name in ("mode", "candidate"):
    job = jobs.get(name)
    if job is None:
        continue
    if "uses" in job:
        errors.append("job '%s' must not call a reusable workflow" % name)
    for k, v in (job.get("env") or {}).items():
        scan_text("job '%s' env %s" % (name, k), str(v))
    for st in job.get("steps") or []:
        label = "job '%s' step '%s'" % (name, step_name(st))
        u = st.get("uses")
        if u is not None and not str(u).startswith(ALLOWED_USES):
            errors.append("%s: action not allowed in a candidate-reachable job: %s" % (label, u))
        for s in strings({k: v for k, v in st.items() if k != "uses"}):
            scan_text(label, s)
        for m in re.finditer(r"scripts/[A-Za-z0-9_.-]+", st.get("run", "")):
            scan_script(m.group(0), label)

# ---- the signing steps are the same script in release and candidate -------
def named(job, n):
    return [s for s in (job or {}).get("steps") or [] if s.get("name") == n]


for n in SHARED_STEPS:
    a, b = named(jobs.get("release"), n), named(cand, n)
    if len(a) != 1 or len(b) != 1:
        errors.append("step '%s' must exist exactly once in release and in candidate" % n)
        continue
    if norm_script(a[0].get("run", ""), True) != norm_script(b[0].get("run", ""), False):
        errors.append("step '%s' differs between release and candidate; a candidate must test what a release ships" % n)
    if a[0].get("shell") != b[0].get("shell"):
        errors.append("step '%s' has a different shell in release and candidate" % n)

if errors:
    print("check-release-workflow-guards: FAIL (%s)" % path, file=sys.stderr)
    for e in errors:
        print("  - " + e, file=sys.stderr)
    sys.exit(1)
print("check-release-workflow-guards: ok (jobs %s; smoke/release/linux guarded and behind mode; candidate clean; %d scripts scanned; %d signing steps identical)"
      % (", ".join(sorted(jobs)), len(scripts_seen), len(SHARED_STEPS)))
PY
