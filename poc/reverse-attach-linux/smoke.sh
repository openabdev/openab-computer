#!/usr/bin/env bash
# Smoke test: reverse-attach hands node (Rust) against mock_runtime.py.
# Runs entirely on loopback of the node. Every step is time-bounded.
set -u
cd "$(dirname "$0")"
BIN=./target/release/oab-computer
LOG=/tmp/mock-runtime.jsonl
RA_LOG=/tmp/oab-computer-smoke.log
pass=0; fail=0
ok()   { echo "PASS $1"; pass=$((pass+1)); }
bad()  { echo "FAIL $1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else bad "$1 :: $2"; fi; }

pkill -f "^\./target/release/oab-computer" 2>/dev/null; pkill -f mock_runtime.py 2>/dev/null; sleep 0.3
rm -f "$LOG" "$RA_LOG"
# Never touch the real ~/.local/state grants file from a test run.
GRANTS_DIR=$(mktemp -d)
export MCP_GRANTS_FILE="$GRANTS_DIR/grants.json"
export MCP_AUDIT_FILE="$GRANTS_DIR/audit.jsonl"

# 1000 → redial, then 4010 → stop(revoked). Third attach (if any) would be 4010 again.
PORT=18090 ADMIN=admin-secret CLOSES=1000,4010 SECRETS=pre=preminted-xyz,bare=bare-xyz,dsk=dsk-xyz LOG=$LOG \
  python3 mock_runtime.py > /tmp/mock-runtime.out 2>&1 &
MOCK=$!
# Job logs go under XDG_STATE_HOME: keep them in the scratch dir too.
mkdir -p "$GRANTS_DIR/bin" "$GRANTS_DIR/cfg"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$GRANTS_DIR/smoke.key" -out "$GRANTS_DIR/smoke.crt" -days 1 -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost,IP:100.64.0.1" >/dev/null 2>&1
cat > "$GRANTS_DIR/bin/tailscale" <<'TS'
#!/bin/sh
case "$1" in
  status)
    echo '{"Self":{"DNSName":"localhost.","TailscaleIPs":["100.64.0.1"]}}'
    ;;
  cert)
    crt=""; key=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --cert-file) crt="$2"; shift 2;;
        --key-file) key="$2"; shift 2;;
        *) shift;;
      esac
    done
    cp "$SMOKE_CRT" "$crt"
    cp "$SMOKE_KEY" "$key"
    ;;
  ip)
    echo "100.64.0.1"
    ;;
  whois)
    echo '{"UserProfile":{"LoginName":"smoke@example.com"},"Node":{"Name":"localhost.","StableID":"n1","Tags":[]}}'
    ;;
esac
TS
chmod +x "$GRANTS_DIR/bin/tailscale"
export SMOKE_CRT="$GRANTS_DIR/smoke.crt" SMOKE_KEY="$GRANTS_DIR/smoke.key"
ADDED_LO=0
if ! ip addr show dev lo 2>/dev/null | grep -q "100\.64\.0\.1"; then
  sudo -n ip addr add 100.64.0.1/32 dev lo && ADDED_LO=1
