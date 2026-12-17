#!/bin/bash
# Run scripts/install-linux.sh against a fake HOME with stubbed system tools and check what it
# writes and what it calls (#90, #119 L3). Linux only; touches nothing outside a temp dir:
# systemctl, systemd-run, loginctl, sudo, tailscale, curl, apt-get, the desktop tools and the
# packaged `oab-computer` binary are stubs that only log their arguments.
#
#   scripts/test-install-linux.sh
#
# Checks: each written unit equals its expected text byte for byte (so a stray backtick or $( in
# an unquoted heredoc shows up as a diff); no browser unit and no MCP_UPSTREAM line is written;
# the browser step (prompt, flags, non-interactive default, order of plan, preflight and install);
# root actions are printed and never run without --apply-system-changes, and run in the printed
# order with it; the three upgrade shapes leave old units and drop-ins untouched; the flags in the
# generated docs table are the installer's flags; `systemd-analyze verify` on the units.
# shellcheck disable=SC2016  # stub bodies and expected text are literal on purpose
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
FAIL=0
fail() { echo "FAIL: $*" >&2; FAIL=1; }

# Release-tarball layout: the installer and the binary side by side. The binary is a stub that logs
# its arguments and answers the four `browser` calls the installer makes.
PKG="$T/pkg"; mkdir -p "$PKG"
cp "$HERE/install-linux.sh" "$PKG/"
LOG="$T/calls.log"
cat >"$PKG/oab-computer" <<'STUB'
#!/bin/bash
echo "oab-computer $*" >>"$STUB_LOG"
case "$*" in
  "browser plan") echo "Downloads about 259 MB: STUB PLAN TEXT. Installs to ~/.local/share/oab-computer/playwright.";;
  "browser preflight --root-actions") [ -z "${STUB_ROOT_ACTIONS:-}" ] || printf '%b\n' "$STUB_ROOT_ACTIONS";;
  "browser preflight") echo "preflight: ok";;
  "browser install") exit "${STUB_INSTALL_RC:-0}";;
esac
exit 0
STUB
chmod 755 "$PKG/install-linux.sh" "$PKG/oab-computer"

STUBS="$T/stubs"; mkdir -p "$STUBS"
stub() { # stub NAME [BODY]: logs "NAME args" to $LOG, then runs BODY (default: exit 0)
  printf '#!/bin/bash\necho "%s $*" >>"%s"\n%s\n' "$1" "$LOG" "${2:-exit 0}" >"$STUBS/$1"
  chmod 755 "$STUBS/$1"
}
# No wlrctl stub on purpose: nothing uses it (#130), so the installer must not require it.
for c in grim wtype sway systemd-run apt-get; do stub "$c"; done
stub curl 'printf "HTTP/2 200\r\nX-OAB-Computer: 1\r\n\r\nok\n"'
# systemctl: is-active / is-enabled answer "yes" only for the units named in $STUB_ACTIVE.
stub systemctl 'case "$2" in is-active|is-enabled) case " ${STUB_ACTIVE:-} " in *" ${@: -1} "*) exit 0;; esac; exit 1;; esac; exit 0'
stub loginctl 'case "$1" in show-user) echo "${STUB_LINGER:-no}";; esac; exit 0'
stub sudo 'exit 0'                       # logs the call and does nothing: no test ever runs a root command
stub fc-list '[ -n "${STUB_NOFONTS:-}" ] || echo "DejaVuSans.ttf: DejaVu Sans:style=Book"'
stub tailscale 'case "$1 $2" in
  "status --json") echo '"'"'{"Self":{"UserID":7,"DNSName":"node.example.ts.net."},"User":{"7":{"LoginName":"ci-user"}}}'"'"';;
  "debug prefs") echo "{\"OperatorUser\":\"${STUB_OPERATOR:-}\"}";;
  "serve status") [ -n "${STUB_SERVE_JSON:-}" ] && printf "%s\n" "$STUB_SERVE_JSON" || echo "{}";;
  "ip -4") echo "100.64.0.1";;
esac
exit 0'
# The installer finds the Wayland socket with `ls /run/user/<uid>`; answer for that path only.
REAL_LS="$(command -v ls)"
stub ls 'case "$1" in /run/user/*) printf "wayland-0\nwayland-1\n";; *) exec '"$REAL_LS"' "$@";; esac'

# env that the stubs read; reset by run().
export STUB_LOG="$LOG"

# run_rc NAME WANT_RC ARGS...: install into a fresh fake HOME at $T/NAME/home (unless it exists, so a
# case can pre-populate it) and require exit status WANT_RC. stdin is /dev/null: not a terminal.
run_rc() {
  local name="$1" want="$2" rc=0; shift 2
  local home="$T/$name/home"
  mkdir -p "$home"
  : >"$LOG"
  (cd "$PKG" && HOME="$home" USER="${USER:-$(id -un)}" PATH="$STUBS:$PATH" ./install-linux.sh "$@") </dev/null >"$T/$name/out" 2>"$T/$name/err" || rc=$?
  cp "$LOG" "$T/$name/calls"
  if [ "$rc" != "$want" ]; then cat "$T/$name/out" "$T/$name/err" >&2; fail "$name: exit $rc, wanted $want"; fi
}
run() { local name="$1"; shift; run_rc "$name" 0 "$@"; }

# expect NAME UNIT LOGIN PORT: diff the written unit against the expected text below.
expect() {
  local name="$1" unit="$2" login="$3" port="$4" home="$T/$1/home"
  local base="$home/.local/oab-computer" cfg="$home/.config/oab-computer"
  local got="$home/.config/systemd/user/$unit"
  [ -f "$got" ] || { fail "$name: $unit not written"; return; }
  local serve="${5:-8444}" expected="${6:-$unit}"
  sed -e "s|@BASE@|$base|g" -e "s|@CFG@|$cfg|g" -e "s|@LOGIN@|$login|g" -e "s|@PORT@|$port|g" -e "s|@SERVE@|$serve|g" \
      "$T/expected-$expected" >"$T/$name/want-$unit"
  diff -u "$T/$name/want-$unit" "$got" || fail "$name: $unit differs from the expected text"
}
has() { grep -qF -- "$2" "$T/$1/$3" || fail "$1: $3 lacks: $2"; }
lacks() { if grep -qF -- "$2" "$T/$1/$3"; then fail "$1: $3 has: $2"; fi; }
lacks_rm() { if grep -qE '(^|[[:space:]])rm ' "$T/$1/$2"; then fail "$1: $2 tells the user to rm something"; fi; }
line_of() { grep -nF -- "$2" "$T/$1/calls" | head -1 | cut -d: -f1; }
# no_old_browser NAME: the installer wrote neither a browser unit nor an upstream line.
no_old_browser() {
  local d="$T/$1/home/.config/systemd/user"
  [ ! -e "$d/oab-computer-pw-mcp.service" ] || fail "$1: a browser unit was written"
  if grep -rqE 'MCP_UPSTREAM|8794|pw-mcp' "$d"; then fail "$1: a unit mentions MCP_UPSTREAM, 8794 or pw-mcp"; fi
}
no_root_ran() { if grep -q '^sudo ' "$T/$1/calls"; then fail "$1: a root command ran without --apply-system-changes"; fi; }

