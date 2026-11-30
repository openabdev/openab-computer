#!/bin/bash
# The guard check passes on the real release.yml and fails on throwaway copies that each add one
# violation (a publishing command in a candidate-reachable place, a removed guard, a wider
# permission, a new trigger). Nothing touches the real workflow.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CHECK="$ROOT/scripts/check-release-workflow-guards.sh"
SRC="$ROOT/.github/workflows/release.yml"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
rc=0

if "$CHECK" "$SRC" >/dev/null; then echo "ok: real release.yml passes"; else echo "FAIL: real release.yml rejected"; "$CHECK" "$SRC"; rc=1; fi

# mutate NAME OLD NEW: copy release.yml with the first occurrence of OLD replaced by NEW; expect FAIL.
mutate() {
  local name="$1" old="$2" new="$3"
  OLD="$old" NEW="$new" python3 - "$SRC" "$T/$name.yml" <<'PY' || { echo "FAIL: $name: mutation did not apply"; rc=1; return; }
import os, sys
s = open(sys.argv[1]).read()
old, new = os.environ["OLD"], os.environ["NEW"]
if old not in s:
    sys.exit(1)
open(sys.argv[2], "w").write(s.replace(old, new, 1))
PY
  if "$CHECK" "$T/$name.yml" >/dev/null 2>&1; then echo "FAIL: not detected: $name"; rc=1; else echo "ok: detected: $name"; fi
}

CAND_STEP='      - name: Checksums for the artifact (nothing is published)'
mutate gh-release-in-candidate "$CAND_STEP" $'      - name: Publish\n        run: gh release create v9.9.9\n\n'"$CAND_STEP"
mutate gh-api-write-in-candidate "$CAND_STEP" $'      - name: Write\n        run: gh api -X POST repos/x/y/git/refs\n\n'"$CAND_STEP"
mutate git-push-in-candidate "$CAND_STEP" $'      - name: Push\n        run: git push origin HEAD\n\n'"$CAND_STEP"
mutate git-tag-in-candidate "$CAND_STEP" $'      - name: Tag\n        run: git tag v9.9.9\n\n'"$CAND_STEP"
mutate curl-in-candidate "$CAND_STEP" $'      - name: Call\n        run: curl -X POST https://example.invalid/\n\n'"$CAND_STEP"
mutate release-action-in-candidate "$CAND_STEP" $'      - uses: softprops/action-gh-release@v2\n\n'"$CAND_STEP"
mutate attest-action-in-candidate "$CAND_STEP" $'      - uses: actions/attest-build-provenance@v4\n\n'"$CAND_STEP"
mutate gh-in-mode-job "          fail() { echo" $'          gh issue comment 1 --body x\n          fail() { echo'
mutate token-in-candidate "      IS_CANDIDATE: \${{ inputs.candidate }}
      VERSION_INPUT" "      IS_CANDIDATE: \${{ inputs.candidate }}
      GH_TOKEN: \${{ github.token }}
      VERSION_INPUT"
mutate candidate-contents-write "    needs: mode
    if: \${{ inputs.candidate == true && github.ref_type != 'tag' }}
    permissions:
      contents: read" "    needs: mode
    if: \${{ inputs.candidate == true && github.ref_type != 'tag' }}
    permissions:
      contents: write"
mutate candidate-extra-permission "    if: \${{ inputs.candidate == true && github.ref_type != 'tag' }}
    permissions:
      contents: read" "    if: \${{ inputs.candidate == true && github.ref_type != 'tag' }}
    permissions:
      contents: read
      attestations: write"
mutate candidate-may-run-on-tag "inputs.candidate == true && github.ref_type != 'tag'" "inputs.candidate == true"
mutate release-job-unguarded "    needs: smoke
    if: \${{ github.ref_type == 'tag' && startsWith(github.ref, 'refs/tags/v') && inputs.candidate != true }}
    permissions:
      contents: write
    runs-on: macos-15" "    needs: smoke
    permissions:
      contents: write
    runs-on: macos-15"
mutate linux-job-guard-loses-candidate "    needs: smoke
    if: \${{ github.ref_type == 'tag' && startsWith(github.ref, 'refs/tags/v') && inputs.candidate != true }}
    permissions:
      contents: write # upload" "    needs: smoke
    if: \${{ github.ref_type == 'tag' && startsWith(github.ref, 'refs/tags/v') }}
    permissions:
      contents: write # upload"
mutate smoke-job-unguarded "    if: \${{ github.ref_type == 'tag' && startsWith(github.ref, 'refs/tags/v') && inputs.candidate != true }}
    uses: ./.github/workflows/linux-release-smoke.yml" "    uses: ./.github/workflows/linux-release-smoke.yml"
mutate release-loses-candidate-assertion "[ \"\$IS_CANDIDATE\" != true ] || { echo \"release: a candidate run must never reach the publishing job\" >&2; exit 70; }" "true"
mutate candidate-loses-tag-assertion "[ \"\$GITHUB_REF_TYPE\" != tag ] || { echo \"candidate: a candidate is never a tag (\$GITHUB_REF)\" >&2; exit 70; }" "true"
mutate pull-request-target-trigger "  workflow_dispatch:
    # Two modes" "  pull_request_target:
  workflow_dispatch:
    # Two modes"
mutate pull-request-trigger "  push:
    tags: [\"v*\"]" "  pull_request:
  push:
    tags: [\"v*\"]"
mutate candidate-job-missing "  candidate:
    # A release candidate" "  candidatex:
    # A release candidate"

[ "$rc" = 0 ] && echo "check-release-workflow-guards: all checks passed"
exit "$rc"
