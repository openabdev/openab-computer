#!/bin/bash
# Install the Linux hands node from a release tarball (run ON the target, as the desktop user).
#
#   V=<release version, a release after 0.12.0>; A=$(dpkg --print-architecture)   # arm64 | amd64
#   curl -fsSL "https://github.com/openabdev/openab-computer/releases/download/v$V/oab-computer-$V-linux-$A.tar.gz" | tar xz
#   cd oab-computer-$V-linux-$A && ./install-linux.sh [--allow-login you@example.com] [--browser managed|none] [--headless-seat]
#
# Installs the binary and the daemon unit under your home, generates or keeps the bearer token and
# detects the Tailscale login. The browser (Playwright and Chromium) is a separate step the binary
# itself performs, `oab-computer browser install`: this script shows what it downloads
# (`oab-computer browser plan`) and asks first. It writes no browser unit and no MCP_UPSTREAM line.
# Idempotent. Full walkthrough: docs/linux-setup.md.
#
# --browser managed|none  managed: download and install the pinned browser after showing what it
#                         downloads, with no question (the flag is the consent); none: skip it.
#                         Without either flag, a terminal gets the question [Y/n] and no terminal
#                         means nothing is downloaded.
# --no-browser            same as --browser none (kept for existing automation)
# --yes                   agree to the browser download without asking. Runs no root action.
# --access-mode direct    direct-only: the daemon binds the tailnet address and terminates TLS itself
#                         on port 8444 (`serve` mode was removed; passing `serve` exits 64).
# --apply-system-changes  run the root actions this script prints, each with sudo (linger,
#                         `tailscale set --operator`, removing stale `tailscale serve` mappings,
#                         the AppArmor profile, missing libraries, fonts).
#                         Without either apply flag they are only printed. Nothing here runs sudo by itself.
# --apply-browser-root-actions
#                         run only the browser preflight root actions (AppArmor profile, missing
#                         libraries) with sudo before `browser install`, without running
#                         `tailscale serve`, `tailscale set --operator`, `loginctl enable-linger`,
#                         or font installs. Passing both --apply-system-changes and
#                         --apply-browser-root-actions runs the full set. Stale app-owned
#                         `tailscale serve` mappings still block earlier unless
#                         --apply-system-changes is passed.
# --headless-seat         for a server install with no desktop (Ubuntu Server, a mini PC in a
#                         closet): needs sway already installed (apt-get install sway; exit 78
#                         if missing) and runs it headless (one 1920x1080 virtual output) as
#                         user unit oab-seat.service. Boxes that already run a wlroots desktop
#                         (Raspberry Pi OS labwc, sway) do not need it.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
BASE="$HOME/.local/oab-computer"
CFG="$HOME/.config/oab-computer"
UNITS="$HOME/.config/systemd/user"
# Deprecation shim: accept --access-mode direct and reject serve with exit 64.
ALLOW_LOGIN=""; BROWSER_MODE=""; NO_BROWSER=0; YES=0; APPLY=0; APPLY_BROWSER_ROOT=0; SERVE_PORT=8444; HEADLESS_SEAT=0; ACCESS_MODE=direct
USER="${USER:-$(id -un)}"

usage_err() { echo "install-linux.sh: $*" >&2; exit 64; }
val() { [ "$1" -ge 2 ] || usage_err "$2 needs a value"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --allow-login) val $# "$1"; ALLOW_LOGIN="$2"; shift 2;;
    --browser) val $# "$1"; BROWSER_MODE="$2"; shift 2;;
    --no-browser) NO_BROWSER=1; shift;;
    --yes) YES=1; shift;;
    --apply-system-changes) APPLY=1; shift;;
    --apply-browser-root-actions) APPLY_BROWSER_ROOT=1; shift;;
    --access-mode) val $# "$1"; ACCESS_MODE="$2"; shift 2;;
    --headless-seat) HEADLESS_SEAT=1; shift;;   # no desktop on this box: run a headless sway as the seat
    --serve-port) val $# "$1"; SERVE_PORT="$2"; shift 2;;
    *) echo "unknown arg: $1" >&2; exit 64;;
  esac
done
case "$BROWSER_MODE" in ""|managed|none) ;; *) usage_err "--browser takes managed or none, not '$BROWSER_MODE'";; esac
case "$ACCESS_MODE" in
  direct) ;;
  serve) usage_err "--access-mode serve was removed; oab-computer is direct-only on tailnet port $SERVE_PORT (see docs/linux-setup.md)";;
  *) usage_err "--access-mode only supports direct, not '$ACCESS_MODE'";;
esac
[ "$NO_BROWSER" = 0 ] || [ "$BROWSER_MODE" != managed ] || usage_err "--no-browser and --browser managed contradict each other"
[ "$NO_BROWSER" = 0 ] || [ "$YES" = 0 ] || usage_err "--no-browser and --yes contradict each other"
[ "$BROWSER_MODE" != none ] || [ "$YES" = 0 ] || usage_err "--browser none and --yes contradict each other"
[ "$NO_BROWSER" = 0 ] || BROWSER_MODE=none
# These values are written into unit files and shell commands: digits and a plain login only.
valid_port() {
  case "$1" in ""|*[!0-9]*) return 1;; esac
  [ "${#1}" -le 5 ] && [ "$((10#$1))" -ge 1 ] && [ "$((10#$1))" -le 65535 ]
}
case "$SERVE_PORT" in ""|*[!0-9]*) usage_err "--serve-port takes a number";; esac
valid_port "$SERVE_PORT" || usage_err "--serve-port takes a port number from 1 to 65535"
case "$ALLOW_LOGIN" in *[[:space:]]*|*[\"\'\\\$\`]*) usage_err "--allow-login must not contain spaces or quotes";; esac
case "$USER" in *[!A-Za-z0-9_.-]*|"") usage_err "unexpected user name '$USER'";; esac