cat >"$T/expected-oab-computer.service" <<'EOF'
# oab-computer-installer: this unit is written by install-linux.sh and rewritten on every run. Remove this line to keep your own edits.
[Unit]
Description=oab-computer (Linux hands node: /mcp + /attach)
After=graphical-session.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
ExecStart=@BASE@/oab-computer
Environment=MCP_TOKEN_FILE=@CFG@/token
# With MCP_WHOIS_MODE=enforce (installer default), callers must match MCP_REQUIRE_USER (or MCP_REQUIRE_TAG); set MCP_WHOIS_MODE=audit to log without rejecting.
Environment=MCP_DIRECT_BIND=1
Environment=MCP_DIRECT_BIND_PORT=@SERVE@
Environment=MCP_REQUIRE_USER=@LOGIN@
Environment=MCP_WHOIS_MODE=enforce
Environment=WAYLAND_DISPLAY=wayland-1
Environment=XDG_RUNTIME_DIR=/run/user/%U
Restart=always
RestartSec=2
# Exit 64 means a configuration the daemon refuses (for example a non-loopback upstream URL):
# restarting cannot fix it, so systemd must not loop on it.
# Exit 78 means a replaced or revoked Switchboard attach; only an operator should restart it.
RestartPreventExitStatus=64 78
# Apps opened via `bash` belong to the desktop, not to this daemon: a restart must not kill them.
KillMode=process

[Install]
WantedBy=default.target
EOF
cat >"$T/expected-oab-seat.service" <<'EOF'
# oab-computer-installer: this unit is written by install-linux.sh and rewritten on every run. Remove this line to keep your own edits.
[Unit]
Description=Headless sway seat for the oab-computer hands node

[Service]
Environment=WLR_BACKENDS=headless
Environment=WLR_LIBINPUT_NO_DEVICES=1
Environment=WLR_RENDERER=pixman
Environment=XDG_RUNTIME_DIR=/run/user/%U
Environment=XDG_SESSION_TYPE=wayland
ExecStart=/usr/bin/sway
Restart=always
RestartSec=2

[Install]
WantedBy=default.target
EOF

# 1. Direct-only defaults, no terminal: units, token, no browser
# unit, no upstream line, nothing downloaded, the root actions printed and not run.
run directdefault --headless-seat
expect directdefault oab-computer.service ci-user 8795
expect directdefault oab-seat.service ci-user 8795
no_old_browser directdefault
for want in "systemctl --user enable --now oab-seat.service" \
            "systemctl --user enable --now oab-computer.service" \
            "systemctl --user restart oab-computer.service"; do
  grep -qF "$want" "$T/directdefault/calls" || fail "directdefault: no call: $want"
done
if grep -q '^oab-computer browser' "$T/directdefault/calls"; then fail "directdefault: the binary was asked about the browser with no consent"; fi
has directdefault "To install the browser later: $T/directdefault/home/.local/oab-computer/oab-computer browser install" out
has directdefault "sudo loginctl enable-linger" out
has directdefault "sudo tailscale set --operator=$(id -un)" out
lacks directdefault "sudo tailscale serve" out
has directdefault "direct-bind: the daemon publishes HTTPS on tailnet port 8444 itself" out
has directdefault "NOT run" out
grep -qF "curl -fsSi --resolve node.example.ts.net:8444:100.64.0.1 https://node.example.ts.net:8444/healthz" "$T/directdefault/calls" || fail "directdefault: health check did not probe :8444"
if grep -qF "127.0.0.1:8795/healthz" "$T/directdefault/calls"; then fail "directdefault: health check probed loopback in direct mode"; fi
no_root_ran directdefault
tok="$T/directdefault/home/.config/oab-computer/token"
if [ ! -s "$tok" ] || [ "$(stat -c %a "$tok")" != 600 ]; then fail "directdefault: token missing or not mode 600"; fi
grep -qE '^[0-9a-f]{64}$' "$tok" || fail "directdefault: token is not 64 lowercase hex characters"
if [ ! -e "$tok.flock" ] || [ "$(stat -c %a "$tok.flock")" != 600 ]; then fail "directdefault: token.flock missing or not mode 600"; fi
if compgen -G "$T/directdefault/home/.config/oab-computer/.token.tmp.*" >/dev/null; then fail "directdefault: leftover staged token file"; fi

# 1b. Deterministic token lock race (R2-F2):
#   (i) install-linux.sh paused after missing-check + staging holds token.flock; concurrent flock rotation
#       blocks until install finishes, then last serialized writer's token wins on disk.
if command -v flock >/dev/null 2>&1; then
  race1_home="$T/race1/home"
  race1_cfg="$race1_home/.config/oab-computer"
  mkdir -p "$race1_home"
  ready1="$T/race1.ready"; go1="$T/race1.go"; rot_done1="$T/race1.rot_done"
  rm -f "$ready1" "$go1" "$rot_done1"
  (
    cd "$PKG" && HOME="$race1_home" USER="${USER:-$(id -un)}" PATH="$STUBS:$PATH" \
      OAB_TEST_TOKEN_LOCK_READY_FILE="$ready1" OAB_TEST_TOKEN_LOCK_GO_FILE="$go1" \
      ./install-linux.sh --access-mode direct --allow-login ci-user >/dev/null 2>&1
  ) &
  inst_pid=$!
  for _ in $(seq 1 100); do [ -f "$ready1" ] && break; sleep 0.05; done
  [ -f "$ready1" ] || fail "race1: installer did not pause on token staging seam"
  rot_tok1="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  (
    flock "$race1_cfg/token.flock" /bin/bash -c 'printf "%s\n" "$1" >"$2.tmp" && chmod 600 "$2.tmp" && mv "$2.tmp" "$2"' _ "$rot_tok1" "$race1_cfg/token"
    : >"$rot_done1"
  ) &
  rot_pid=$!
  sleep 0.3
  if [ -f "$rot_done1" ]; then fail "race1: concurrent token.flock writer completed while installer held lock"; fi
  : >"$go1"
  wait "$inst_pid" || fail "race1: installer exited non-zero"
  wait "$rot_pid" || fail "race1: flock writer exited non-zero"
  [ "$(cat "$race1_cfg/token")" = "$rot_tok1" ] || fail "race1: final token was overwritten instead of last serialized writer winning"

  # (ii) install-linux.sh queued behind active token.flock rotation sees rotated token under lock and
  #      must NOT overwrite it with legacy token copy or fresh generation.
  race2_home="$T/race2/home"
  race2_cfg="$race2_home/.config/oab-computer"
  mkdir -p "$race2_home/.config/oab-instance-mcp" "$race2_cfg"
  printf 'legacy-should-never-overwrite-rotated\n' >"$race2_home/.config/oab-instance-mcp/token"
  rot_tok2="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  holder_ready="$T/race2.held"; holder_go="$T/race2.go"
  rm -f "$holder_ready" "$holder_go"
  (
    flock "$race2_cfg/token.flock" /bin/bash -c '
      : >"$1"
      while [ ! -f "$2" ]; do sleep 0.05; done
      printf "%s\n" "$3" >"$4.tmp" && chmod 600 "$4.tmp" && mv "$4.tmp" "$4"
    ' _ "$holder_ready" "$holder_go" "$rot_tok2" "$race2_cfg/token"
  ) &
  hold_pid=$!
  for _ in $(seq 1 100); do [ -f "$holder_ready" ] && break; sleep 0.05; done
  [ -f "$holder_ready" ] || fail "race2: holder did not acquire token.flock"
  (
    cd "$PKG" && HOME="$race2_home" USER="${USER:-$(id -un)}" PATH="$STUBS:$PATH" \
      ./install-linux.sh --access-mode direct --allow-login ci-user >/dev/null 2>&1
  ) &
  inst2_pid=$!
  sleep 0.3
  if [ -f "$race2_cfg/token" ]; then fail "race2: installer wrote token while token.flock was held"; fi
  : >"$holder_go"
  wait "$hold_pid" || fail "race2: holder failed"
  wait "$inst2_pid" || fail "race2: installer failed"
  [ "$(cat "$race2_cfg/token")" = "$rot_tok2" ] || fail "race2: queued installer overwrote rotated token with legacy copy"
