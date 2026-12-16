#!/bin/bash
# Smoke test for oab-computer in direct-bind-only mode (#288).
# Usage: scripts/smoke.sh [path-to-binary] [direct-bind-url] [token]
# If direct-bind-url is omitted, verifies CLI flag validation and that a
# no-tailnet launch starts with zero loopback TCP listeners.
set -u
B="${1:-.build/release/oab-computer}"
URL="${2:-}"
TOKEN="${3:-}"
LOG="$(mktemp)"

# macOS has no coreutils `timeout`; bound with perl alarm.
t() { local secs="$1"; shift; perl -e 'alarm shift; exec @ARGV' "$secs" "$@"; }

expect_exit64() {
  t 5 "$@"
  local rc=$?
  echo "exit=$rc"
  [ "$rc" -eq 64 ] || { echo "FAIL: expected exit 64, got $rc for: $*" >&2; exit 1; }
}

echo "--- no auth flags (expect refusal, exit 64) ---"
expect_exit64 "$B" --direct-bind-port 18443

echo "--- retired loopback flags (expect refusal, exit 64) ---"
expect_exit64 "$B" --port 8795 --token smoke-tok
expect_exit64 "$B" --insecure-local

if [ -z "$URL" ]; then
  echo "--- no-tailnet start (expect zero TCP listeners) ---"
  TOK="$(mktemp)"
  printf 'smoke-test-token\n' > "$TOK"
  "$B" --direct-bind-port 18443 --token-file "$TOK" --no-attach --no-grant-persistence >"$LOG" 2>&1 &
  PID=$!
  trap 'kill $PID 2>/dev/null; rm -f "$LOG" "$TOK"' EXIT
  for _ in 1 2 3 4 5 6 7 8 9 10; do grep -q 'starting in tailnet direct-bind mode' "$LOG" && break; sleep 0.2; done
  if /usr/sbin/lsof -nP -iTCP -sTCP:LISTEN -a -p "$PID" 2>/dev/null | grep -q '127\.0\.0\.1'; then
    echo "FAIL: unexpected 127.0.0.1 listener" >&2
    exit 1
  fi
  echo "ok: no 127.0.0.1 listener"
  exit 0
fi

SESSION_TOKEN=""
if [ -n "$TOKEN" ]; then
  BASE_URL="${URL%/mcp}"
  MINT_RESP="$(curl -fsS -m 10 -X POST "$BASE_URL/auth/token" -H "Authorization: Bearer $TOKEN")" || {
    echo "FAIL: POST $BASE_URL/auth/token failed" >&2
    exit 1
  }
  SESSION_TOKEN="$(printf '%s' "$MINT_RESP" | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')"
fi

post() { # post <json> [extra curl args...]
  local body="$1"; shift
  curl -s -m 10 -X POST "$URL" -H 'Content-Type: application/json' -H 'Accept: application/json' \
    ${SESSION_TOKEN:+-H "Authorization: Bearer $SESSION_TOKEN"} "$@" -d "$body"
}
field() { python3 -c 'import json,sys; r=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }

echo "--- initialize ($URL) ---"
HDR="$(mktemp)"
post '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"0"}}}' -D "$HDR" | head -c 300; echo
SID=$(grep -i '^mcp-session-id:' "$HDR" | awk '{print $2}' | tr -d '\r'); rm -f "$HDR"
echo "sid=$SID"
S=(-H "Mcp-Session-Id: $SID")

echo "--- tools/list ---"
post '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' "${S[@]}" | grep -oE '"name":"[a-z_]+"' | tr '\n' ' '; echo

echo "--- sys_info ---"
post '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"sys_info","arguments":{}}}' "${S[@]}" | field 'r["result"]["content"][0]["text"]'