need() { command -v "$1" >/dev/null || { echo "missing: $1 (apt-get install $2)" >&2; exit 78; }; }
need tailscale tailscale; need grim grim; need wtype wtype; need python3 python3
[ "$(id -u)" != 0 ] || { echo "run as the desktop user, not root" >&2; exit 64; }

# ---- root actions: collected with a scope (system|browser), printed with their reason, run only
#      when enabled (--apply-system-changes runs all; --apply-browser-root-actions runs browser) ----
ROOT_CMDS=(); ROOT_WHY=(); ROOT_SCOPE=(); ROOT_FAILED=0
want_root() { ROOT_CMDS+=("$1"); ROOT_WHY+=("$2"); ROOT_SCOPE+=("${3:-system}"); }
# flush_root [scope]: print/run pending root actions for the given scope (`all` or `browser`).
# With --apply-system-changes, runs everything regardless of scope. With --apply-browser-root-actions
# only, `flush_root browser` runs only `browser`-scoped actions and retains `system`-scoped actions
# in the queue so they are still printed as NOT run at the end. Sets ROOT_RAN=1 when something ran.
ROOT_RAN=0
# run_root CMD: runs one root action without handing it to a shell, or refuses it (#132). The
# commands come from this script and from the installer's own binary, so this is not a trust
# boundary, but nothing needs a shell to interpret them: a plain command is split on spaces and run
# as argv, and the one command that is a pipeline, the AppArmor profile load the preflight prints, is
# run through `sh -c` only when it matches that exact shape (quoted profile lines, the same
# /etc/apparmor.d file named twice). Anything else is refused, printed, and counted as failed.
ROOT_PLAIN_RE='^[A-Za-z0-9 _./:=@%+,-]+$'
ROOT_AA_LINE="'[A-Za-z0-9 _./<>,*{}=()@+-]*'"
ROOT_AA_RE="^printf '%s\\\\n'( ${ROOT_AA_LINE})+ [|] sudo tee (/etc/apparmor[.]d/[A-Za-z0-9_.-]+) >/dev/null && sudo apparmor_parser -r (/etc/apparmor[.]d/[A-Za-z0-9_.-]+)\$"
run_root() {
  local cmd="$1" argv=()
  if [[ $cmd =~ $ROOT_PLAIN_RE ]]; then
    read -r -a argv <<<"$cmd"
    "${argv[@]}"
    return
  fi
  if [[ $cmd =~ $ROOT_AA_RE ]] && [ "${BASH_REMATCH[2]}" = "${BASH_REMATCH[3]}" ]; then
    sh -c "$cmd"
    return
  fi
  echo "  refused: not a plain command, and not the AppArmor profile load: $cmd" >&2
  return 126
}

# Inspect pre-existing tailscale serve mappings BEFORE any file/unit/daemon mutation (R2-F2, R2-F4, R2-F5, R2-F7, R3-S1, R3-F4).
# Fails closed if `tailscale serve status --json` fails or emits invalid JSON.
# Only the historical :8444 tailnet-only `/` handler targeting a known app loopback port (8795, or a
# marked installer unit's BIND=127.0.0.1:<port>) is app-owned; unrelated ports, Funnel, subpaths,
# TCP, or Services mappings are left untouched with a warning. Same-port sibling handlers (e.g.
# /grafana) are preserved via `--set-path=/ off`.
APP_OWNED_SERVE_PORTS=()
SERVE_REMOVED_PORTS=()
LEGACY_UNIT_BIND_OFF=0
LEGACY_LOOPBACK_PORTS="8795"
EFFECTIVE_SERVE_PORT="$SERVE_PORT"

compute_legacy_loopback_ports() {
  local kept_bind kept_direct
  if [ -f "$UNITS/oab-computer.service" ]; then
    if grep -qiE '^Environment="?BIND=off"?$' "$UNITS/oab-computer.service"; then
      LEGACY_UNIT_BIND_OFF=1
    elif grep -qF '# oab-computer-installer:' "$UNITS/oab-computer.service"; then
      kept_bind="$(sed -nE 's/^Environment="?BIND=127\.0\.0\.1:([0-9]+)"?$/\1/p' "$UNITS/oab-computer.service" | tail -1)"
      if [ -n "$kept_bind" ] && [ "$kept_bind" != "8795" ]; then
        LEGACY_LOOPBACK_PORTS="8795,$kept_bind"
      fi
    else
      kept_direct="$(sed -n 's/^Environment=MCP_DIRECT_BIND_PORT=\([0-9][0-9]*\)$/\1/p' "$UNITS/oab-computer.service" | tail -1)"
      if [ -n "$kept_direct" ]; then
        EFFECTIVE_SERVE_PORT="$kept_direct"
      fi
    fi
  fi
}

parse_stale_serve_json() {
  local serve_json
  if ! serve_json="$(tailscale serve status --json 2>/dev/null)"; then
    echo "install: ERROR: could not verify stale serve mappings (tailscale serve status failed)" >&2
    return 1
  fi
  printf '%s' "$serve_json" | python3 -c '
import sys, json, re
legacy = set(sys.argv[1].split(","))
serve_port = sys.argv[2]
try:
    d = json.load(sys.stdin)
except Exception as e:
    sys.stderr.write(f"invalid JSON from tailscale serve status: {e}\n")
    sys.exit(2)
if not isinstance(d, dict):
    sys.exit(2)
loop_re = re.compile(r"^(?:https?|tcp)://(127\.0\.0\.1|localhost|\[::1\]):(\d+)/?$")
any_loop_re = re.compile(r"(127\.0\.0\.1|localhost|\[::1\])")
funnel_map = d.get("AllowFunnel") or {}
for host, entry in (d.get("Web") or {}).items():
    if not isinstance(entry, dict):
        continue
    handlers = entry.get("Handlers") or {}
    is_funnel = bool(funnel_map.get(host))
    m_port = re.search(r":(\d+)$", host)
    port = m_port.group(1) if m_port else ""
    for path, h in handlers.items():
        proxy = (h.get("Proxy") or "").strip() if isinstance(h, dict) else ""
        if (not is_funnel) and port == serve_port and path == "/":
            m_tgt = loop_re.match(proxy)
            if m_tgt and m_tgt.group(2) in legacy:
                print(f"APP\t{port}")
                continue
        if port == serve_port:
            print(f"BLOCK\tWeb {host} {path} -> {proxy} (funnel={is_funnel})")
        elif any_loop_re.search(proxy):
            print(f"WARN\tWeb {host} {path} -> {proxy} (funnel={is_funnel})")
for p, entry in (d.get("TCP") or {}).items():
    s = json.dumps(entry)
    if str(p) == serve_port and entry != {"HTTPS": True}:
        print(f"BLOCK\tTCP :{p} -> {s}")
    elif any_loop_re.search(s):
        print(f"WARN\tTCP :{p} -> {s}")
for svc, entry in (d.get("Services") or {}).items():
    s = json.dumps(entry)
    if any_loop_re.search(s):
        print(f"WARN\tServices {svc} -> {s}")
' "$LEGACY_LOOPBACK_PORTS" "$EFFECTIVE_SERVE_PORT"
}

