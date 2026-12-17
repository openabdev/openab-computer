#!/usr/bin/env bash
# Headed Chromium smoke on a headless Wayland/sway seat (no Xwayland, no DISPLAY).
#
# Usage:
#   smoke-wayland-headed.sh --bin BIN --harness TESTBIN
#
# Coverage distinction (#239):
#   - managed-shaped MCP: direct MCP launch with pw-config.json (covered manually in PR #237).
#   - full managed transient-unit: systemd-run --user + Supervisor + Systemd containment + AppArmor
#     profile + production pw-config.json (--ozone-platform=wayland) + navigate/snapshot + kill -9.
#   - browser signin: live `oab-computer browser signin --url ...` in a PTY (sigstop::Supervised
#     transient unit), navigating to a local HTTP page, flushing cookies via browser_close on Enter.

set -euo pipefail

# Verify no Xwayland process is attached to this sway seat (by sway ancestor PID or seat XDG_RUNTIME_DIR).
# Intentionally does NOT match standalone WAYLAND_DISPLAY, which can collide across independent seats (e.g. wayland-1).
assert_no_seat_xwayland() {
  local sway_pid="$1"
  local sway_rt="$2"
  python3 - "$sway_pid" "$sway_rt" <<'PY'
import glob, os, sys

sway_pid = int(sys.argv[1])
sway_rt = sys.argv[2]

def ppid_of(pid):
    try:
        stat = open(f"/proc/{pid}/stat", "r", encoding="utf-8", errors="replace").read()
    except OSError:
        return None
    rp = stat.rfind(")")
    if rp == -1:
        return None
    fields = stat[rp + 2:].split()
    return int(fields[1]) if len(fields) > 1 else None

def is_descendant(pid, ancestor):
    seen = set()
    cur = pid
    while cur and cur > 1 and cur not in seen:
        if cur == ancestor:
            return True
        seen.add(cur)
        cur = ppid_of(cur)
    return False

matches = []
for pdir in glob.glob("/proc/[0-9]*"):
    pid_s = pdir.rsplit("/", 1)[1]
    if not pid_s.isdigit():
        continue
    pid = int(pid_s)
    is_xwayland = False
    try:
        if os.path.basename(os.readlink(f"{pdir}/exe")) == "Xwayland":
            is_xwayland = True
    except OSError:
        pass
    if not is_xwayland:
        try:
            if open(f"{pdir}/comm", "r", encoding="utf-8", errors="replace").read().strip() == "Xwayland":
                is_xwayland = True
        except OSError:
            pass
    if not is_xwayland:
        continue

    reasons = []
    if is_descendant(pid, sway_pid):
        reasons.append(f"descendant_of_sway={sway_pid}")
    try:
        raw_env = open(f"{pdir}/environ", "rb").read()
        env = {}
        for entry in raw_env.split(b"\x00"):
            if b"=" in entry:
                k, v = entry.split(b"=", 1)
                env[k.decode("utf-8", "replace")] = v.decode("utf-8", "replace")
        if env.get("XDG_RUNTIME_DIR") == sway_rt:
            reasons.append(f"XDG_RUNTIME_DIR={sway_rt}")
    except OSError:
        pass

    if reasons:
        matches.append((pid, reasons))

if matches:
    for pid, reasons in matches:
        print(f"unexpected Xwayland pid={pid} ({', '.join(reasons)})", file=sys.stderr)
    sys.exit(1)

print(f"verified no Xwayland process for seat (sway_pid={sway_pid}, runtime_dir={sway_rt})")
PY
}

main() {
BIN=""
HARNESS=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --bin)
      BIN=${2:-}
      shift 2
      ;;
    --harness)
      HARNESS=${2:-}
      shift 2
      ;;
    *)
      echo "usage: $0 --bin BIN --harness TESTBIN" >&2
      exit 64
      ;;
  esac
done