fi
wait_direct() {
  for _ in $(seq 1 40); do
    curl -fsS --cacert "$GRANTS_DIR/smoke.crt" https://100.64.0.1:18443/healthz >/dev/null 2>&1 && return 0
    sleep 0.25
  done
  return 1
}
SESSION_TOKEN=""
mint_smoke_session() {
  local resp
  resp=$(curl -fsS -m 5 --cacert "$GRANTS_DIR/smoke.crt" \
    -H "Authorization: Bearer smoke-token" \
    -X POST https://100.64.0.1:18443/auth/token)
  SESSION_TOKEN=$(printf '%s' "$resp" | python3 -c 'import sys,json;print(json.load(sys.stdin)["token"])')
}
start_smoke_ra() {
  local extra="${1:-}"
  env PATH="$GRANTS_DIR/bin:$PATH" XDG_CONFIG_HOME="$GRANTS_DIR/cfg" XDG_STATE_HOME="$GRANTS_DIR" \
    MCP_DIRECT_BIND_PORT=18443 MCP_TOKEN=smoke-token MCP_REQUIRE_USER=smoke@example.com MCP_DIRECT_AUDIT_FILE=off ${extra:+$extra} \
    $BIN >> "$RA_LOG" 2>&1 &
  RA=$!
  wait_direct && mint_smoke_session
}
start_smoke_ra "MCP_UPSTREAM=browser=http://127.0.0.1:1/mcp"
trap 'kill $MOCK $RA 2>/dev/null; [ "$ADDED_LO" = 1 ] && sudo -n ip addr del 100.64.0.1/32 dev lo 2>/dev/null || true; rm -rf "$GRANTS_DIR"' EXIT

c() { curl -s -m 5 --cacert "$GRANTS_DIR/smoke.crt" -H "Authorization: Bearer $SESSION_TOKEN" "$@"; }
check "bootstrap token rejected on data plane (/attach)" "[[ \$(curl -s -m 5 --cacert \"$GRANTS_DIR/smoke.crt\" -o /dev/null -w '%{http_code}' -H 'Authorization: Bearer smoke-token' https://100.64.0.1:18443/attach) == 401 ]]"
state_of() { python3 -c 'import sys,json;print([g["state"] for g in json.load(sys.stdin)["grants"] if g["session"]==sys.argv[1]][0])' "$1"; }
ended_of() { python3 -c 'import sys,json;print([g.get("ended","") for g in json.load(sys.stdin)["grants"] if g["session"]==sys.argv[1]][0])' "$1"; }

echo "== validation =="
r=$(c -X POST https://100.64.0.1:18443/attach -d '{"runtime":"http://x","session":"a","secret":"s"}')
check "reject non-ws runtime" "[[ '$r' == *'ws://'* ]]"
r=$(c -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:18090","session":"Bad_Session","secret":"s"}')
check "reject bad session" "[[ '$r' == *'session must match'* ]]"
r=$(c -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:18090","session":"a","secret":"s","admin_credential":"c"}')
check "reject both secret+admin" "[[ '$r' == *'exactly one'* ]]"
r=$(c -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:18090","session":"a"}')
check "reject neither secret nor admin" "[[ '$r' == *'exactly one'* ]]"
r=$(c -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:18090","session":"a","secret":"s"}')
check "reject ambiguous secret-only without computer_id or legacy_slot" "[[ '$r' == *'legacy_slot'* ]]"
r=$(c -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:18090","session":"a","secret":"s","profile":"Sandbox"}')
check "reject unknown profile (no silent widening)" "[[ '$r' == *'profile must be one of [owner, observe]'* ]]"
r=$(c -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:18090","session":"a","secret":"s","profile":"sandbox"}')
check "reject the old sandbox profile name (#45)" "[[ '$r' == *'profile must be one of [owner, observe]'* ]]"
for p in Desktop OWNER browser; do
  r=$(c -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:18090","session":"a","secret":"s","profile":"'$p'"}')
  check "reject profile $p with the shared message (#59)" "[[ '$r' == '{\"error\":\"profile must be one of [owner, observe]\"}' ]]"
done
r=$(c -o /dev/null -w '%{http_code}' -X POST https://100.64.0.1:18443/attach -H 'Content-Length: 99999999' -d '{}')
check "oversized Content-Length refused before auth" "[[ '$r' == 000 || '$r' == 4* ]]"
r=$(c -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:18090","session":"a","secret":"s","ttl_secs":0}')
check "reject ttl 0" "[[ '$r' == *'ttl_secs'* ]]"
raw=$(c -w '\n%{http_code}' -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:18090","session":"a","admin_credential":"WRONG"}')
code=$(echo "$raw" | tail -1); r=$(echo "$raw" | sed '$d')
check "mint with wrong admin → 502 mint failed 401" "[[ '$code' == 502 && '$r' == *'mint failed: mint HTTP 401'* ]]"
r=$(c -o /dev/null -w '%{http_code}' https://100.64.0.1:18443/nope)
check "404 on unknown route" "[[ '$r' == 404 ]]"

echo "== admin_credential mint path (session laptop) =="
raw=$(c -w '\n%{http_code}' -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:18090","session":"laptop","profile":"observe","ttl_secs":60,"admin_credential":"admin-secret"}')
code=$(echo "$raw" | tail -1); r=$(echo "$raw" | sed '$d')
echo "$r"
check "POST /attach → 202" "[[ '$code' == 202 ]]"
GID=$(echo "$r" | python3 -c 'import sys,json;print(json.load(sys.stdin)["id"])')
check "Connect grant shape" "echo '$r' | python3 -c 'import sys,json; g=json.load(sys.stdin); assert all(k in g for k in (\"id\",\"runtime\",\"session\",\"profile\",\"principal\",\"state\",\"expires_in_secs\"))'"
check "grant returned" "[[ -n '$GID' ]]"
check "admin_credential grant is observe" "[[ '$r' == *'\"profile\":\"observe\"'* ]]"
check "expires_in_secs≈60 forwarded" "echo '$r' | python3 -c 'import sys,json; assert 58 <= json.load(sys.stdin)[\"expires_in_secs\"] <= 60'"
check "mint saw ttl_secs=60" "grep -q '\"ev\": \"mint\", \"session\": \"laptop\", \"status\": 201, \"ttl_secs\": 60' $LOG"

# wait: attach#1 → MCP script → close 1000 → redial after 1s → attach#2 → close 4010 → stop
for i in $(seq 1 30); do grep -q '"code": 4010, "nth": 2' $LOG 2>/dev/null && break; sleep 0.5; done
st=$(c https://100.64.0.1:18443/attach)
echo "$st"
check "GET /attach wraps grants" "echo '$st' | python3 -c 'import sys,json; assert isinstance(json.load(sys.stdin)[\"grants\"], list)'"
check "GET /attach/{id}" "[[ \$(c -o /dev/null -w '%{http_code}' https://100.64.0.1:18443/attach/$GID) == 200 ]]"
check "two attaches happened (1000 redialed)" "grep -q '\"nth\": 2' $LOG"
check "state ended/revoked after 4010" "[[ \$(echo '$st' | state_of laptop) == ended && \$(echo '$st' | ended_of laptop) == revoked ]]"
code=$(c -o /dev/null -w '%{http_code}' -X DELETE https://100.64.0.1:18443/attach/$GID)
check "DELETE /attach/{id} → 204" "[[ '$code' == 204 ]]"
check "deleted grant GET → 404" "[[ \$(c -o /dev/null -w '%{http_code}' https://100.64.0.1:18443/attach/$GID) == 404 ]]"

check "close frame echoed by client (both attaches)" "[[ \$(grep -c '\"ev\": \"close_echo\"' $LOG) == 2 ]]"

echo "== MCP surface (from mock's view of attach #1) =="
py() { python3 - "$LOG" "$@" <<'EOF'
import json,sys
log=[json.loads(l) for l in open(sys.argv[1])]
rpcs=[e for e in log if e["ev"]=="rpc"]
def find(m,n=0):
    return [e for e in rpcs if e["method"]==m][n]["reply"]
def byid(i):
    return [e["reply"] for e in rpcs if e["reply"].get("id")==i][0]
q=sys.argv[2]
if q=="init":   print(find("initialize")["result"]["serverInfo"]["name"])
if q=="srvver": print(find("initialize")["result"]["serverInfo"]["version"])
if q=="sysver": print(byid(3)["result"]["structuredContent"]["agent"]["version"])
if q=="tools":  print(",".join(t["name"] for t in find("tools/list")["result"]["tools"]))
if q=="sys":    print(byid(3)["result"]["structuredContent"]["hostname"])
if q=="exec":   print(byid(4)["result"]["structuredContent"]["stdout"].strip().replace("\n"," "))
if q=="timeout":
    sc=byid(7)["result"]["structuredContent"]; print(f'{sc["exit_code"]},{sc["timed_out"] and sc["duration_ms"]<3000}')
if q=="unk":    print(byid(5)["error"]["code"], byid(5)["error"]["message"])
if q=="exec_err": print(byid(4)["error"]["code"], byid(4)["error"]["message"])
if q=="bogus":  print(find("bogus/method")["error"]["code"])
if q=="pong":   print([e for e in log if e["ev"]=="pong"][0]["ok"])
if q=="job":    print(byid(8)["result"]["structuredContent"]["job_id"])
if q=="poll2":
    a=byid(9)["result"]["structuredContent"]; b=byid(10)["result"]["structuredContent"]
    print("tick 1\n" in a["stdout"] and "tick 1\n" not in b["stdout"] and "tick" in b["stdout"]
          and b["stdout_next"] > a["stdout_next"] and b["state"]=="running")
if q=="survived": print(byid(11)["result"]["structuredContent"]["state"])
if q=="killed":
    sc=byid(13)["result"]["structuredContent"]; print(f'{sc["state"]},{sc.get("exit_code")}')
EOF
}
check "initialize → serverInfo oab-computer-rpi" "[[ \$(py init) == oab-computer-rpi ]]"
check "observe tools/list = sys_info,screenshot" "[[ \$(py tools) == sys_info,screenshot ]]"
check "sys_info hostname = $(hostname)" "[[ \$(py sys) == $(hostname) ]]"
# Release builds set OAB_RELEASE_VERSION at compile time and EXPECT_AGENT_VERSION here (#74);
# a plain build must say "-dev", never pass for a release.
if [[ -n "${EXPECT_AGENT_VERSION:-}" ]]; then
  check "sys_info agent.version = $EXPECT_AGENT_VERSION" "[[ \$(py sysver) == '$EXPECT_AGENT_VERSION' ]]"
else
  check "sys_info agent.version is a -dev build" "[[ \$(py sysver) == *-dev ]]"
fi
check "serverInfo.version = sys_info agent.version" "[[ \$(py srvver) == \$(py sysver) ]]"
# bash and exec_* are owner-only tools. An owner grant needs a wss:// runtime and the local owner
# socket, which this plain-ws mock cannot serve, so the owner tool surface is covered by the cargo tests.
check "observe grant: bash is an unknown tool" "[[ \$(py exec_err) == -32602* ]]"
check "unknown tool → -32602" "[[ \$(py unk) == -32602* ]]"
check "unknown method → -32601" "[[ \$(py bogus) == -32601 ]]"
check "ping → pong" "[[ \$(py pong) == True ]]"

echo "== pre-minted secret path + observe profile (session pre) =="
: > $LOG
r=$(c -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:18090","session":"pre","profile":"observe","ttl_secs":30,"secret":"preminted-xyz","legacy_slot":true}')
echo "$r"
check "grant reports profile observe" "[[ '$r' == *'\"profile\":\"observe\"'* && '$r' == *'\"requested_profile\":\"observe\"'* && '$r' != *'warning'* ]]"
for i in $(seq 1 20); do grep -q '"ev": "closed"' $LOG 2>/dev/null && break; sleep 0.5; done
check "no mint call for secret path" "! grep -q '\"ev\": \"mint\"' $LOG"
check "observe tools/list on the secret path = sys_info,screenshot" "[[ \$(py tools) == sys_info,screenshot ]]"
check "close frame echoed (observe attach)" "grep -q '\"ev\": \"close_echo\"' $LOG"
st=$(c https://100.64.0.1:18443/attach); echo "$st"
check "observe grant ended/revoked (CLOSES tail=4010)" "[[ \$(echo '$st' | state_of pre) == ended && \$(echo '$st' | ended_of pre) == revoked ]]"

echo "== owner over /attach is refused, nothing is persisted =="
: > $LOG
OWNER_MSG='{"error":"owner grants without a pairing code are not created over /attach; use Create owner grant… on the machine it will control"}'
for body in '"secret":"preminted-xyz"' '"admin_credential":"admin-secret"'; do
  raw=$(c -w '\n%{http_code}' -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:18090","session":"ownrefused","profile":"owner","ttl_secs":60,'"$body"'}')
  code=$(echo "$raw" | tail -1); r=$(echo "$raw" | sed '$d')
  check "owner over /attach → 403 ($body)" "[[ '$code' == 403 ]]"
  check "owner refusal carries the local-only message ($body)" "[[ '$r' == '$OWNER_MSG' ]]"
done
sleep 1
check "refused owner attach neither minted nor dialled" "! grep -q ownrefused $LOG && ! grep -q '\"ev\": \"mint\"' $LOG && ! grep -q '\"ev\": \"attach\"' $LOG"
check "refused owner attach is not listed" "! c https://100.64.0.1:18443/attach | grep -q ownrefused"
check "grants file holds no owner row" "[[ -s \"$MCP_GRANTS_FILE\" ]] && ! grep -q '\"owner\"' \"$MCP_GRANTS_FILE\""

echo "== owner grant through the local owner socket =="
OSOCK="$GRANTS_DIR/oab-computer/owner.sock"
code_no_pass=$(c --unix-socket "$OSOCK" -o /dev/null -w '%{http_code}' -X POST http://localhost/owner/grant -d '{"runtime":"wss://127.0.0.1:9","session":"ownrefuse2","secret":"owner-secret-s1","ttl_secs":120}')
check "owner socket without passphrase → 403" "[[ '$code_no_pass' == 403 ]]"
OWNER_PASS=$(XDG_STATE_HOME=$GRANTS_DIR $BIN owner init-passphrase | awk -F': ' '{print $NF}')
raw=$(c --unix-socket "$OSOCK" -w '\n%{http_code}' -X POST http://localhost/owner/grant -d '{"runtime":"wss://127.0.0.1:9","session":"ownsock","secret":"owner-secret-s1","passphrase":"'"$OWNER_PASS"'","ttl_secs":120}')
code=$(echo "$raw" | tail -1); r=$(echo "$raw" | sed '$d')
check "owner socket → 201" "[[ '$code' == 201 ]]"
OID=$(echo "$r" | python3 -c 'import sys,json;print(json.load(sys.stdin)["id"])')
check "owner socket grant is profile owner" "[[ '$r' == *'\"profile\":\"owner\"'* && -n '$OID' ]]"
check "owner grant is listed and revocable over /attach" "[[ \$(c -o /dev/null -w '%{http_code}' https://100.64.0.1:18443/attach/$OID) == 200 ]]"
check "owner secret never appears in GET /attach" "! c https://100.64.0.1:18443/attach | grep -q owner-secret-s1"
check "owner grant is not written to the grants file" "! grep -q \"$OID\" \"$MCP_GRANTS_FILE\" && ! grep -q owner-secret-s1 \"$MCP_GRANTS_FILE\""
check "DELETE /attach/{id} revokes the owner grant → 204" "[[ \$(c -o /dev/null -w '%{http_code}' -X DELETE https://100.64.0.1:18443/attach/$OID) == 204 ]]"

echo "== bare attach (no profile) → observe surface (#59) =="
: > $LOG
r=$(c -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:18090","session":"bare","ttl_secs":30,"secret":"bare-xyz","legacy_slot":true}')
echo "$r"
check "bare grant reports profile observe" "[[ '$r' == *'\"profile\":\"observe\"'* && '$r' == *'\"requested_profile\":\"observe\"'* && '$r' != *'warning'* ]]"
for i in $(seq 1 20); do grep -q '"ev": "closed"' $LOG 2>/dev/null && break; sleep 0.5; done
check "bare tools/list = sys_info,screenshot" "[[ \$(py tools) == sys_info,screenshot ]]"

echo "== desktop request → observe with a warning (#59) =="
: > $LOG
r=$(c -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:18090","session":"dsk","profile":"desktop","ttl_secs":30,"secret":"dsk-xyz","legacy_slot":true}')
echo "$r"
check "desktop grant runs as observe, never owner" "[[ '$r' == *'\"profile\":\"observe\"'* && '$r' != *'\"profile\":\"owner\"'* ]]"
check "desktop grant reports requested_profile desktop" "[[ '$r' == *'\"requested_profile\":\"desktop\"'* ]]"
check "desktop grant carries the warning" "[[ '$r' == *'\"warning\":\"The \`desktop\` profile was removed (openab-computer#59).'* ]]"
for i in $(seq 1 20); do grep -q '"ev": "closed"' $LOG 2>/dev/null && break; sleep 0.5; done
check "desktop tools/list = sys_info,screenshot" "[[ \$(py tools) == sys_info,screenshot ]]"
check "desktop bash is an unknown tool" "[[ \$(py exec_err) == -32602* ]]"
check "daemon logged the mapping" "grep -q 'profile desktop -> observe' $RA_LOG"
check "the mapping is in the audit file (#59)" "grep -q '\"source\":\"attach\"' \"$MCP_AUDIT_FILE\" && grep -q '\"session\":\"dsk\"' \"$MCP_AUDIT_FILE\""
check "audit file is mode 600" "[[ \$(stat -c %a \"$MCP_AUDIT_FILE\" 2>/dev/null || stat -f %Lp \"$MCP_AUDIT_FILE\") == 600 ]]"

echo "== wrong secret → handshake 401 → stop =="
: > $LOG
r=$(c -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:18090","session":"pre","ttl_secs":30,"secret":"WRONG","legacy_slot":true}')
sleep 1.5
st=$(c https://100.64.0.1:18443/attach)
check "401 handshake → ended/handshake_rejected_401" "[[ \$(echo '$st' | state_of pre) == ended && \$(echo '$st' | ended_of pre) == handshake_rejected_401 ]]"
check "no redial storm on 401 (exactly one attach attempt)" "[[ \$(grep -c '\"ev\": \"attach\", \"session\": \"pre\",.*\"status\": 401' $LOG) == 1 ]]"

echo "== runtime unreachable → redial with backoff until deadline =="
r=$(c -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:1","session":"dead","ttl_secs":4,"secret":"s","legacy_slot":true}')
sleep 5.5
st=$(c https://100.64.0.1:18443/attach)
check "unreachable runtime ends at deadline" "[[ \$(echo '$st' | state_of dead) == ended && \$(echo '$st' | ended_of dead) == deadline ]]"


echo "== grants survive a restart (#12) =="
kill $RA $MOCK 2>/dev/null; wait $RA $MOCK 2>/dev/null
rm -f "$MCP_GRANTS_FILE" "$LOG"
# CLOSES=1000: the mock closes after each scripted turn and the node redials, so the
# grant stays live and every (re)attach shows up as a new "attach" event.
PORT=18090 ADMIN=admin-secret CLOSES=1000 SECRETS=keep=k1 LOG=$LOG \
  python3 mock_runtime.py > /tmp/mock-runtime.out 2>&1 &
MOCK=$!
start_ra() { start_smoke_ra; }
attaches() { grep -c '"ev": "attach", "session": "keep",.*"status": 101' $LOG 2>/dev/null || echo 0; }
start_ra
r=$(c -X POST https://100.64.0.1:18443/attach -d '{"runtime":"ws://127.0.0.1:18090","session":"keep","profile":"observe","ttl_secs":120,"secret":"k1","legacy_slot":true}')
GID=$(echo "$r" | python3 -c 'import sys,json;print(json.load(sys.stdin)["id"])')
for i in $(seq 1 20); do [[ $(attaches) -ge 1 ]] && break; sleep 0.3; done
check "grants file written with mode 600" "[[ \$(stat -c %a \"$MCP_GRANTS_FILE\" 2>/dev/null || stat -f %Lp \"$MCP_GRANTS_FILE\") == 600 ]]"
check "grants file holds the grant" "grep -q \"$GID\" \"$MCP_GRANTS_FILE\""
check "secret never appears in GET /attach" "! c https://100.64.0.1:18443/attach | grep -q k1"
# An owner grant made through the owner socket lives in memory only: it must not reach the file.
c --unix-socket "$OSOCK" -o /dev/null -X POST http://localhost/owner/grant -d '{"runtime":"wss://127.0.0.1:9","session":"okeep","secret":"owner-secret-k2","passphrase":"'"$OWNER_PASS"'","ttl_secs":120}'
check "an owner grant is live before the restart" "c https://100.64.0.1:18443/attach | grep -q okeep"
check "the owner grant is not in the grants file" "! grep -q okeep \"$MCP_GRANTS_FILE\" && ! grep -q owner-secret-k2 \"$MCP_GRANTS_FILE\""
before=$(attaches)
kill -9 $RA 2>/dev/null; wait $RA 2>/dev/null
# Rewrite the row as 0.8.x stored a desktop grant (#59): profile desktop, no requested_profile.
python3 - "$MCP_GRANTS_FILE" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
for g in d["grants"]:
    g["profile"] = "desktop"
    g.pop("requested_profile", None)
json.dump(d, open(p, "w"))
PY
start_ra
for i in $(seq 1 30); do [[ $(attaches) -gt $before ]] && break; sleep 0.3; done
check "after kill -9 + restart the node redialled on its own" "[[ \$(attaches) -gt $before ]]"
check "resumed under the same grant id" "c https://100.64.0.1:18443/attach | grep -q \"$GID\""
check "the owner grant is not resumed after the restart" "! c https://100.64.0.1:18443/attach | grep -q okeep"
check "restart logged the resume" "grep -q \"grants: resuming $GID\" $RA_LOG"
g=$(c https://100.64.0.1:18443/attach/$GID)
check "a stored desktop grant resumes as observe (#59)" "[[ '$g' == *'\"profile\":\"observe\"'* && '$g' == *'\"requested_profile\":\"desktop\"'* && '$g' == *'\"warning\"'* ]]"
check "the resumed mapping is in the audit file (#59)" "grep '\"source\":\"resume\"' \"$MCP_AUDIT_FILE\" | grep -q \"$GID\""
check "the grants file now says observe + requested desktop" "python3 -c 'import json,sys;g=json.load(open(sys.argv[1]))[\"grants\"][0];sys.exit(0 if (g[\"profile\"],g[\"requested_profile\"])==(\"observe\",\"desktop\") else 1)' \"$MCP_GRANTS_FILE\""
c -o /dev/null -X DELETE https://100.64.0.1:18443/attach/$GID
check "DELETE removes it from the file" "! grep -q \"$GID\" \"$MCP_GRANTS_FILE\""
kill $RA 2>/dev/null; wait $RA 2>/dev/null
start_ra
check "a revoked grant is not resumed" "[[ \$(c https://100.64.0.1:18443/attach | python3 -c 'import sys,json;print(len(json.load(sys.stdin)[\"grants\"]))') == 0 ]]"

echo "== direct-only R2-F12 / R2-F13 process checks =="
hdr=$(curl -s -m 5 --cacert "$GRANTS_DIR/smoke.crt" -D - -o /dev/null https://100.64.0.1:18443/healthz)
check "healthz carries X-OAB-Computer: 1 (R2-F12)" "echo \"\$hdr\" | grep -qi '^x-oab-computer:[[:space:]]*1'"
rc_inuse=0
env PATH="$GRANTS_DIR/bin:$PATH" XDG_CONFIG_HOME="$GRANTS_DIR/cfg" XDG_STATE_HOME="$GRANTS_DIR/f1" \
  MCP_DIRECT_BIND_PORT=18443 MCP_TOKEN=smoke-token MCP_REQUIRE_USER=smoke@example.com MCP_DIRECT_AUDIT_FILE=off OAB_BROWSER=off \
  $BIN >/dev/null 2>&1 || rc_inuse=$?
check "AddrInUse exits 1 (R2-F13)" "[[ '$rc_inuse' == 1 ]]"
if [[ $(id -u) != 0 ]]; then
  rc_perm=0
  env PATH="$GRANTS_DIR/bin:$PATH" XDG_CONFIG_HOME="$GRANTS_DIR/cfg" XDG_STATE_HOME="$GRANTS_DIR/f1p" \
    MCP_DIRECT_BIND_PORT=1 MCP_TOKEN=smoke-token MCP_REQUIRE_USER=smoke@example.com MCP_DIRECT_AUDIT_FILE=off OAB_BROWSER=off \
    $BIN >/dev/null 2>&1 || rc_perm=$?
  check "PermissionDenied exits 64 (R2-F13)" "[[ '$rc_perm' == 64 ]]"
fi
mkdir -p "$GRANTS_DIR/bin2"
cp "$GRANTS_DIR/bin/tailscale" "$GRANTS_DIR/bin2/tailscale"
sed -i 's/100\.64\.0\.1/100.64.0.2/g' "$GRANTS_DIR/bin2/tailscale"
env PATH="$GRANTS_DIR/bin2:$PATH" XDG_CONFIG_HOME="$GRANTS_DIR/cfg" XDG_STATE_HOME="$GRANTS_DIR/f1n" \
  MCP_DIRECT_BIND_PORT=18443 MCP_TOKEN=smoke-token MCP_REQUIRE_USER=smoke@example.com MCP_DIRECT_AUDIT_FILE=off OAB_BROWSER=off \
  $BIN >"$GRANTS_DIR/ana.log" 2>&1 &
ANA_PID=$!
sleep 1.2
ana_alive=0
if kill -0 "$ANA_PID" 2>/dev/null; then ana_alive=1; kill "$ANA_PID" 2>/dev/null; wait "$ANA_PID" 2>/dev/null || true; fi
check "AddrNotAvailable stays alive and retries (R2-F13)" "[[ '$ana_alive' == 1 ]] && grep -q 'not available yet' '$GRANTS_DIR/ana.log'"

echo
echo "oab-computer stderr:"; sed 's/^/  /' $RA_LOG
echo "RESULT: $pass passed, $fail failed"
[[ $fail == 0 ]]