inspect_stale_serve() {
  local parsed kind val blocked=0
  compute_legacy_loopback_ports
  if ! parsed="$(parse_stale_serve_json)"; then
    echo "install: ERROR: could not verify stale serve mappings (invalid JSON)" >&2
    exit 1
  fi
  while IFS=$'\t' read -r kind val; do
    [ -n "$kind" ] || continue
    case "$kind" in
      APP) APP_OWNED_SERVE_PORTS+=("$val") ;;
      BLOCK)
        echo "install: ERROR: tailscale serve is holding :$EFFECTIVE_SERVE_PORT ($val); remove or move it before installing (e.g. sudo tailscale serve --https=$EFFECTIVE_SERVE_PORT off) or set SERVE_PORT=<other>" >&2
        blocked=1
        ;;
      WARN) echo "install: WARNING: leaving non-app-owned tailscale serve mapping untouched: $val" >&2 ;;
    esac
  done <<<"$parsed"
  if [ "$blocked" = 1 ]; then
    exit 1
  fi
  if [ "$LEGACY_UNIT_BIND_OFF" = 1 ]; then
    echo "install: note: kept unit has BIND=off (custom legacy loopback ports are no longer recorded); verify and remove any custom app serve mapping manually with sudo tailscale serve --https=<port> off" >&2
  fi
  if [ "${#APP_OWNED_SERVE_PORTS[@]}" -gt 0 ] && [ "$APPLY" = 0 ]; then
    echo "install: ERROR: stale app-owned tailscale serve mapping detected; remove it before installing or re-run with --apply-system-changes:" >&2
    for p in "${APP_OWNED_SERVE_PORTS[@]}"; do
      echo "  sudo tailscale serve --https=$p --set-path=/ off" >&2
    done
    exit 1
  fi
}
inspect_stale_serve

ensure_tailscale_operator() {
  local op
  op="$(tailscale debug prefs 2>/dev/null | python3 -c 'import sys,json; print(json.load(sys.stdin).get("OperatorUser", ""))' 2>/dev/null || true)"
  if [ "$op" != "$USER" ]; then
    want_root "sudo tailscale set --operator=$USER" "lets the unprivileged daemon fetch and renew its own tailscale HTTPS certificate"
  fi
}
flush_root() {
  local i rc scope="${1:-all}"
  [ "${#ROOT_CMDS[@]}" -gt 0 ] || return 0
  if [ "$APPLY" = 1 ]; then
    echo "root actions (--apply-system-changes):"
    for i in "${!ROOT_CMDS[@]}"; do
      echo "  running: ${ROOT_CMDS[$i]}"
      echo "    why: ${ROOT_WHY[$i]}"
      rc=0; run_root "${ROOT_CMDS[$i]}" || rc=$?
      if [ "$rc" = 0 ]; then ROOT_RAN=1; else echo "  failed (exit $rc): ${ROOT_CMDS[$i]}" >&2; ROOT_FAILED=1; fi
    done
    ROOT_CMDS=(); ROOT_WHY=(); ROOT_SCOPE=()
    return 0
  fi
  if [ "$scope" = browser ] && [ "$APPLY_BROWSER_ROOT" = 1 ]; then
    local rem_cmds=() rem_why=() rem_scope=() header_printed=0
    for i in "${!ROOT_CMDS[@]}"; do
      if [ "${ROOT_SCOPE[$i]}" = browser ]; then
        if [ "$header_printed" = 0 ]; then
          echo "root actions (--apply-browser-root-actions):"
          header_printed=1
        fi
        echo "  running: ${ROOT_CMDS[$i]}"
        echo "    why: ${ROOT_WHY[$i]}"
        rc=0; run_root "${ROOT_CMDS[$i]}" || rc=$?
        if [ "$rc" = 0 ]; then ROOT_RAN=1; else echo "  failed (exit $rc): ${ROOT_CMDS[$i]}" >&2; ROOT_FAILED=1; fi
      else
        rem_cmds+=("${ROOT_CMDS[$i]}")
        rem_why+=("${ROOT_WHY[$i]}")
        rem_scope+=("${ROOT_SCOPE[$i]}")
      fi
    done
    ROOT_CMDS=("${rem_cmds[@]+"${rem_cmds[@]}"}")
    ROOT_WHY=("${rem_why[@]+"${rem_why[@]}"}")
    ROOT_SCOPE=("${rem_scope[@]+"${rem_scope[@]}"}")
    return 0
  fi
  if [ "$scope" = browser ]; then
    return 0
  fi
  local has_browser=0
  for s in "${ROOT_SCOPE[@]}"; do
    if [ "$s" = browser ]; then has_browser=1; break; fi
  done
  if [ "$has_browser" = 1 ]; then
    echo "root actions, NOT run (add --apply-browser-root-actions for browser actions only, --apply-system-changes for all, or run them yourself):"
  else
    echo "root actions, NOT run (add --apply-system-changes to run them with sudo, or run them yourself):"
  fi
  for i in "${!ROOT_CMDS[@]}"; do
    echo "  ${ROOT_CMDS[$i]}"
    echo "    why: ${ROOT_WHY[$i]}"
  done
  ROOT_CMDS=(); ROOT_WHY=(); ROOT_SCOPE=()
}