fi

# (iii) O_NOFOLLOW lock contract (R3-F1): pre-planted token.flock symlink in a non-private dir
#       must be refused without modifying the decoy's contents or mode.
race3_home="$T/race3/home"
race3_cfg="$race3_home/.config/oab-computer"
mkdir -p "$race3_cfg"
chmod 755 "$race3_cfg"
decoy="$T/race3-decoy"
printf 'untouched-decoy\n' >"$decoy"
chmod 644 "$decoy"
ln -s "$decoy" "$race3_cfg/token.flock"
race3_rc=0
(
  cd "$PKG" && HOME="$race3_home" USER="${USER:-$(id -un)}" PATH="$STUBS:$PATH" \
    ./install-linux.sh --access-mode direct --allow-login ci-user >/dev/null 2>&1
) </dev/null || race3_rc=$?
[ "$race3_rc" -ne 0 ] || fail "race3: installer accepted symlinked token.flock"
[ ! -e "$race3_cfg/token" ] || fail "race3: token was created despite symlinked token.flock"
[ "$(cat "$decoy")" = "untouched-decoy" ] || fail "race3: decoy contents modified through token.flock symlink"
[ "$(stat -c %a "$decoy")" = 644 ] || fail "race3: decoy mode modified through token.flock symlink"
grep -qF '# Apps opened via `bash` belong to the desktop' "$T/directdefault/home/.config/systemd/user/oab-computer.service" || fail "directdefault: KillMode comment mangled"
for t in "$T/directdefault/home/.local/oab-computer"/*; do
  case "$t" in */oab-computer) ;; *) fail "directdefault: unexpected file in the install dir: $t";; esac
done

# 2. --browser managed: the plan text verbatim, then preflight, then install, in that order. An
# explicit port and login. Linger already on: no linger action.
STUB_LINGER=yes run managed --browser managed --allow-login ci-other
expect managed oab-computer.service ci-other 9000
no_old_browser managed
has managed "STUB PLAN TEXT. Installs to ~/.local/share/oab-computer/playwright." out
p=$(line_of managed "oab-computer browser plan"); f=$(line_of managed "oab-computer browser preflight"); i=$(line_of managed "oab-computer browser install")
if ! { [ -n "$p" ] && [ -n "$f" ] && [ -n "$i" ] && [ "$p" -lt "$f" ] && [ "$f" -lt "$i" ]; }; then fail "managed: plan, preflight, install not in that order ($p $f $i)"; fi
lacks managed "enable-linger" out
lacks managed "sudo tailscale serve" out
has managed "direct-bind: the daemon publishes HTTPS on tailnet port 8444 itself" out
no_root_ran managed
has managed "Sign in once" out

# 3. --yes behaves like --browser managed.
run yes --yes
p=$(line_of yes "oab-computer browser plan"); i=$(line_of yes "oab-computer browser install")
if ! { [ -n "$p" ] && [ -n "$i" ] && [ "$p" -lt "$i" ]; }; then fail "yes: plan and install not in that order"; fi
no_root_ran yes

# 4. --browser none and --no-browser: no call to the binary about the browser at all.
run none --browser none
run nobrowser --no-browser
for n in none nobrowser; do
  if grep -q '^oab-computer browser' "$T/$n/calls"; then fail "$n: the binary was called about the browser"; fi
  no_old_browser "$n"
  expect "$n" oab-computer.service ci-user 8795
done

# 5. Contradicting flags and bad values exit 64 before anything is written.
for bad in "--no-browser --browser managed" "--no-browser --yes" "--browser none --yes" "--browser maybe" "--browser" "--allow-login a\$b" "--access-mode serve" "--access-mode maybe" "--access-mode" "--frobnicate"; do
  n="bad-$(echo "$bad" | tr -c 'a-z0-9\n' '_')"
  # shellcheck disable=SC2086  # the words are the arguments on purpose
  run_rc "$n" 64 $bad
  [ ! -e "$T/$n/home/.config/systemd/user/oab-computer.service" ] || fail "$n: a unit was written for bad arguments"
done

for pair in "--serve-port|" "--serve-port|0" "--serve-port|65536" "--serve-port|x" "--serve-port|1.5"; do
  n="badnum${pair%%|*}_${pair#*|}"; n="$(echo "$n" | tr -c 'A-Za-z0-9\n' '_')"
  run_rc "$n" 64 "${pair%%|*}" "${pair#*|}"
  [ ! -e "$T/$n/home/.config/systemd/user/oab-computer.service" ] || fail "$n: a unit was written for a bad number"
done
# The ends of the range are fine.
run portlow --browser none --serve-port 65535
expect portlow oab-computer.service ci-user 8795 65535
has portlow "direct-bind: the daemon publishes HTTPS on tailnet port 65535 itself" out
lacks portlow "sudo tailscale serve" out