[ -x "$BIN" ] || { echo "missing executable --bin: $BIN" >&2; exit 64; }
[ -x "$HARNESS" ] || { echo "missing executable --harness: $HARNESS" >&2; exit 64; }
command -v sway >/dev/null || { echo "sway is required" >&2; exit 69; }
command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 69; }

ARCH=$(uname -m)
echo "SMOKE_ARCH=$ARCH"
echo "COVERAGE_SCOPE=full_managed_transient_unit,browser_signin (distinct from managed-shaped MCP)"

UID_NUM=$(id -u)
USER_RT="${XDG_RUNTIME_DIR:-/run/user/$UID_NUM}"
DBUS_ADDR="${DBUS_SESSION_BUS_ADDRESS:-unix:path=$USER_RT/bus}"

state=$(XDG_RUNTIME_DIR="$USER_RT" DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR" systemctl --user is-system-running 2>/dev/null || true)
case "$state" in
  running | degraded) echo "user_manager=$state" ;;
  *)
    echo "no systemd user manager (state=${state:-none})" >&2
    exit 13
    ;;
esac

TMP=$(mktemp -d "${TMPDIR:-/tmp}/oab-wayland-smoke.XXXXXX")
export HOME="$TMP/home"
export XDG_DATA_HOME="$HOME/.local/share"
SWAY_RT="$TMP/rt"
mkdir -p "$HOME" "$XDG_DATA_HOME" "$SWAY_RT"
chmod 700 "$SWAY_RT"
unset DISPLAY

HARNESS_UNIT=""
SWAY_PID=""
HTTP_PID=""
AA_PROFILE_NAME=""
INSTALL_DIR=""

kill_tree_pid() {
  local pid="$1"
  [ -n "$pid" ] || return 0
  kill -TERM "$pid" >/dev/null 2>&1 || return 0
  for _ in $(seq 1 20); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  kill -KILL "$pid" >/dev/null 2>&1 || true
  wait "$pid" >/dev/null 2>&1 || true
}