# ---- old units: read only. This script never stops, disables, edits or deletes any of them (D5, D10).
unit_live() { systemctl --user is-active --quiet "$1" >/dev/null 2>&1 || systemctl --user is-enabled --quiet "$1" >/dev/null 2>&1; }
# A 0.11 or earlier node runs oab-instance-mcp.service on the same port; it would fight the new
# oab-computer.service for it.
if unit_live oab-instance-mcp.service; then
  {
    echo "install: WARNING: the old unit oab-instance-mcp.service (0.11 or earlier) is still active or enabled."
    echo "It uses the same tailnet node identity; turn it off before enabling the new oab-computer.service."
    echo "So this installer writes the new unit but does NOT enable, start or restart oab-computer.service while that old unit is live."
    echo "This installer does not touch it. To stop it for good, run: systemctl --user disable --now oab-instance-mcp.service"
    echo "(a plain stop is not enough: it comes back at the next login or boot)."
  } >&2
  INSTANCE_UNIT_LIVE=1
else
  INSTANCE_UNIT_LIVE=0
fi
# An old external browser unit is an unauthenticated Playwright on 127.0.0.1:8794. The managed
# browser replaces it; the unit stays until a person disables it after checking the new one.
for U in oab-pw-mcp.service oab-computer-pw-mcp.service; do
  if unit_live "$U"; then
    {
      echo "install: WARNING: the old browser unit $U is still active or enabled."
      echo "It is a Playwright without authentication on 127.0.0.1:8794. The managed browser (oab-computer browser install) replaces it and does not use that port."
      echo "This installer did not touch it. Once 'oab-computer browser status' shows the managed browser working, turn the old one off for good with:"
      echo "  systemctl --user disable --now $U"
      echo "A plain stop is not enough: the unit comes back at the next login or boot. Removing the files comes later, after a soak: docs/linux-setup.md."
    } >&2
  fi