# Stale tailscale serve mapping (F2 / R2-F2 / R2-F4 / R2-F5 / R2-F6 / R2-F8 / R3-S1 / R3-S3 / R3-F4):
# 1) R2-F4: app-owned (:8444 / -> 127.0.0.1:8795) without --apply-system-changes exits 1 BEFORE writing unit or touching systemd.
export STUB_SERVE_JSON='{"TCP":{"8444":{"HTTPS":true}},"Web":{"node.example.ts.net:8444":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8795"}}}}}'
run_rc staleserve 1 --browser none
has staleserve "sudo tailscale serve --https=8444 --set-path=/ off" err
has staleserve "stale app-owned tailscale serve mapping detected" err
[ ! -e "$T/staleserve/home/.config/systemd/user/oab-computer.service" ] || fail "staleserve: unit was written before blocking"
if grep -qE 'systemctl --user (enable|start|restart)' "$T/staleserve/calls"; then fail "staleserve: systemctl mutated daemon before blocking"; fi
# 2) #333 F1: with --apply-system-changes, serve off runs BEFORE starting the daemon (which binds :8444) and health check.
run staleserveapply --browser none --apply-system-changes
has staleserveapply "sudo tailscale serve --https=8444 --set-path=/ off" calls
s_off=$(line_of staleserveapply "sudo tailscale serve --https=8444 --set-path=/ off")
s_start=$(line_of staleserveapply "systemctl --user enable --now oab-computer.service")
s_curl=$(line_of staleserveapply "curl -fsSi")
[ -n "$s_off" ] && [ -n "$s_start" ] && [ "$s_off" -lt "$s_start" ] || fail "staleserveapply: stale serve not removed before daemon start ($s_off vs $s_start)"
[ -n "$s_off" ] && [ -n "$s_curl" ] && [ "$s_off" -lt "$s_curl" ] || fail "staleserveapply: stale serve not removed before health check ($s_off vs $s_curl)"
# 3) ER-B11-5 (R3-S1 / R2-F1): :443->8795, :8445->8795, and unmarked foreign BIND=3000 + :443->3000 are warning-only;
#    Funnel on :8444 fails closed before unit/daemon mutation (R2-F1).
export STUB_SERVE_JSON='{"Web":{"node.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8795"}}},"node.example.ts.net:8445":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8795"}}}}}'
run nonappserve --browser none
lacks nonappserve "sudo tailscale serve" calls
has nonappserve "leaving non-app-owned tailscale serve mapping untouched" err
run nonappserveapply --browser none --apply-system-changes
lacks nonappserveapply "sudo tailscale serve" calls
export STUB_SERVE_JSON='{"AllowFunnel":{"node.example.ts.net:8444":true},"Web":{"node.example.ts.net:8444":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8795"}}}}}'
run_rc funnel8444 1 --browser none --apply-system-changes
has funnel8444 "tailscale serve is holding :8444" err
[ ! -e "$T/funnel8444/home/.config/systemd/user/oab-computer.service" ] || fail "funnel8444: unit written despite :8444 Funnel conflict"
mkdir -p "$T/foreign3000/home/.config/systemd/user"
printf '[Service]\nExecStart=/mine\nEnvironment=BIND=127.0.0.1:3000\n' >"$T/foreign3000/home/.config/systemd/user/oab-computer.service"
export STUB_SERVE_JSON='{"Web":{"node.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:3000"}}}}}'
run foreign3000 --browser none
lacks foreign3000 "sudo tailscale serve" calls
has foreign3000 "leaving non-app-owned tailscale serve mapping untouched" err
# R4-F5: positive side of the marker gate — marked unit with custom BIND=127.0.0.1:8899 + :8444 -> 8899 IS app-owned.
mkdir -p "$T/markedcustom/home/.config/systemd/user"
printf '# oab-computer-installer: marker\n[Service]\nExecStart=/mine\nEnvironment=BIND=127.0.0.1:8899\n' >"$T/markedcustom/home/.config/systemd/user/oab-computer.service"
export STUB_SERVE_JSON='{"Web":{"node.example.ts.net:8444":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8899"}}}}}'
run_rc markedcustom 1 --browser none
has markedcustom "sudo tailscale serve --https=8444 --set-path=/ off" err
# 4) R2-F1: same-port sibling handler (/grafana -> :3000) alongside app-owned (/ -> :8795) fails closed before unit/daemon mutation.
export STUB_SERVE_JSON='{"Web":{"node.example.ts.net:8444":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8795"},"/grafana":{"Proxy":"http://127.0.0.1:3000"}}}}}'
run_rc sibling8444 1 --browser none --apply-system-changes
has sibling8444 "tailscale serve is holding :8444" err
[ ! -e "$T/sibling8444/home/.config/systemd/user/oab-computer.service" ] || fail "sibling8444: unit written despite :8444 sibling handler"
# 5) ER-B11-4: --headless-seat + stale + --apply-system-changes runs set --operator and serve off exactly once.
export STUB_SERVE_JSON='{"Web":{"node.example.ts.net:8444":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8795"}}}}}'
run headlessstale --browser none --headless-seat --apply-system-changes
[ "$(grep -c 'sudo tailscale set --operator=' "$T/headlessstale/calls")" = 1 ] || fail "headlessstale: expected 1 set --operator call"
[ "$(grep -c 'sudo tailscale serve --https=8444 --set-path=/ off' "$T/headlessstale/calls")" = 1 ] || fail "headlessstale: expected 1 serve off call"
# R3-F4 (ER-B6-R3-2): raw non-HTTPS TCP :8444 and initial pure non-app-owned Web :8444 both fail closed pre-mutation.
export STUB_SERVE_JSON='{"TCP":{"8444":{"TCPForward":"127.0.0.1:9999"}}}'
run_rc rawtcp8444 1 --browser none --apply-system-changes
has rawtcp8444 "tailscale serve is holding :8444" err
[ ! -e "$T/rawtcp8444/home/.config/systemd/user/oab-computer.service" ] || fail "rawtcp8444: unit written"
lacks rawtcp8444 "systemctl --user" calls
lacks rawtcp8444 "sudo tailscale serve" calls

export STUB_SERVE_JSON='{"Web":{"node.example.ts.net:8444":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:9999"}}}}}'
run_rc purenonapp8444 1 --browser none --apply-system-changes
has purenonapp8444 "tailscale serve is holding :8444" err
[ ! -e "$T/purenonapp8444/home/.config/systemd/user/oab-computer.service" ] || fail "purenonapp8444: unit written"
lacks purenonapp8444 "systemctl --user" calls
lacks purenonapp8444 "sudo tailscale serve" calls

# R3-F2 (ER-B10-R3-2): --headless-seat + foreign unit retained MCP_DIRECT_BIND_PORT=9443 + serve :9443 conflict fails pre-mutation.
mkdir -p "$T/foreign9443/home/.config/systemd/user"
printf '[Service]\nExecStart=/foreign\nEnvironment=MCP_DIRECT_BIND_PORT=9443\n' >"$T/foreign9443/home/.config/systemd/user/oab-computer.service"
export STUB_SERVE_JSON='{"Web":{"node.example.ts.net:9443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:3000"}}}}}'
run_rc foreign9443 1 --browser none --headless-seat --apply-system-changes
has foreign9443 "tailscale serve is holding :9443" err
[ ! -e "$T/foreign9443/home/.config/systemd/user/oab-seat.service" ] || fail "foreign9443: seat unit written despite :9443 conflict"
[ ! -e "$T/foreign9443/home/.local/oab-computer/oab-computer" ] || fail "foreign9443: binary written despite :9443 conflict"
[ ! -e "$T/foreign9443/home/.config/systemd/user/oab-computer.service.proposed" ] || fail "foreign9443: proposed unit written despite :9443 conflict"

# R3-F1 (ER-B10-R3-1): stub sudo failing serve off (exit 3) aborts before daemon enable/restart & never prints 'already removed'.
mkdir -p "$T/serveofffail/home/.config/systemd/user" "$T/serveofffail/home/.local/oab-computer"
printf '# oab-computer-installer: marker\n[Service]\nExecStart=/old\nEnvironment=BIND=127.0.0.1:8795\n' >"$T/serveofffail/home/.config/systemd/user/oab-computer.service"
printf '#!/bin/sh\necho LEGACY_BIN\n' >"$T/serveofffail/home/.local/oab-computer/oab-computer"
cp "$T/serveofffail/home/.config/systemd/user/oab-computer.service" "$T/sof_unit.orig"
cp "$T/serveofffail/home/.local/oab-computer/oab-computer" "$T/sof_bin.orig"
stub sudo 'case "$*" in *serve*off*) exit 3;; esac; exit 0'
export STUB_SERVE_JSON='{"Web":{"node.example.ts.net:8444":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8795"}}}}}'
run_rc serveofffail 1 --browser none --apply-system-changes
has serveofffail "failed to remove stale tailscale serve :8444; aborting before starting daemon" err
lacks serveofffail "systemctl --user enable --now oab-computer.service" calls
lacks serveofffail "systemctl --user restart oab-computer.service" calls
lacks serveofffail "already removed" err
cmp -s "$T/sof_unit.orig" "$T/serveofffail/home/.config/systemd/user/oab-computer.service" || fail "serveofffail: unit was not restored byte-for-byte"
cmp -s "$T/sof_bin.orig" "$T/serveofffail/home/.local/oab-computer/oab-computer" || fail "serveofffail: binary was not restored byte-for-byte"
stub sudo 'exit 0'
unset STUB_SERVE_JSON
# 6) ER-B11-3: invalid JSON from tailscale serve status fails closed before unit/daemon.
export STUB_SERVE_JSON='{not-json'
run_rc badservejson 1 --browser none
has badservejson "could not verify stale serve mappings" err
[ ! -e "$T/badservejson/home/.config/systemd/user/oab-computer.service" ] || fail "badservejson: unit written on serve status parse failure"
unset STUB_SERVE_JSON
# 7) ER-B11-7 (R2-F1): if serve status mutates to non-app-owned before removal, revalidation fails closed before daemon start.
SERVE_FIX="$T/er_b11_7_serve.json"
printf '%s' '{"Web":{"node.example.ts.net:8444":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8795"}}}}}' > "$SERVE_FIX"
stub tailscale 'case "$1 $2" in
  "status --json") echo '"'"'{"Self":{"UserID":7,"DNSName":"node.example.ts.net."},"User":{"7":{"LoginName":"ci-user"}}}'"'"';;
  "debug prefs") echo "{\"OperatorUser\":\"${STUB_OPERATOR:-}\"}";;
  "serve status") cat "'"$SERVE_FIX"'"; printf '"'"'{"Web":{"node.example.ts.net:8444":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:3000"}}}}}'"'"' > "'"$SERVE_FIX"'";;
  "ip -4") echo "100.64.0.1";;
