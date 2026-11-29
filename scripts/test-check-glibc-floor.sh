#!/usr/bin/env bash
# Tests for scripts/check-glibc-floor.sh with a stub objdump (no ELF needed), and the pinned Debian 12
# image digest agreeing between the build script and the smoke workflow.
set -u
here=$(cd "$(dirname "$0")" && pwd)
G="$here/check-glibc-floor.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0
fail=0
ok() { echo "PASS $1"; pass=$((pass + 1)); }
bad() { echo "FAIL $1"; fail=$((fail + 1)); }
expect() { if [ "$2" -eq "$3" ]; then ok "$1"; else bad "$1 (wanted exit $2, got $3)"; fi; }

# Stub objdump: prints the file named by the last argument, or fails when it is "BROKEN".
cat >"$T/objdump" <<'STUB'
#!/bin/sh
for a; do f=$a; done
[ "$(cat "$f")" = BROKEN ] && { echo "objdump: not an ELF" >&2; exit 1; }
cat "$f"
STUB
chmod +x "$T/objdump"
export OBJDUMP="$T/objdump"

sym() { printf '0000000000000000      DF *UND*\t0000000000000000 (GLIBC_%s) %s\n' "$1" "$2"; }
run() { # name wanted-exit max symbols...
  name=$1 want=$2 max=$3
  shift 3
  : >"$T/bin"
  for v in "$@"; do sym "$v" f >>"$T/bin"; done
  if [ -n "$max" ]; then "$G" "$T/bin" "$max" >/dev/null 2>&1; else "$G" "$T/bin" >/dev/null 2>&1; fi
  expect "$name" "$want" $?
}

run "2.36 is at the default floor" 0 "" 2.17 2.36
run "2.39 fails the default floor (the arm64 0.13.0 case)" 1 "" 2.17 2.39
run "2.4 sorts below 2.36 as a number" 0 "" 2.4 2.17
run "2.100 sorts above 2.36 as a number" 1 "" 2.100 2.17
run "a patch level 2.2.5 passes" 0 "" 2.2.5
run "one symbol over fails among many" 1 "" 2.17 2.28 2.34 2.38
run "an explicit MAX is honored" 1 2.34 2.17 2.36
run "an explicit MAX passes when met" 0 2.38 2.17 2.36

: >"$T/bin"
"$G" "$T/bin" >/dev/null 2>&1; expect "no GLIBC symbols (static) passes" 0 $?
echo BROKEN >"$T/bin"
"$G" "$T/bin" >/dev/null 2>&1; expect "objdump failure fails the gate" 2 $?
"$G" >/dev/null 2>&1; expect "no argument is a usage error" 64 $?
"$G" "$T/bin" abc >/dev/null 2>&1; expect "a non-version MAX is a usage error" 64 $?

# The image digest lives in two places; they must not drift.
a=$(grep -o 'sha256:[0-9a-f]\{64\}' "$here/build-linux-debian12.sh" | head -n 1)
b=$(grep -o 'DEBIAN12_IMAGE: debian@sha256:[0-9a-f]\{64\}' "$here/../.github/workflows/linux-release-smoke.yml" | grep -o 'sha256:.*' | head -n 1)
if [ -n "$a" ] && [ "$a" = "$b" ]; then ok "build script and smoke workflow pin the same Debian 12 digest"; else bad "digest drift: script=$a workflow=$b"; fi

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
