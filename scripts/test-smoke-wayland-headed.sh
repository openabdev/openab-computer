#!/usr/bin/env bash
# Regression tests for assert_no_seat_xwayland in scripts/smoke-wayland-headed.sh.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/smoke-wayland-headed.sh
source "$SCRIPT_DIR/smoke-wayland-headed.sh"

SLEEP_BIN="$(command -v sleep)"
TMP_TEST=$(mktemp -d "${TMPDIR:-/tmp}/oab-smoke-test.XXXXXX")
PIDS=()

cleanup_test() {
  set +e
  for pid in "${PIDS[@]:-}"; do
    kill -TERM "$pid" >/dev/null 2>&1 || true
    wait "$pid" >/dev/null 2>&1 || true
  done
  rm -rf "$TMP_TEST"
}
trap cleanup_test EXIT

XW_BIN="$TMP_TEST/Xwayland"
ln -s "$SLEEP_BIN" "$XW_BIN"
SEAT_RT="$TMP_TEST/seat-rt"
OTHER_RT="$TMP_TEST/other-rt"
mkdir -p "$SEAT_RT" "$OTHER_RT"

# Case 1: Unrelated Xwayland (different parent, different XDG_RUNTIME_DIR) -> must pass
env -i PATH="/usr/bin:/bin" XDG_RUNTIME_DIR="$OTHER_RT" WAYLAND_DISPLAY="wayland-99" \
  "$XW_BIN" 30 >/dev/null 2>&1 &
PID1=$!
PIDS+=("$PID1")
assert_no_seat_xwayland 9999999 "$SEAT_RT" >/dev/null

# Case 2: Cross-seat collision (same WAYLAND_DISPLAY=wayland-1, different XDG_RUNTIME_DIR & parent) -> must pass
env -i PATH="/usr/bin:/bin" XDG_RUNTIME_DIR="$OTHER_RT" WAYLAND_DISPLAY="wayland-1" \
  "$XW_BIN" 30 >/dev/null 2>&1 &
PID2=$!
PIDS+=("$PID2")
assert_no_seat_xwayland 9999999 "$SEAT_RT" >/dev/null

# Case 3: Xwayland sharing seat XDG_RUNTIME_DIR -> must fail
env -i PATH="/usr/bin:/bin" XDG_RUNTIME_DIR="$SEAT_RT" WAYLAND_DISPLAY="wayland-1" \
  "$XW_BIN" 30 >/dev/null 2>&1 &
PID3=$!
PIDS+=("$PID3")
if out=$(assert_no_seat_xwayland 9999999 "$SEAT_RT" 2>&1); then
  echo "FAIL case 3: expected failure for matching XDG_RUNTIME_DIR, got pass" >&2
  exit 1
fi
case "$out" in
  *"XDG_RUNTIME_DIR=$SEAT_RT"*) ;;
  *) echo "FAIL case 3: unexpected stderr: $out" >&2; exit 1 ;;
esac
kill -TERM "$PID3" >/dev/null 2>&1 || true
wait "$PID3" >/dev/null 2>&1 || true

# Case 4: Xwayland descendant of sway_pid (current shell $$) -> must fail
env -i PATH="/usr/bin:/bin" XDG_RUNTIME_DIR="$OTHER_RT" \
  "$XW_BIN" 30 >/dev/null 2>&1 &
PID4=$!
PIDS+=("$PID4")
if out=$(assert_no_seat_xwayland "$$" "$SEAT_RT" 2>&1); then
  echo "FAIL case 4: expected failure for descendant_of_sway=$$, got pass" >&2
  exit 1
fi
case "$out" in
  *"descendant_of_sway=$$"*) ;;
  *) echo "FAIL case 4: unexpected stderr: $out" >&2; exit 1 ;;
esac
kill -TERM "$PID4" >/dev/null 2>&1 || true
wait "$PID4" >/dev/null 2>&1 || true

echo "test-smoke-wayland-headed: PASS (4/4 cases, including cross-seat WAYLAND_DISPLAY collision)"