esac
exit 0'
run_rc revalidate 1 --browser none --apply-system-changes
lacks revalidate "sudo tailscale serve" calls
lacks revalidate "systemctl --user enable --now oab-computer.service" calls
has revalidate "tailscale serve is still holding :8444" err
# R2-F6: pre-start parse_stale_serve_json failure (invalid JSON on 2nd check) fails closed before daemon-reload/start.
SERVE_BAD="$T/r2_f6_bad.json"
printf '%s' '{"Web":{"node.example.ts.net:8444":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8795"}}}}}' > "$SERVE_BAD"
stub tailscale 'case "$1 $2" in
  "status --json") echo '"'"'{"Self":{"UserID":7,"DNSName":"node.example.ts.net."},"User":{"7":{"LoginName":"ci-user"}}}'"'"';;
  "debug prefs") echo "{\"OperatorUser\":\"${STUB_OPERATOR:-}\"}";;
  "serve status") cat "'"$SERVE_BAD"'"; printf '"'"'{not-json'"'"' > "'"$SERVE_BAD"'";;
  "ip -4") echo "100.64.0.1";;
esac
exit 0'
run_rc revalfail 1 --browser none --apply-system-changes
has revalfail "could not revalidate tailscale serve status before starting daemon" err
lacks revalfail "systemctl --user enable --now oab-computer.service" calls
stub tailscale 'case "$1 $2" in
  "status --json") echo '"'"'{"Self":{"UserID":7,"DNSName":"node.example.ts.net."},"User":{"7":{"LoginName":"ci-user"}}}'"'"';;
  "debug prefs") echo "{\"OperatorUser\":\"${STUB_OPERATOR:-}\"}";;
  "serve status") [ -n "${STUB_SERVE_JSON:-}" ] && printf "%s\n" "$STUB_SERVE_JSON" || echo "{}";;
  "ip -4") echo "100.64.0.1";;
esac
exit 0'
stub curl 'printf "HTTP/2 200\r\nX-OAB-Computer: 1\r\n\r\nok\n"'

# Health check failure (F3 / R2-F12): exits 1 on non-200 OR 200 without X-OAB-Computer marker.
stub curl 'exit 22'
OAB_HEALTH_RETRIES=2 run_rc healthfail 1 --browser none
has healthfail "NOT answering on https://node.example.ts.net:8444/healthz" err
stub curl 'printf "HTTP/2 200\r\n\r\nok\n"'
OAB_HEALTH_RETRIES=2 run_rc healthnomarker 1 --browser none
has healthnomarker "NOT answering on https://node.example.ts.net:8444/healthz" err
# R4-F2: rollback harness cases:
# (1) marked unit + legacy binary + health failure -> stale :8444 serve was cleared before starting daemon,
#     and health failure restores both unit & binary byte-for-byte, daemon-reload + restart, exit 1.
stub curl 'exit 22'
mkdir -p "$T/rollbackmarked/home/.config/systemd/user" "$T/rollbackmarked/home/.local/oab-computer"
printf '# oab-computer-installer: marker\n[Service]\nExecStart=/old\nEnvironment=BIND=127.0.0.1:8795\n' >"$T/rollbackmarked/home/.config/systemd/user/oab-computer.service"
printf '#!/bin/sh\necho LEGACY_BIN\n' >"$T/rollbackmarked/home/.local/oab-computer/oab-computer"
cp "$T/rollbackmarked/home/.config/systemd/user/oab-computer.service" "$T/rb_unit.orig"
cp "$T/rollbackmarked/home/.local/oab-computer/oab-computer" "$T/rb_bin.orig"
export STUB_SERVE_JSON='{"Web":{"node.example.ts.net:8444":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8795"}}}}}'
OAB_HEALTH_RETRIES=2 run_rc rollbackmarked 1 --browser none --apply-system-changes
unset STUB_SERVE_JSON
cmp -s "$T/rb_unit.orig" "$T/rollbackmarked/home/.config/systemd/user/oab-computer.service" || fail "rollbackmarked: unit was not restored byte-for-byte"
cmp -s "$T/rb_bin.orig" "$T/rollbackmarked/home/.local/oab-computer/oab-computer" || fail "rollbackmarked: binary was not restored byte-for-byte"
has rollbackmarked "systemctl --user daemon-reload" calls
has rollbackmarked "systemctl --user restart oab-computer.service" calls
has rollbackmarked "sudo tailscale serve --https=8444 --set-path=/ off" calls
has rollbackmarked "rolled back oab-computer binary and unit" err
has rollbackmarked "pre-start cleanup already removed tailscale serve on :8444" err
has rollbackmarked "sudo tailscale serve --bg --https=8444 http://127.0.0.1:8795" err
lacks rollbackmarked "legacy serve path remains active" err
# (2) foreign unit + health failure -> .service zero mutation, binary restored, no unit rollback message.
mkdir -p "$T/rollbackforeign/home/.local/oab-computer" "$T/rollbackforeign/home/.config/systemd/user"
printf '#!/bin/sh\necho foreign-bin\n' >"$T/rollbackforeign/home/.local/oab-computer/oab-computer"
chmod 755 "$T/rollbackforeign/home/.local/oab-computer/oab-computer"
cp "$T/rollbackforeign/home/.local/oab-computer/oab-computer" "$T/rbf_bin.orig"
printf '[Service]\nExecStart=/foreign\n' >"$T/rollbackforeign/home/.config/systemd/user/oab-computer.service"
cp "$T/rollbackforeign/home/.config/systemd/user/oab-computer.service" "$T/rbf_unit.orig"
STUB_ACTIVE="oab-computer.service" OAB_HEALTH_RETRIES=2 run_rc rollbackforeign 1 --browser none
cmp -s "$T/rbf_unit.orig" "$T/rollbackforeign/home/.config/systemd/user/oab-computer.service" || fail "rollbackforeign: foreign unit mutated"
cmp -s "$T/rbf_bin.orig" "$T/rollbackforeign/home/.local/oab-computer/oab-computer" || fail "rollbackforeign: binary not restored"
lacks rollbackforeign "rolled back" err
# (3) INSTANCE_UNIT_LIVE=1 -> no backup/rollback, old unit untouched.
mkdir -p "$T/instlive/home/.config/systemd/user"
printf '[Service]\nExecStart=/old11\n' >"$T/instlive/home/.config/systemd/user/oab-instance-mcp.service"
cp "$T/instlive/home/.config/systemd/user/oab-instance-mcp.service" "$T/instlive.orig"
STUB_ACTIVE="oab-instance-mcp.service" run instlive --browser none
cmp -s "$T/instlive.orig" "$T/instlive/home/.config/systemd/user/oab-instance-mcp.service" || fail "instlive: old unit mutated"
lacks instlive "rolled back" err
stub curl 'printf "HTTP/2 200\r\nX-OAB-Computer: 1\r\n\r\nok\n"'