cleanup() {
  set +e
  if [ -n "$HARNESS_UNIT" ]; then
    XDG_RUNTIME_DIR="$USER_RT" DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR" \
      systemctl --user stop "$HARNESS_UNIT.service" >/dev/null 2>&1 || true
    XDG_RUNTIME_DIR="$USER_RT" DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR" \
      systemctl --user reset-failed "$HARNESS_UNIT.service" >/dev/null 2>&1 || true
  fi
  for unit in $(XDG_RUNTIME_DIR="$USER_RT" DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR" \
      systemctl --user list-units 'oab-browser-cli-*' 'oab-selftest-*' --all --no-legend --plain 2>/dev/null | awk '{print $1}'); do
    uenv=$(XDG_RUNTIME_DIR="$USER_RT" DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR" \
      systemctl --user show -p Environment --value "$unit" 2>/dev/null || true)
    case "$uenv" in
      *"HOME=$HOME"*|*"XDG_RUNTIME_DIR=$SWAY_RT"*)
        XDG_RUNTIME_DIR="$USER_RT" DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR" \
          systemctl --user stop "$unit" >/dev/null 2>&1 || true
        XDG_RUNTIME_DIR="$USER_RT" DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR" \
          systemctl --user reset-failed "$unit" >/dev/null 2>&1 || true
        ;;
    esac
  done
  if [ -n "$INSTALL_DIR" ] && [ -d "$INSTALL_DIR" ]; then
    local pids="" p exe
    for p in /proc/[0-9]*; do
      exe=$(readlink "$p/exe" 2>/dev/null || true)
      case "$exe" in
        "$INSTALL_DIR"/*) pids="$pids ${p#/proc/}" ;;
      esac
    done
    if [ -n "$pids" ]; then
      kill -TERM $pids >/dev/null 2>&1 || true
      for _ in $(seq 1 20); do
        local alive=""
        for p in $pids; do
          kill -0 "$p" 2>/dev/null && alive="$alive $p"
        done
        [ -n "$alive" ] || break
        sleep 0.1
      done
      kill -KILL $pids >/dev/null 2>&1 || true
    fi
  fi
  kill_tree_pid "$HTTP_PID"
  kill_tree_pid "$SWAY_PID"
  if [ -n "$AA_PROFILE_NAME" ] && [ -f "/etc/apparmor.d/$AA_PROFILE_NAME" ]; then
    sudo apparmor_parser -R "/etc/apparmor.d/$AA_PROFILE_NAME" >/dev/null 2>&1 || true
    sudo rm -f "/etc/apparmor.d/$AA_PROFILE_NAME" >/dev/null 2>&1 || true
  fi
  if [ "${OAB_SMOKE_KEEP:-0}" != 1 ] && [ -d "$TMP" ]; then
    rm -rf "$TMP"
  fi
}
trap cleanup EXIT

echo "== 1. Start headless sway seat (no Xwayland, no DISPLAY)"
cat >"$TMP/sway.conf" <<'SWAY'
xwayland disable
output HEADLESS-1 resolution 1920x1080 position 0,0
default_border none
focus_follows_mouse no
SWAY

env -u DISPLAY \
  WLR_BACKENDS=headless \
  WLR_LIBINPUT_NO_DEVICES=1 \
  WLR_RENDERER=pixman \
  XDG_RUNTIME_DIR="$SWAY_RT" \
  XDG_SESSION_TYPE=wayland \
  sway -c "$TMP/sway.conf" >"$TMP/sway.log" 2>&1 &
SWAY_PID=$!

WAYLAND_SOCK=""
for _ in $(seq 1 50); do
  if ! kill -0 "$SWAY_PID" 2>/dev/null; then
    cat "$TMP/sway.log" >&2
    echo "sway exited unexpectedly" >&2
    exit 1
  fi
  for s in "$SWAY_RT"/wayland-[0-9]*; do
    if [ -S "$s" ]; then
      WAYLAND_SOCK=$(basename "$s")
      break 2
    fi
  done
  sleep 0.2
done

[ -n "$WAYLAND_SOCK" ] || {
  cat "$TMP/sway.log" >&2
  echo "Wayland socket never appeared in $SWAY_RT" >&2
  exit 1
}
export WAYLAND_DISPLAY="$WAYLAND_SOCK"
echo "seat=sway-headless arch=$ARCH wayland_display=$WAYLAND_DISPLAY display=${DISPLAY:-unset}"

assert_no_seat_xwayland "$SWAY_PID" "$SWAY_RT"
echo "== 2. Preflight (AppArmor profile if restricted userns) and browser install"
tsv="$TMP/root-actions.tsv"
"$BIN" browser preflight --root-actions >"$tsv"
if [ -s "$tsv" ]; then
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    act=${line%%$'\t'*}
    echo "root action: $act"
    if [[ "$act" =~ /etc/apparmor\.d/(oab-computer-chromium-[A-Za-z0-9._-]+) ]]; then
      AA_PROFILE_NAME="${BASH_REMATCH[1]}"
    fi
    sh -c "$act"
  done <"$tsv"
fi

"$BIN" browser install
INSTALL_DIR="$XDG_DATA_HOME/oab-computer/playwright"

verify_pw_config() {
  local cfg="$INSTALL_DIR/pw-config.json"
  test -f "$cfg"
  python3 - "$cfg" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1]))
assert cfg.get("_oabInstallerOwned") is True, cfg
lo = cfg["browser"]["launchOptions"]
assert lo.get("headless") is False, f"expected headless=false, got {lo}"
args = lo.get("args", [])
assert "--password-store=basic" in args, f"missing --password-store=basic in {args}"
assert "--ozone-platform=wayland" in args, f"missing --ozone-platform=wayland in {args}"
print("pw-config.json verified:", json.dumps(lo))
PY
}

wait_no_survivors() {
  local left=1 p exe survivors
  for _ in $(seq 1 300); do
    survivors=""
    for p in /proc/[0-9]*; do
      exe=$(readlink "$p/exe" 2>/dev/null || true)
      case "$exe" in
        "$INSTALL_DIR"/*) survivors="$survivors ${p#/proc/}" ;;
      esac
    done
    if [ -z "$survivors" ]; then
      left=0
      break
    fi
    sleep 0.2
  done
  test "$left" -eq 0 || {
    echo "surviving browser processes:$survivors" >&2
    return 1
  }
}

echo "== 3. Full managed transient-unit headed smoke (e2e_daemon_harness)"
HARNESS_UNIT="oab-l4-test-wayland-$$"
log="$TMP/e2e.log"
: >"$log"

XDG_RUNTIME_DIR="$USER_RT" DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR" \
  systemd-run --user --quiet --collect --unit "$HARNESS_UNIT" \
  -E HOME="$HOME" \
  -E XDG_DATA_HOME="$XDG_DATA_HOME" \
  -E XDG_RUNTIME_DIR="$SWAY_RT" \
  -E WAYLAND_DISPLAY="$WAYLAND_DISPLAY" \
  -E DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR" \
  -E OAB_L2_E2E=1 \
  -E OAB_L2_E2E_HEADED=1 \
  -E OAB_L2_E2E_BASE="$XDG_DATA_HOME" \
  -E OAB_L2_E2E_OUT="$log" \
  "$HARNESS" --ignored --test-threads=1 e2e_daemon_harness

for _ in $(seq 1 240); do
  grep -q '^READY \|^TOOLS_LIST_FAILED ' "$log" && break
  sleep 1
done
cat "$log"
grep -q '^READY ' "$log"
grep -q '^NAVIGATE ok$' "$log"
grep -q '^SNAPSHOT_HAS_TEXT true$' "$log"
grep -qE '^CONTAINMENT (systemd|systemd\+mount)$' "$log"
grep -q "^DISPLAY headed$" "$log"

verify_pw_config

# Prove live Chromium processes under $INSTALL_DIR never fall back to X11 (DISPLAY unset on all),
# and that main Chromium process(es) use Wayland (--ozone-platform=wayland, WAYLAND_DISPLAY).
python3 - "$INSTALL_DIR" "$WAYLAND_DISPLAY" <<'PY'
import glob, os, sys

install_dir, expected_wl = sys.argv[1], sys.argv[2]
main_wayland = 0
total = 0
for exe_link in glob.glob("/proc/[0-9]*/exe"):
    try:
        exe = os.readlink(exe_link)
    except OSError:
        continue
    if not exe.startswith(install_dir + "/"):
        continue
    if os.path.basename(exe) not in ("chrome", "chromium", "headless_shell"):
        continue
    pid = exe_link.split("/")[2]
    try:
        cmdline = [
            a.decode("utf-8", "replace")
            for a in open(f"/proc/{pid}/cmdline", "rb").read().split(b"\x00")
            if a
        ]
        raw_env = open(f"/proc/{pid}/environ", "rb").read()
    except OSError:
        continue
    env = {}
    for entry in raw_env.split(b"\x00"):
        if b"=" in entry:
            k, v = entry.split(b"=", 1)
            env[k.decode("utf-8", "replace")] = v.decode("utf-8", "replace")
    total += 1
    assert "DISPLAY" not in env, f"pid {pid} unexpectedly has DISPLAY={env['DISPLAY']!r}"
    joined = " ".join(cmdline)
    is_main = "--type=" not in joined
    if is_main:
        assert "--ozone-platform=wayland" in cmdline, (
            f"main pid {pid} missing --ozone-platform=wayland in cmdline={cmdline[:8]}"
        )
        assert env.get("WAYLAND_DISPLAY") == expected_wl, (
            f"main pid {pid} WAYLAND_DISPLAY={env.get('WAYLAND_DISPLAY')!r} != {expected_wl!r}"
        )
        main_wayland += 1
assert total > 0, f"no live Chromium process found under {install_dir}"
assert main_wayland > 0, f"no main Chromium process with WAYLAND_DISPLAY={expected_wl} found (total={total})"
print(f"verified {total} Chromium process(es) (DISPLAY unset on all {total}; {main_wayland} main process(es) with --ozone-platform=wayland and WAYLAND_DISPLAY={expected_wl})")
PY

XDG_RUNTIME_DIR="$USER_RT" DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR" \
  systemctl --user kill --kill-who=main --signal=KILL "$HARNESS_UNIT.service" || true
wait_no_survivors
HARNESS_UNIT=""
echo "GATE managed_transient_unit_wayland pass arch=$ARCH"

echo "== 4. Live browser signin smoke (oab-computer browser signin in PTY)"
HTTP_PORT_FILE="$TMP/http_port"
HTTP_HITS_FILE="$TMP/http_hits"
: >"$HTTP_HITS_FILE"
python3 - "$HTTP_PORT_FILE" "$HTTP_HITS_FILE" <<'PY' &
import http.server, sys

port_file, hits_file = sys.argv[1], sys.argv[2]

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(hits_file, "a") as f:
            f.write(f"{self.path}\n")
        body = b"<!doctype html><title>oab-signin-smoke</title><h1>signin-smoke-ok</h1>"
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, fmt, *args):
        pass

srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
PY
HTTP_PID=$!

for _ in $(seq 1 50); do
  [ -s "$HTTP_PORT_FILE" ] && break
  sleep 0.1
done
HTTP_PORT=$(cat "$HTTP_PORT_FILE")
SIGNIN_URL="http://127.0.0.1:$HTTP_PORT/"

python3 - "$BIN" "$SIGNIN_URL" "$HOME" "$XDG_DATA_HOME" "$SWAY_RT" "$WAYLAND_DISPLAY" "$DBUS_ADDR" <<'PY'
import os, pty, select, subprocess, sys, time

bin_path, url, home, xdg_data, sway_rt, wl_disp, dbus_addr = sys.argv[1:8]
master, slave = pty.openpty()
env = os.environ.copy()
env.pop("DISPLAY", None)
env.update({
    "HOME": home,
    "XDG_DATA_HOME": xdg_data,
    "XDG_RUNTIME_DIR": sway_rt,
    "WAYLAND_DISPLAY": wl_disp,
    "DBUS_SESSION_BUS_ADDRESS": dbus_addr,
})

proc = subprocess.Popen(
    [bin_path, "browser", "signin", "--url", url],
    stdin=slave,
    stdout=slave,
    stderr=slave,
    env=env,
    close_fds=True,
)
os.close(slave)

buf = b""
sent_enter = False
deadline = time.monotonic() + 120
while True:
    if time.monotonic() > deadline:
        proc.kill()
        raise RuntimeError(f"browser signin timed out; output={buf.decode('utf-8', 'replace')}")
    r, _, _ = select.select([master], [], [], 0.5)
    if r:
        try:
            chunk = os.read(master, 4096)
        except OSError:
            chunk = b""
        if chunk:
            buf += chunk
            sys.stdout.buffer.write(chunk)
            sys.stdout.buffer.flush()
            if not sent_enter and b"Press Enter here when finished." in buf:
                os.write(master, b"\n")
                sent_enter = True
    if proc.poll() is not None:
        while True:
            r2, _, _ = select.select([master], [], [], 0.1)
            if not r2:
                break
            try:
                c2 = os.read(master, 4096)
            except OSError:
                break
            if not c2:
                break
            buf += c2
            sys.stdout.buffer.write(c2)
            sys.stdout.buffer.flush()
        break

os.close(master)
text = buf.decode("utf-8", "replace")
assert proc.returncode == 0, f"browser signin exited {proc.returncode}: {text}"
assert sent_enter, f"prompt not seen: {text}"
assert "sign-in finished:" in text, f"missing completion line: {text}"
PY

grep -q '^/$' "$HTTP_HITS_FILE" || {
  echo "local HTTP server did not receive GET / from browser signin" >&2
  exit 1
}
verify_pw_config
wait_no_survivors
echo "GATE browser_signin_wayland pass arch=$ARCH"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
