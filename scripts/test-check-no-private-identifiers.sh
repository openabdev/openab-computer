#!/bin/bash
# The private-identifier check passes on this repo and fails on a temp copy with a forbidden pattern.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
rc=0
"$ROOT/scripts/check-no-private-identifiers.sh" "$ROOT" || { echo "FAIL: repo has private identifiers"; rc=1; }
mkdir -p "$T/scripts"
cp "$ROOT/scripts/check-no-private-identifiers.sh" "$ROOT/scripts/private-identifiers.allow" "$T/scripts/"
# Each sample is built from pieces so this file itself holds no forbidden literal.
declare -a SAMPLES=(
  "see host mac""mini for details"
  "wss://box.tail""b836bb.ts.net/x"
  "wss://box.tailabc123.ts.net/x"
  "connect to 100.74.""35.49 now"
  "lan 192.168.""0.25"
  "contact pahud""net@gmail.com"
  "key tskey-auth-""abcdef123456"
)
for s in "${SAMPLES[@]}"; do
  rm -rf "$T/repo"; mkdir -p "$T/repo/scripts" "$T/repo/docs"
  cp "$T/scripts/"* "$T/repo/scripts/"
  printf '%s\n' "$s" >"$T/repo/docs/x.md"
  if NO_GIT=1 "$T/repo/scripts/check-no-private-identifiers.sh" "$T/repo" >/dev/null 2>&1; then
    echo "FAIL: not detected: $s"; rc=1
  else echo "ok: detected: ${s%% *}..."; fi
done
# One line with many matches: grep -o fans out past the pipe buffer, which once made an early-exiting
# grep -q SIGPIPE the filter chain under pipefail and drop the hit (#197). Must still be detected.
rm -rf "$T/repo"; mkdir -p "$T/repo/scripts" "$T/repo/docs"; cp "$T/scripts/"* "$T/repo/scripts/"
ip="192.168.""0.25"; line=""; for _ in $(seq 10000); do line+="$ip "; done
printf '%s\n' "$line" >"$T/repo/docs/x.md"
if NO_GIT=1 "$T/repo/scripts/check-no-private-identifiers.sh" "$T/repo" >/dev/null 2>&1; then
  echo "FAIL: not detected: 10000 matches on one line"; rc=1
else echo "ok: detected: 10000 matches on one line"; fi
rm -rf "$T/repo"; mkdir -p "$T/repo/scripts" "$T/repo/docs"; cp "$T/scripts/"* "$T/repo/scripts/"
printf '%s\n' "wss://<host>.<tailnet>.ts.net 100.64.0.1 192.0.2.5 you@example.com" >"$T/repo/docs/x.md"
if NO_GIT=1 "$T/repo/scripts/check-no-private-identifiers.sh" "$T/repo" >/dev/null 2>&1; then echo "ok: placeholders pass"; else echo "FAIL: placeholders flagged"; rc=1; fi
rm -rf "$T/repo"; mkdir -p "$T/repo/scripts" "$T/repo/docs"; cp "$T/scripts/"* "$T/repo/scripts/"
top="100.""127.255.255"; below="100.""127.255.254"
printf 'ip docs/x.md %s  # test: one approved literal\n' "$top" >"$T/repo/scripts/private-identifiers.allow"
printf '%s\n' "approved $top" >"$T/repo/docs/x.md"
if NO_GIT=1 "$T/repo/scripts/check-no-private-identifiers.sh" "$T/repo" >/dev/null 2>&1; then echo "ok: approved literal passes"; else echo "FAIL: approved literal flagged"; rc=1; fi
printf '%s\n' "other $below and $top" >"$T/repo/docs/x.md"
if NO_GIT=1 "$T/repo/scripts/check-no-private-identifiers.sh" "$T/repo" >/dev/null 2>&1; then echo "FAIL: unapproved literal in an exempt file not detected"; rc=1; else echo "ok: unapproved literal in an exempt file detected"; fi
[ "$rc" = 0 ] && echo "check-no-private-identifiers: all checks passed"
exit "$rc"