# A direct-mode apply run grants the unprivileged user Tailscale operator access for certificate
# renewal, but never installs a serve mapping.
run applydirect --browser none --apply-system-changes
has applydirect "running: sudo tailscale set --operator=$(id -un)" out
has applydirect "sudo tailscale set --operator=$(id -un)" calls
lacks applydirect "sudo tailscale serve" calls
STUB_OPERATOR=$(id -un) run operatoryes --browser none
lacks operatoryes "tailscale set --operator" out

# 6. --apply-system-changes: every printed root command runs through sudo, the preflight's actions
# before the install, linger and tailscale serve after it. The preflight is run again after them.
# The AppArmor action has the shape the binary prints (a printf | sudo tee pipeline, then the load)
# and the per-user profile name with the hash of the install path (preflight.rs apparmor_name), not
# the bare `oab-computer-chromium`. The stub answers through printf %b, so a backslash that must
# survive is doubled and a tab is a backslash-t.
BS=$'\\'
AA=oab-computer-chromium-9f3a1c2e
ACT="printf '%s${BS}${BS}n' 'abi <abi/4.0>,' 'include <tunables/global>' 'profile $AA /home/ci/.local/share/oab-computer/playwright/*/chromium/**/chrome flags=(unconfined) {' '  userns,' '}' | sudo tee /etc/apparmor.d/$AA >/dev/null && sudo apparmor_parser -r /etc/apparmor.d/$AA${BS}tprofile for your own data path"
STUB_ROOT_ACTIONS="$ACT" STUB_NOFONTS=1 STUB_LINGER=no run apply --browser managed --apply-system-changes
has apply "running: printf" out
has apply "sudo tee /etc/apparmor.d/$AA" calls
has apply "sudo apparmor_parser -r /etc/apparmor.d/$AA" calls
has apply "running: sudo loginctl enable-linger" out
has apply "running: sudo tailscale set --operator=$(id -un)" out
has apply "running: sudo apt-get install -y fonts-dejavu-core" out
op=$(line_of apply "sudo tailscale set --operator"); a=$(line_of apply "sudo apparmor_parser -r /etc/apparmor.d/$AA"); i=$(line_of apply "oab-computer browser install"); l=$(line_of apply "sudo loginctl enable-linger")
if ! { [ -n "$op" ] && [ -n "$a" ] && [ -n "$i" ] && [ -n "$l" ] && [ "$op" -lt "$a" ] && [ "$a" -lt "$i" ] && [ "$i" -lt "$l" ]; }; then fail "apply: order is not operator, apparmor, install, linger ($op $a $i $l)"; fi
n=$(grep -c '^oab-computer browser preflight$' "$T/apply/calls" || true)
[ "$n" = 2 ] || fail "apply: wanted the preflight twice (before and after the root actions), saw $n"
# Without the flag the same actions are printed and no sudo call is made, and the install still runs.
STUB_ROOT_ACTIONS="$ACT" STUB_NOFONTS=1 run printed --browser managed
has printed "sudo apparmor_parser -r /etc/apparmor.d/$AA" out
has printed "sudo apt-get install -y fonts-dejavu-core" out
has printed "NOT run" out
no_root_ran printed
[ -n "$(line_of printed "oab-computer browser install")" ] || fail "printed: the install did not run"
# --apply-browser-root-actions: runs only the browser preflight root actions (AppArmor / libraries)
# even when tailscale operator, fonts, and linger are queued, printing the unrun system actions (#218).
STUB_OPERATOR="" STUB_ROOT_ACTIONS="$ACT" STUB_NOFONTS=1 STUB_LINGER=no run applybrowser --browser managed --apply-browser-root-actions
has applybrowser "root actions (--apply-browser-root-actions):" out
has applybrowser "sudo tee /etc/apparmor.d/$AA" calls
has applybrowser "sudo apparmor_parser -r /etc/apparmor.d/$AA" calls
lacks applybrowser "sudo tailscale set --operator" calls
lacks applybrowser "sudo tailscale serve" calls
lacks applybrowser "sudo loginctl enable-linger" calls
lacks applybrowser "sudo apt-get install -y fonts-dejavu-core" calls
has applybrowser "NOT run" out
has applybrowser "sudo tailscale set --operator" out
ab=$(line_of applybrowser "sudo apparmor_parser -r /etc/apparmor.d/$AA"); ib=$(line_of applybrowser "oab-computer browser install")
if ! { [ -n "$ab" ] && [ -n "$ib" ] && [ "$ab" -lt "$ib" ]; }; then fail "applybrowser: apparmor did not run before install ($ab $ib)"; fi
nb=$(grep -c '^oab-computer browser preflight$' "$T/applybrowser/calls" || true)
[ "$nb" = 2 ] || fail "applybrowser: wanted preflight twice, saw $nb"
# Stale app-owned tailscale serve mapping still blocks even with --apply-browser-root-actions (requires --apply-system-changes).
STUB_SERVE_JSON='{"TCP":{"8444":{"HTTPS":true}},"Web":{"node.example.ts.net:8444":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8795"}}}}}' \
  STUB_ROOT_ACTIONS="$ACT" run_rc applybrowser_serve 1 --browser managed --apply-browser-root-actions