done
# An MCP_UPSTREAM line from an older install keeps pointing the daemon at that old listener. With a
# managed install present the managed browser wins over it. Nothing here edits such a line.
for D in "$UNITS/oab-computer.service.d" "$UNITS/oab-instance-mcp.service.d"; do
  [ -d "$D" ] || continue
  for F in "$D"/*.conf; do
    [ -f "$F" ] || continue
    if grep -q 'MCP_UPSTREAM' "$F"; then
      echo "install: note: $F sets MCP_UPSTREAM. It was left as it is. With a managed browser installed the managed one wins; remove that file at cutover (docs/linux-setup.md)." >&2
    fi
  done
done

mkdir -p "$BASE" "$CFG" "$UNITS"
# Unit files are written to a fresh private temp file (mktemp creates it exclusively and never follows
# a symlink), then renamed over the target. A target that is a symlink, or has no marker, is not ours:
# it is left alone and the new text goes next to it as <unit>.proposed. A <unit>.proposed that is not
# one of ours (no marker, or a symlink) is never overwritten: a timestamped name is used instead.
UNIT_MARK='# oab-computer-installer:'
SEAT_TMP=""; UNIT_TMP=""
# A failed run must not leave a half-written temp file in the units directory.
trap 'rm -f ${SEAT_TMP:+"$SEAT_TMP"} ${UNIT_TMP:+"$UNIT_TMP"}' EXIT
new_unit_tmp() { local t; t="$(mktemp "$UNITS/.oab-install.XXXXXX")" || exit 74; chmod 644 "$t"; echo "$t"; }
unit_is_ours() { [ -f "$1" ] && [ ! -L "$1" ] && grep -qF "$UNIT_MARK" "$1"; }
unit_is_foreign() { { [ -e "$1" ] || [ -L "$1" ]; } && ! unit_is_ours "$1"; }
place_proposed() {
  PROPOSED="$2.proposed"
  if { [ -e "$PROPOSED" ] || [ -L "$PROPOSED" ]; } && ! unit_is_ours "$PROPOSED"; then
    PROPOSED="$2.proposed.$(date +%Y%m%d%H%M%S).$$"
  fi
  mv -f "$1" "$PROPOSED"
}
if [ "$HEADLESS_SEAT" = 1 ]; then
  need sway sway
  mkdir -p "$HOME/.config/sway"
  [ -f "$HOME/.config/sway/config" ] || cat >"$HOME/.config/sway/config" <<'SWAY'
# Headless seat for the oab-computer hands node: one virtual 1080p output, no input devices.
output HEADLESS-1 resolution 1920x1080 position 0,0
default_border none
focus_follows_mouse no
SWAY
  SEAT_UNOWNED=
  SEAT_TMP="$(new_unit_tmp)"
  cat >"$SEAT_TMP" <<'UNIT'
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
UNIT
  # Ownership (D5): only a unit with the marker is rewritten. Any other existing oab-seat.service is
  # left byte for byte as it is and the unit this run would have written is put next to it.
  if unit_is_foreign "$UNITS/oab-seat.service"; then
    place_proposed "$SEAT_TMP" "$UNITS/oab-seat.service"
    SEAT_UNOWNED=1
    echo "install: note: $UNITS/oab-seat.service was not written by this installer, so it was left as it is. The unit this run would have written is $PROPOSED; to adopt it, review it, move it over oab-seat.service, then daemon-reload and restart." >&2
  else
    mv -f "$SEAT_TMP" "$UNITS/oab-seat.service"
  fi
  systemctl --user daemon-reload
  if [ -n "$SEAT_UNOWNED" ]; then
    # Never enable or start a unit this script did not write: its ExecStart is unreviewed.
    echo "install: oab-seat.service was not enabled or started by this run; the Wayland socket check below decides whether a seat exists." >&2
  else
    systemctl --user enable --now oab-seat.service
    sleep 2
  fi
fi
# Which Wayland socket is the seat on? A desktop gives wayland-0; headless sway picks the first
# free name, usually wayland-1.
RT="/run/user/$(id -u)"
# shellcheck disable=SC2010  # the names matched are wayland-N; scripts/test-install-linux.sh stubs this ls
WL="$(ls "$RT" 2>/dev/null | grep -E '^wayland-[0-9]+$' | sort -V | tail -1)"
[ -n "$WL" ] || { echo "no Wayland socket in $RT: start a wlroots desktop or pass --headless-seat" >&2; exit 78; }
echo "seat: $WL"

if [ -z "$ALLOW_LOGIN" ]; then
  ALLOW_LOGIN=$(tailscale status --json 2>/dev/null | python3 -c \
    'import sys,json;d=json.load(sys.stdin);print(d["User"][str(d["Self"]["UserID"])]["LoginName"])' 2>/dev/null || true)
  [ -n "$ALLOW_LOGIN" ] || { echo "cannot detect Tailscale login; is this node logged in? (or pass --allow-login)" >&2; exit 78; }
  case "$ALLOW_LOGIN" in *[[:space:]]*|*[\"\'\\\$\`]*) echo "unexpected Tailscale login; pass --allow-login" >&2; exit 78;; esac
fi

BIN_BAK=""
if [ "$INSTANCE_UNIT_LIVE" = 0 ] && [ -f "$BASE/oab-computer" ]; then
  BIN_BAK="$(mktemp)"
  cp -p "$BASE/oab-computer" "$BIN_BAK"
fi
install -m 755 "$HERE/oab-computer" "$BASE/oab-computer"
# 0.11 and earlier kept the token under ~/.config/oab-instance-mcp. Copy it (source only, the old file
# stays) so existing clients keep working; generate a token only when neither file has one.
# Both installer writes and `oab-computer rotate-token` share the kernel-released `flock(2)` lock
# on "$CFG/token.flock" (mode 0600) so concurrent install and rotation never overwrite each other.
with_token_flock() {
  local lock_file="$1.flock"
  shift
  # Always open with O_NOFOLLOW and derive fchmod + flock(2) from that single fd (no pathname
  # check-then-open race; avoid pathname `flock(1)` which follows symlinks and opens TOCTOU).
  if command -v python3 >/dev/null 2>&1; then
    python3 -c '
import fcntl, os, sys
lock = sys.argv[1]
fd = os.open(lock, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
os.fchmod(fd, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
os.set_inheritable(fd, True)
os.execvp(sys.argv[2], sys.argv[2:])
' "$lock_file" "$@"
  elif [ -x /usr/bin/perl ] || command -v perl >/dev/null 2>&1; then
    # shellcheck disable=SC2016  # Perl variables evaluate inside the Perl interpreter.
    perl -e '
use strict; use warnings; use Fcntl qw(:flock O_CREAT O_RDWR O_NOFOLLOW F_SETFD);
my $lock = shift @ARGV;
sysopen(my $fh, $lock, O_CREAT | O_RDWR | O_NOFOLLOW, 0600) or die "open $lock: $!\n";
chmod(0600, $fh) or die "fchmod $lock: $!\n";
flock($fh, LOCK_EX) or die "flock $lock: $!\n";
fcntl($fh, F_SETFD, 0) or die "fcntl $lock: $!\n";
exec @ARGV or die "exec: $!\n";
' "$lock_file" "$@"
  else
    echo "missing: python3 or perl for O_NOFOLLOW token lock" >&2
    exit 78
  fi
}

mkdir -p "$CFG"
chmod 700 "$CFG"
OLD_TOKEN="$HOME/.config/oab-instance-mcp/token"
# shellcheck disable=SC2016  # Arguments expand inside the locked child shell.
with_token_flock "$CFG/token" /bin/bash -c '
  set -e
  umask 077
  CFG="$1"
  OLD_TOKEN="$2"
  TMP_TOKEN="$CFG/.token.tmp.$$"
  trap '\''rm -f "$TMP_TOKEN"'\'' EXIT
  if [ ! -s "$CFG/token" ] && [ -s "$OLD_TOKEN" ]; then
    cp "$OLD_TOKEN" "$TMP_TOKEN"
    chmod 600 "$TMP_TOKEN"
    if [ -n "${OAB_TEST_TOKEN_LOCK_READY_FILE:-}" ] && [ -n "${OAB_TEST_TOKEN_LOCK_GO_FILE:-}" ]; then
      : >"$OAB_TEST_TOKEN_LOCK_READY_FILE"
      while [ ! -f "$OAB_TEST_TOKEN_LOCK_GO_FILE" ]; do sleep 0.05; done
    fi
    mv "$TMP_TOKEN" "$CFG/token"
    chmod 600 "$CFG/token"
    echo "copied the bearer token from $OLD_TOKEN to $CFG/token"
  elif [ ! -s "$CFG/token" ]; then
    { od -An -tx1 -N32 /dev/urandom | tr -d " \n"; printf "\n"; } > "$TMP_TOKEN"
    chmod 600 "$TMP_TOKEN"
    if [ -n "${OAB_TEST_TOKEN_LOCK_READY_FILE:-}" ] && [ -n "${OAB_TEST_TOKEN_LOCK_GO_FILE:-}" ]; then
      : >"$OAB_TEST_TOKEN_LOCK_READY_FILE"
      while [ ! -f "$OAB_TEST_TOKEN_LOCK_GO_FILE" ]; do sleep 0.05; done
    fi
    mv "$TMP_TOKEN" "$CFG/token"
    chmod 600 "$CFG/token"
    echo "generated bearer token at $CFG/token"
  fi
' _ "$CFG" "$OLD_TOKEN"

# Direct-only: the daemon binds the tailnet address itself and enforces first-hand WhoIs by default.
ACCESS_ENV="# With MCP_WHOIS_MODE=enforce (installer default), callers must match MCP_REQUIRE_USER (or MCP_REQUIRE_TAG); set MCP_WHOIS_MODE=audit to log without rejecting.
Environment=MCP_DIRECT_BIND=1
Environment=MCP_DIRECT_BIND_PORT=$SERVE_PORT
Environment=MCP_REQUIRE_USER=$ALLOW_LOGIN
Environment=MCP_WHOIS_MODE=enforce"

# The daemon unit. It carries no MCP_UPSTREAM line and there is no browser unit: the managed browser
# is started by the daemon as a transient unit. A unit from an older install that still has the line
# is left byte for byte as it is (this script did not write that line now, and the person doing the
# cutover removes it: docs/linux-setup.md).
# Unquoted heredoc so $VARS expand: escape any literal backtick or $ in it (#90).
# scripts/test-install-linux.sh diffs the written units against their expected text.
# Ownership (D5): this script rewrites only a unit that carries its own marker line. A unit without
# it (hand-written, or from an installer that did not mark it) is left byte for byte as it is, and
# the unit this run would have written is put next to it as oab-computer.service.proposed.
OWNER_MARK='# oab-computer-installer: this unit is written by install-linux.sh and rewritten on every run. Remove this line to keep your own edits.'
{
  UNIT_TMP="$(new_unit_tmp)"
  cat >"$UNIT_TMP" <<UNIT
$OWNER_MARK
[Unit]
Description=oab-computer (Linux hands node: /mcp + /attach)
After=graphical-session.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
ExecStart=$BASE/oab-computer
Environment=MCP_TOKEN_FILE=$CFG/token
$ACCESS_ENV
Environment=WAYLAND_DISPLAY=$WL
Environment=XDG_RUNTIME_DIR=/run/user/%U
Restart=always
RestartSec=2
# Exit 64 means a configuration the daemon refuses (for example a non-loopback upstream URL):
# restarting cannot fix it, so systemd must not loop on it.
# Exit 78 means a replaced or revoked Switchboard attach; only an operator should restart it.
RestartPreventExitStatus=64 78
# Apps opened via \`bash\` belong to the desktop, not to this daemon: a restart must not kill them.
KillMode=process

[Install]
WantedBy=default.target
UNIT
  DAEMON_FOREIGN=0
  if unit_is_foreign "$UNITS/oab-computer.service"; then
    DAEMON_FOREIGN=1
    place_proposed "$UNIT_TMP" "$UNITS/oab-computer.service"
    echo "install: note: $UNITS/oab-computer.service was not written by this installer, so it was left as it is (so --serve-port and --allow-login did not change it)." >&2
    KEPT_DIRECT_PORT="$(sed -n 's/^Environment=MCP_DIRECT_BIND_PORT=\([0-9][0-9]*\)$/\1/p' "$UNITS/oab-computer.service" | tail -1)"
    if [ -n "$KEPT_DIRECT_PORT" ]; then SERVE_PORT="$KEPT_DIRECT_PORT"; fi
    echo "The unit this run would have written is $PROPOSED. To adopt it: review it, move it over oab-computer.service, then daemon-reload and restart." >&2
    if grep -qE 'MCP_UPSTREAM=' "$UNITS/oab-computer.service"; then
      echo "That unit still sets MCP_UPSTREAM; a managed browser wins over it (D5). Remove the line at cutover (docs/linux-setup.md)." >&2
    fi
  else
    UNIT_BAK=""
    if [ -f "$UNITS/oab-computer.service" ]; then
      UNIT_BAK="$(mktemp)"
      cp -f "$UNITS/oab-computer.service" "$UNIT_BAK"
    fi
    mv -f "$UNIT_TMP" "$UNITS/oab-computer.service"
  fi
}

ensure_tailscale_operator
if [ "$APPLY" = 1 ]; then
  flush_root
fi

# Remove stale app-owned tailscale serve mappings BEFORE starting/restarting the daemon (#333 F1),
# otherwise tailscaled holds :8444 and the new direct-bind listener fails with EADDRINUSE.
if [ "${#APP_OWNED_SERVE_PORTS[@]}" -gt 0 ]; then
  if fresh_parsed="$(parse_stale_serve_json)"; then
    fresh_ports=()
    fresh_blocked=0
    candidate_removed=()
    while IFS=$'\t' read -r kind val; do
      case "$kind" in
        APP) fresh_ports+=("$val") ;;
        BLOCK)
          echo "install: ERROR: tailscale serve is still holding :$EFFECTIVE_SERVE_PORT ($val); aborting before starting daemon (remove it with sudo tailscale serve --https=$EFFECTIVE_SERVE_PORT off)" >&2
          fresh_blocked=1
          ;;
      esac
    done <<<"$fresh_parsed"
    if [ "$fresh_blocked" = 1 ]; then
      exit 1
    fi
    for sp in "${APP_OWNED_SERVE_PORTS[@]}"; do
      still_app=0
      for fp in ${fresh_ports[@]+"${fresh_ports[@]}"}; do
        [ "$fp" = "$sp" ] && still_app=1
      done
      if [ "$still_app" = 1 ]; then
        want_root "sudo tailscale serve --https=$sp --set-path=/ off" "removes stale app-owned tailscale serve / proxy before direct-bind starts on :$EFFECTIVE_SERVE_PORT"
        candidate_removed+=("$sp")
      else
        echo "install: ERROR: tailscale serve :$sp changed before removal and is no longer safely removable; aborting before starting daemon (remove manually with sudo tailscale serve --https=$sp off)" >&2
        exit 1
      fi
    done
    if [ "$APPLY" = 1 ]; then
      pre_serve_root_failed="$ROOT_FAILED"
      ROOT_FAILED=0
      flush_root
      serve_flush_failed="$ROOT_FAILED"
      ROOT_FAILED=$((pre_serve_root_failed | serve_flush_failed))
      if [ "$serve_flush_failed" = 1 ]; then
        echo "install: ERROR: failed to remove stale tailscale serve :$EFFECTIVE_SERVE_PORT; aborting before starting daemon." >&2
        [ -n "${BIN_BAK:-}" ] && install -m 755 "$BIN_BAK" "$BASE/oab-computer" && rm -f "$BIN_BAK" || true
        [ -n "${UNIT_BAK:-}" ] && [ "$DAEMON_FOREIGN" = 0 ] && cp -f "$UNIT_BAK" "$UNITS/oab-computer.service" && rm -f "$UNIT_BAK" || true
        exit 1
      fi
      SERVE_REMOVED_PORTS+=("${candidate_removed[@]}")
    fi
  else
    echo "install: ERROR: could not revalidate tailscale serve status before starting daemon" >&2
    exit 1
  fi
fi

systemctl --user daemon-reload
if [ "$INSTANCE_UNIT_LIVE" = 1 ]; then
  echo "install: oab-computer.service was NOT enabled or started: the old oab-instance-mcp.service is live (see the warning above). After turning it off: systemctl --user enable --now oab-computer.service" >&2
elif [ "$DAEMON_FOREIGN" = 1 ]; then
  # Same policy as oab-seat.service: a unit this script did not write is never enabled or started
  # by it (an operator may have disabled it on purpose). If it is already running, restart it so it
  # picks up the new binary.
  if systemctl --user is-active --quiet oab-computer.service; then
    systemctl --user restart oab-computer.service
  else
    echo "install: oab-computer.service is not written by this installer and is not running, so it was not enabled or started. To start it: systemctl --user enable --now oab-computer.service" >&2
  fi
else
  systemctl --user enable --now oab-computer.service
  systemctl --user restart oab-computer.service
fi

# ---- the browser (Playwright and Chromium), a separate and optional step --------------------------
BROWSER_WANTED=0; BROWSER_FAILED=0; BROWSER_READY=0; PRE_ACTIONS=0
browser_later() { echo "To install the browser later: $BASE/oab-computer browser install"; }
# The consent text: exactly what `oab-computer browser plan` prints (what is downloaded, from where,
# how much, and where it goes).
show_plan() {
  local plan
  plan="$("$BASE/oab-computer" browser plan)" || {
    echo "browser: could not read the plan ($BASE/oab-computer browser plan failed); skipped" >&2
    BROWSER_WANTED=1; BROWSER_FAILED=1; return 1
  }
  echo; echo "$plan"; echo
}
browser_step() {
  local ans rc cmd why
  case "$BROWSER_MODE" in none) echo "browser: skipped (--browser none)"; return 0;; esac
  if [ "$BROWSER_MODE" = managed ] || [ "$YES" = 1 ]; then
    BROWSER_WANTED=1
    show_plan || return 0
  elif [ -t 0 ]; then
    show_plan || return 0
    printf 'Download and install the browser now? [Y/n] '
    ans=""; read -r ans || true
    case "$ans" in ""|y|Y|yes|YES|Yes) BROWSER_WANTED=1;; *) echo "browser: skipped"; browser_later; return 0;; esac
  else
    echo "browser: not downloaded (no terminal, and neither --browser managed nor --yes was given)."
    browser_later
    return 0
  fi
  "$BASE/oab-computer" browser preflight || true
  # Root actions the preflight found (the AppArmor profile for your own data path, missing
  # libraries). They are printed; with --apply-system-changes or --apply-browser-root-actions
  # they run before the install, so its health check sees them. Without either, the install still
  # runs, and says what to do if it fails.
  PRE_ACTIONS=0
  while IFS=$'\t' read -r cmd why; do
    [ -n "$cmd" ] || continue
    want_root "$cmd" "$why" browser
    PRE_ACTIONS=$((PRE_ACTIONS + 1))
  done < <("$BASE/oab-computer" browser preflight --root-actions 2>/dev/null || true)
  ROOT_RAN=0
  flush_root browser
  if [ "$ROOT_RAN" = 1 ]; then "$BASE/oab-computer" browser preflight || true; fi
  # Fonts: a server install has none, and pages render as boxes. Printed at the end with the rest.
  # grep reads to EOF (no -q): fc-list prints one line per font file, and under pipefail a -q grep
  # that exits on the first match can hand fc-list a SIGPIPE (141), the same flake as #197.
  if ! fc-list 2>/dev/null | grep -iE "dejavu|liberation|noto" >/dev/null && command -v apt-get >/dev/null; then
    want_root "sudo apt-get install -y fonts-dejavu-core fonts-liberation fonts-noto-cjk fonts-noto-color-emoji" "this node has no fonts, and pages would render as boxes"
  fi
  rc=0; "$BASE/oab-computer" browser install || rc=$?
  if [ "$rc" = 0 ]; then
    BROWSER_READY=1
  else
    echo "browser: install failed (exit $rc); the daemon and the token are in place." >&2
    if [ "$PRE_ACTIONS" -gt 0 ] && [ "$APPLY" = 0 ] && [ "$APPLY_BROWSER_ROOT" = 0 ]; then
      echo "If it failed on the sandbox or on missing libraries, run the root actions printed above (or re-run with --apply-system-changes or --apply-browser-root-actions)." >&2
    fi
    echo "Fix what is reported above, then: $BASE/oab-computer browser install" >&2
    BROWSER_FAILED=1
  fi
}
browser_step
# The daemon picks its browser backend once, at start. It started before the browser existed, so
# restart it now: a fresh node gains the browser_* tools, and a node with a stale MCP_UPSTREAM line
# switches to the managed browser (D5).
if [ "$BROWSER_READY" = 1 ] && [ "$INSTANCE_UNIT_LIVE" = 0 ]; then
  if [ "$DAEMON_FOREIGN" = 0 ] || systemctl --user is-active --quiet oab-computer.service; then systemctl --user restart oab-computer.service; fi
fi

# ---- the remaining root actions: printed, or run with --apply-system-changes -----------------------
if [ "$(loginctl show-user "$USER" -p Linger --value 2>/dev/null || true)" != yes ]; then
  want_root "sudo loginctl enable-linger $USER" "the daemon (and the browser it starts) keep running after you log out and start again at boot"
fi
echo "direct-bind: the daemon publishes HTTPS on tailnet port $SERVE_PORT itself; no tailscale serve root action is needed"
flush_root

DNS=$(tailscale status --json | python3 -c 'import sys,json;print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')
TS_IP=$(tailscale ip -4 2>/dev/null | head -1 || true)
RESOLVE_ARG=()
if [ -n "$TS_IP" ]; then RESOLVE_ARG=(--resolve "$DNS:$SERVE_PORT:$TS_IP"); fi
HEALTH_FAILED=0
if [ "$INSTANCE_UNIT_LIVE" = 1 ]; then
  echo "daemon: not started and not checked. The old unit oab-instance-mcp.service is live; turn it off as warned above, then run: systemctl --user enable --now oab-computer.service" >&2
elif [ "$DAEMON_FOREIGN" = 1 ] && ! systemctl --user is-active --quiet oab-computer.service; then
  echo "daemon: not started (unmarked unit was not running) and not checked." >&2
else
  # Same-host processes are inside the trust boundary (R2-F3): healthz over the node's tailnet IP
  # checks daemon readiness and X-OAB-Computer: 1, not local-process isolation.
  DAEMON_OK=0
  for _ in $(seq 1 "${OAB_HEALTH_RETRIES:-30}"); do
    if resp="$(curl -fsSi ${RESOLVE_ARG[@]+"${RESOLVE_ARG[@]}"} "https://$DNS:$SERVE_PORT/healthz" 2>/dev/null)" \
       && printf '%s\n' "$resp" | grep -qi '^x-oab-computer:[[:space:]]*1'; then
      DAEMON_OK=1; break
    fi
    sleep 1
  done
  if [ "$DAEMON_OK" = 1 ]; then
    echo "daemon: ok (answering on https://$DNS:$SERVE_PORT/healthz)"
    [ -n "${UNIT_BAK:-}" ] && rm -f "$UNIT_BAK" || true
    [ -n "${BIN_BAK:-}" ] && rm -f "$BIN_BAK" || true
  else
    echo "daemon: NOT answering on https://$DNS:$SERVE_PORT/healthz; see: journalctl --user -u oab-computer.service -n 50" >&2
    BIN_RESTORED=0
    if [ -n "${BIN_BAK:-}" ]; then
      if install -m 755 "$BIN_BAK" "$BASE/oab-computer"; then
        rm -f "$BIN_BAK"
        BIN_RESTORED=1
      else
        echo "install: WARNING: failed to restore oab-computer binary from $BIN_BAK to $BASE/oab-computer; backup kept." >&2
      fi
    fi
    if [ -n "${UNIT_BAK:-}" ] && [ "$DAEMON_FOREIGN" = 0 ]; then
      cp -f "$UNIT_BAK" "$UNITS/oab-computer.service"
      rm -f "$UNIT_BAK"
      systemctl --user daemon-reload
      systemctl --user restart oab-computer.service || true
      if [ "${#SERVE_REMOVED_PORTS[@]}" -gt 0 ]; then
        if [ "$BIN_RESTORED" = 1 ]; then
          echo "install: rolled back oab-computer binary and unit to previous version; note: pre-start cleanup already removed tailscale serve on :${SERVE_REMOVED_PORTS[*]} (not auto-restored)." >&2
        else
          echo "install: rolled back oab-computer unit to previous version (see binary restore warning above); note: pre-start cleanup already removed tailscale serve on :${SERVE_REMOVED_PORTS[*]} (not auto-restored)." >&2
        fi
        for rsp in "${SERVE_REMOVED_PORTS[@]}"; do
          echo "install: to manually restore the legacy serve proxy if needed: sudo tailscale serve --bg --https=$rsp http://127.0.0.1:8795" >&2
        done
      elif [ "$BIN_RESTORED" = 1 ]; then
        echo "install: rolled back oab-computer binary and unit to previous version." >&2
      else
        echo "install: rolled back oab-computer unit to previous version (see binary restore warning above)." >&2
      fi
    else
      if [ "$BIN_RESTORED" = 1 ]; then
        echo "install: restored previous oab-computer binary." >&2
      fi
      if [ "${#SERVE_REMOVED_PORTS[@]}" -gt 0 ]; then
        echo "install: note: pre-start cleanup already removed tailscale serve on :${SERVE_REMOVED_PORTS[*]} (not auto-restored); to restore: sudo tailscale serve --bg --https=${SERVE_REMOVED_PORTS[0]} http://127.0.0.1:8795" >&2
      elif [ "${#APP_OWNED_SERVE_PORTS[@]}" -gt 0 ]; then
        echo "install: keeping existing tailscale serve mapping intact because direct health did not succeed." >&2
      fi
    fi
    HEALTH_FAILED=1
  fi
fi
echo "MCP URL : https://$DNS:$SERVE_PORT/mcp"
echo "token   : $CFG/token   (require-user: $ALLOW_LOGIN)"
echo "lend    : POST https://$DNS:$SERVE_PORT/attach   (see docs/linux-setup.md)"
if [ "$BROWSER_READY" = 1 ]; then
  echo "Sign in once (a login that the browser keeps): ssh -t <this node> '$BASE/oab-computer browser signin'   (see docs/linux-setup.md)"
fi
if [ "$ROOT_FAILED" = 1 ] || [ "$HEALTH_FAILED" = 1 ]; then exit 1; fi
if [ "$BROWSER_WANTED" = 1 ] && [ "$BROWSER_FAILED" = 1 ]; then exit 1; fi