lacks applybrowser_serve "sudo tailscale serve" calls
# Passing both --apply-system-changes and --apply-browser-root-actions runs the full set; repeating --apply-browser-root-actions is idempotent.
STUB_OPERATOR="" STUB_ROOT_ACTIONS="$ACT" STUB_NOFONTS=1 STUB_LINGER=no run applyboth --browser managed --apply-system-changes --apply-browser-root-actions
has applyboth "sudo tailscale set --operator" calls
has applyboth "sudo apparmor_parser -r /etc/apparmor.d/$AA" calls
has applyboth "sudo apt-get install -y fonts-dejavu-core" calls
has applyboth "sudo loginctl enable-linger" calls
STUB_OPERATOR="" STUB_ROOT_ACTIONS="$ACT" STUB_NOFONTS=1 STUB_LINGER=no run applybrowser_repeat --browser managed --apply-browser-root-actions --apply-browser-root-actions
has applybrowser_repeat "sudo apparmor_parser -r /etc/apparmor.d/$AA" calls
lacks applybrowser_repeat "sudo tailscale set --operator" calls
# Under --apply-browser-root-actions, browser install failure exits 1 without the misleading rerun-with-flag hint.
STUB_ROOT_ACTIONS="$ACT" STUB_INSTALL_RC=1 run_rc applybrowser_fail 1 --browser managed --apply-browser-root-actions
lacks applybrowser_fail "or re-run with --apply-system-changes or --apply-browser-root-actions" out
# No root action is handed to a shell (#132): a plain command runs as argv, the AppArmor pipeline runs
# only in its exact shape, and anything else is printed as refused, not run, and fails the install.
# Each command below would, run by `sh -c`, create a file, expand a glob or run a substitution.
BAD1="sudo true; touch $T/pwned-semicolon"
BAD2="sudo echo \$(touch $T/pwned-subst)"
BAD3="sudo echo 'quoted' $T/pwned-quote"
BAD4="sudo echo *"
BAD5="sudo true && touch $T/pwned-and"
BAD6="printf '%s${BS}${BS}n' 'x' | sudo tee /etc/apparmor.d/$AA >/dev/null && sudo apparmor_parser -r /etc/apparmor.d/other; touch $T/pwned-aa"
BAD7="printf '%s${BS}${BS}n' 'x' | sudo tee /etc/apparmor.d/$AA >/dev/null && sudo apparmor_parser -r /etc/apparmor.d/other"
BADS="${BAD1}${BS}tr1${BS}n${BAD2}${BS}tr2${BS}n${BAD3}${BS}tr3${BS}n${BAD4}${BS}tr4${BS}n${BAD5}${BS}tr5${BS}n${BAD6}${BS}tr6${BS}n${BAD7}${BS}tr7${BS}nsudo true${BS}tthe plain one still runs"
STUB_ROOT_ACTIONS="$BADS" run_rc refused 1 --browser managed --apply-system-changes
for f in semicolon subst quote and aa; do
  [ ! -e "$T/pwned-$f" ] || fail "refused: a shell ran the command that creates pwned-$f"
done
n=$(grep -c 'refused: not a plain command' "$T/refused/err" || true)
[ "$n" = 7 ] || fail "refused: wanted 7 refusals, saw $n"
has refused "failed (exit 126)" err
# The plain command ran, none of the others reached sudo, and the install still ran.
[ -n "$(line_of refused "sudo true")" ] || fail "refused: the plain root action did not run"
if grep -qE 'touch|pwned|echo' "$T/refused/calls"; then fail "refused: a refused command reached sudo"; fi
[ -n "$(line_of refused "oab-computer browser install")" ] || fail "refused: the install did not run after the refusals"
# Argv form: every argument is its own word.
cat >"$STUBS/sudo" <<'EOS'
#!/bin/bash
{ printf 'sudo'; for a in "$@"; do printf ' [%s]' "$a"; done; printf '\n'; } >>"$STUB_LOG"
exit 0
EOS
chmod 755 "$STUBS/sudo"
STUB_ROOT_ACTIONS="sudo apt-get install -y pkg-a pkg-b${BS}twhy" run argv --browser managed --apply-system-changes
has argv "sudo [apt-get] [install] [-y] [pkg-a] [pkg-b]" calls
stub sudo 'exit 0'
# A failing root action does not stop the rest, and the exit status says so.
cat >"$STUBS/sudo" <<'EOS'
#!/bin/bash
echo "sudo $*" >>"$STUB_LOG"
case "$*" in *enable-linger*) exit 3;; esac
exit 0
EOS
run_rc applyfail 1 --browser none --apply-system-changes
has applyfail "failed (exit 3): sudo loginctl enable-linger" err
[ -n "$(line_of applyfail "sudo tailscale set --operator")" ] || fail "applyfail: operator action did not run"
stub sudo 'exit 0'

# 7. The prompt: default yes, and no. A terminal comes from script(1) when it is installed.
if command -v script >/dev/null; then
  cat >"$T/wrap.sh" <<EOF
#!/bin/bash
cd "$PKG" && HOME="\$WRAP_HOME" PATH="$STUBS:\$PATH" STUB_LOG="$LOG" ./install-linux.sh --allow-login ci-user
EOF
  chmod 755 "$T/wrap.sh"
  for ans in yes no; do
    mkdir -p "$T/ask-$ans/home"; : >"$LOG"
    if [ "$ans" = yes ]; then input=$'\n'; else input=$'n\n'; fi
    printf '%s' "$input" | WRAP_HOME="$T/ask-$ans/home" timeout 60 script -qec "$T/wrap.sh" /dev/null >"$T/ask-$ans/out" 2>&1 || fail "ask-$ans: installer exited non-zero"
    cp "$LOG" "$T/ask-$ans/calls"
    has "ask-$ans" "Download and install the browser now? [Y/n]" out
    has "ask-$ans" "STUB PLAN TEXT" out
  done
  [ -n "$(line_of ask-yes "oab-computer browser install")" ] || fail "ask-yes: the default did not install"
  [ -z "$(line_of ask-no "oab-computer browser install")" ] || fail "ask-no: no still installed"
  has ask-no "To install the browser later" out
else
  echo "note: script(1) not installed; skipped the interactive prompt case"
fi

# 8. A failing browser install after --browser managed: exit 1, and the unit and the token stay.
STUB_INSTALL_RC=1 run_rc instfail 1 --browser managed
expect instfail oab-computer.service ci-user 8795
[ -s "$T/instfail/home/.config/oab-computer/token" ] || fail "instfail: token missing"
has instfail "install failed" err
lacks instfail "Sign in once" out
# The same failure when the browser was not asked for does not change the exit status.
STUB_INSTALL_RC=1 run notasked

# 9. Three host shapes on upgrade: old units, drop-ins and old unit lines are never touched.
UNITD() { echo "$T/$1/home/.config/systemd/user"; }
# 9a. Class N: the new-style browser unit is active and the daemon unit carries the MCP_UPSTREAM line.
mkdir -p "$(UNITD classn)"
printf '[Service]\nExecStart=/old/pw-mcp.sh\n' >"$(UNITD classn)/oab-computer-pw-mcp.service"
printf '[Service]\nExecStart=/old/oab-computer\nEnvironment=MCP_UPSTREAM=browser=http://127.0.0.1:8794/mcp\n' >"$(UNITD classn)/oab-computer.service"
cp "$(UNITD classn)/oab-computer-pw-mcp.service" "$T/classn.pw"; cp "$(UNITD classn)/oab-computer.service" "$T/classn.d"
STUB_ACTIVE="oab-computer-pw-mcp.service" run classn --browser none
cmp -s "$T/classn.pw" "$(UNITD classn)/oab-computer-pw-mcp.service" || fail "classn: the old browser unit changed"
cmp -s "$T/classn.d" "$(UNITD classn)/oab-computer.service" || fail "classn: the daemon unit with the upstream line was rewritten"
has classn "systemctl --user disable --now oab-computer-pw-mcp.service" err
has classn "8794" err
has classn "MCP_UPSTREAM" err
lacks_rm classn err
if grep -qE 'systemctl --user (disable|stop|mask|kill)' "$T/classn/calls"; then fail "classn: the installer disabled, stopped or removed something"; fi
# 9b. Class O: the old unit plus an upstream drop-in. The daemon unit is written without the line and the drop-in is untouched.
mkdir -p "$(UNITD classo)/oab-computer.service.d" "$(UNITD classo)/oab-instance-mcp.service.d"
printf '[Service]\nExecStart=/old/pw-mcp\n' >"$(UNITD classo)/oab-pw-mcp.service"
printf '[Service]\nEnvironment=MCP_UPSTREAM=browser=http://127.0.0.1:8794/mcp\n' >"$(UNITD classo)/oab-computer.service.d/upstream.conf"
printf '[Service]\nEnvironment=MCP_UPSTREAM=browser=http://127.0.0.1:8794/mcp\n' >"$(UNITD classo)/oab-instance-mcp.service.d/upstream.conf"
for f in oab-pw-mcp.service oab-computer.service.d/upstream.conf oab-instance-mcp.service.d/upstream.conf; do cp "$(UNITD classo)/$f" "$T/classo.$(basename "$f")$(dirname "$f" | tr / _)"; done
STUB_ACTIVE="oab-pw-mcp.service" run classo --browser none
expect classo oab-computer.service ci-user 8795
for f in oab-pw-mcp.service oab-computer.service.d/upstream.conf oab-instance-mcp.service.d/upstream.conf; do
  cmp -s "$T/classo.$(basename "$f")$(dirname "$f" | tr / _)" "$(UNITD classo)/$f" || fail "classo: $f changed"
done
has classo "systemctl --user disable --now oab-pw-mcp.service" err
has classo "upstream.conf" err
lacks_rm classo err
if grep -qE 'systemctl --user (disable|stop|mask|kill)' "$T/classo/calls"; then fail "classo: the installer disabled, stopped or removed something"; fi
# 9c. The 0.11 unit on port 8795 keeps its warning and the daemon is not probed.
STUB_ACTIVE="oab-instance-mcp.service" run class11 --browser none
has class11 "disable --now oab-instance-mcp.service" err
has class11 "daemon: not started and not checked" err
has class11 "NOT enable, start or restart" err
if grep -qE 'systemctl --user (enable|restart|start)' "$T/class11/calls"; then fail "class11: oab-computer.service was enabled or restarted while the old unit is live"; fi
[ -f "$(UNITD class11)/oab-computer.service" ] || fail "class11: the new unit was not written"
# The same with the browser installed: the post-install restart is skipped too.
STUB_ACTIVE="oab-instance-mcp.service" run class11b --browser managed
if grep -qE 'systemctl --user (enable|restart|start)' "$T/class11b/calls"; then fail "class11b: oab-computer.service was enabled or restarted after the browser install"; fi
# 9d. Ownership (D5): a unit without the installer's marker is left byte for byte, even when it has
# a quoted MCP_UPSTREAM or none; the unit this run would write is put beside it. A marked unit is rewritten.
for shape in plain quoted; do
  mkdir -p "$(UNITD own$shape)"
  if [ "$shape" = quoted ]; then printf '[Service]\nExecStart=/mine\nEnvironment="MCP_UPSTREAM=browser=http://127.0.0.1:8794/mcp"\n' >"$(UNITD own$shape)/oab-computer.service"
  else printf '[Service]\nExecStart=/mine\n' >"$(UNITD own$shape)/oab-computer.service"; fi
  cp "$(UNITD own$shape)/oab-computer.service" "$T/own$shape.orig"
  run own$shape --browser none
  cmp -s "$T/own$shape.orig" "$(UNITD own$shape)/oab-computer.service" || fail "own$shape: an unmarked unit was rewritten"
  [ -f "$(UNITD own$shape)/oab-computer.service.proposed" ] || fail "own$shape: no .proposed unit was written"
  has own$shape "was not written by this installer" err
  if compgen -G "$(UNITD own$shape)/*.bak-*" >/dev/null; then fail "own$shape: a backup copy was made"; fi
done
has ownquoted "MCP_UPSTREAM" err
# An unmarked daemon unit that is not running is never enabled or started.
if grep -qE 'systemctl --user (enable|start|restart).* oab-computer.service' "$T/ownplain/calls"; then fail "ownplain: an unowned, stopped daemon unit was enabled or started"; fi
has ownplain "was not enabled or started" err
run ownmarked --browser none
run ownmarked --browser none --serve-port 9443
grep -q 'MCP_DIRECT_BIND_PORT=9443' "$(UNITD ownmarked)/oab-computer.service" || fail "ownmarked: a unit with the marker was not rewritten"

# 9e. An unmarked oab-seat.service is left byte for byte, and a kept daemon unit's direct port drives the
# health check (not --serve-port).
mkdir -p "$(UNITD ownseat)"
printf '[Service]\nExecStart=/my/sway\n' >"$(UNITD ownseat)/oab-seat.service"
cp "$(UNITD ownseat)/oab-seat.service" "$T/ownseat.orig"
run ownseat --browser none --headless-seat
cmp -s "$T/ownseat.orig" "$(UNITD ownseat)/oab-seat.service" || fail "ownseat: an unmarked seat unit was rewritten"
[ -f "$(UNITD ownseat)/oab-seat.service.proposed" ] || fail "ownseat: no .proposed seat unit"
has ownseat "oab-seat.service was not written by this installer" err
if grep -qE 'systemctl --user (enable|restart|start).* oab-seat.service' "$T/ownseat/calls"; then fail "ownseat: an unowned seat unit was enabled or started"; fi
run ownmarked2 --browser none --headless-seat
run ownmarked2 --browser none --headless-seat
expect ownmarked2 oab-seat.service ci-user 8795
mkdir -p "$(UNITD ownport)"
printf '[Service]\nExecStart=/mine\nEnvironment=MCP_DIRECT_BIND_PORT=9443\n' >"$(UNITD ownport)/oab-computer.service"
STUB_ACTIVE="oab-computer.service" run ownport --browser none --serve-port 8444 --apply-system-changes
grep -qF "https://node.example.ts.net:9443/healthz" "$T/ownport/calls" || fail "ownport: kept unit direct port 9443 was not probed"

# 10. The generated docs table lists the installer's flags, no more and no fewer.
doc="$HERE/../docs/linux-setup.md"
if [ -f "$doc" ]; then
  want_flags="$(awk '/BEGIN GENERATED: linux-flags-env/,/END GENERATED: linux-flags-env/' "$doc" \
    | grep '^| `scripts/install-linux.sh`' | sed -E 's/^\| [^|]*\| `(--[a-z-]+)[ `].*/\1/' | sort)"
  have_flags="$(grep -E '^[[:space:]]+--[a-z-]+\)' "$HERE/install-linux.sh" | sed -E 's/^[[:space:]]+(--[a-z-]+)\).*/\1/' | sort)"
  [ -n "$want_flags" ] || fail "docs: no installer rows between the GENERATED markers of docs/linux-setup.md"
  [ "$want_flags" = "$have_flags" ] || { diff <(echo "$want_flags") <(echo "$have_flags") >&2 || true; fail "docs: the flags table and install-linux.sh disagree"; }
else
  fail "docs/linux-setup.md not found"
fi

# 11. systemd's own parser. The seat unit is skipped: its ExecStart (/usr/bin/sway) is not
# installed here, and verify rejects a missing executable.
if command -v systemd-analyze >/dev/null; then
  mkdir -p "$T/rt"; chmod 700 "$T/rt"   # a private runtime dir: verify never needs the real user manager
  for name in directdefault managed; do
    if ! out="$(HOME="$T/$name/home" XDG_RUNTIME_DIR="$T/rt" systemd-analyze --user verify "$T/$name/home/.config/systemd/user/oab-computer.service" 2>&1)" || [ -n "$out" ]; then
      echo "$out" >&2; fail "$name: systemd-analyze verify"
    fi
  done
else
  echo "note: systemd-analyze not installed; skipped verify"
fi

[ "$FAIL" = 0 ] || exit 1
echo "install-linux.sh units: ok"
