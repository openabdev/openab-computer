#!/bin/bash
# Install a PREBUILT, already-signed oab-computer.app for the logged-in user.
#
# This script never signs or modifies the bundle. That is load-bearing: an ad-hoc
# re-sign changes the app's designated requirement and silently drops the human's
# Full Disk Access / Screen Recording / Accessibility grants. CI release artifacts
# arrive Developer-ID signed; local deploy.sh signs first, then calls this script.
#
# Usage: install-prebuilt.sh <app> [--allow-login <email|auto>] [--direct-bind-port <n>]
#
# Env: DIRECT_PORT (default 8443; deprecated HTTPS_PORT also accepted, planned removal in 0.15.0).
# Deprecated flag: --https-port <n> (compatibility alias for --direct-bind-port; planned removal in 0.15.0).
# Test seams (not used by the package): INSTALL_HOME, ALLOW_UNSIGNED=1,
# SKIP_LAUNCH=1, SKIP_TAILSCALE=1, LEGACY_LAUNCHCTL (a stub launchctl for the old-agent warning).
set -euo pipefail

SOURCE="${1:?usage: install-prebuilt.sh <app> [--allow-login <email|auto>]}"
shift
LOGIN=auto
if [ -n "${DIRECT_PORT:-}" ] && [ -n "${HTTPS_PORT:-}" ]; then
  echo "installer: HTTPS_PORT is ignored because DIRECT_PORT is set (HTTPS_PORT planned removal in 0.15.0)" >&2
elif [ -z "${DIRECT_PORT:-}" ] && [ -n "${HTTPS_PORT:-}" ]; then
  echo "installer: HTTPS_PORT is deprecated (planned removal in 0.15.0); use DIRECT_PORT" >&2
fi
DIRECT_PORT="${DIRECT_PORT:-${HTTPS_PORT:-8443}}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --allow-login) [ "$#" -ge 2 ] || { echo "missing --allow-login value" >&2; exit 64; }; LOGIN=$2; shift 2 ;;
    --direct-bind-port) [ "$#" -ge 2 ] || exit 64; DIRECT_PORT=$2; shift 2 ;;
    --https-port)
      [ "$#" -ge 2 ] || exit 64
      echo "installer: --https-port is deprecated (planned removal in 0.15.0); use --direct-bind-port" >&2
      DIRECT_PORT=$2; shift 2 ;;
    -h|--help) sed -n '2,/^set -euo pipefail/{/^set /d;p;}' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 64 ;;
  esac
done

validate_port() {
  case "$2" in
    ''|*[!0-9]*) echo "installer: invalid $1 '$2' (expected 1-65535)" >&2; exit 64 ;;
  esac
  if [ "${#2}" -gt 5 ] || [ "$((10#$2))" -lt 1 ] || [ "$((10#$2))" -gt 65535 ]; then
    echo "installer: invalid $1 '$2' (expected 1-65535)" >&2; exit 64
  fi
}
validate_port "direct-bind port" "$DIRECT_PORT"

LABEL=dev.openab.computer
OLD_LABEL=dev.openab.mac-agent
BUNDLE_ID=dev.openab.computer
EXPECT_TEAM="${EXPECT_TEAM:-6LPQNY95AQ}"
HOME_DIR="${INSTALL_HOME:-$HOME}"
BASE="$HOME_DIR/.local/oab-computer"
APP="$BASE/oab-computer.app"
TOKEN_FILE="$HOME_DIR/.config/oab-computer/token"
LEGACY_TOKEN_FILE="$HOME_DIR/.config/oab-instance-mcp/token"
OLDEST_TOKEN_FILE="$HOME_DIR/.config/oab-mac-agent/token"
PLIST="$HOME_DIR/Library/LaunchAgents/$LABEL.plist"
LOG_DIR="$HOME_DIR/Library/Logs/oab-computer"
SUPPORT_DIR="$HOME_DIR/Library/Application Support/oab-computer"
AUDIT_FILE="$SUPPORT_DIR/audit.jsonl"
MIGRATION_NOTES_FILE="$SUPPORT_DIR/migration-notes.json"
UID_=$(id -u)

NOTE_IDS=()
NOTE_SEVS=()
NOTE_TITLES=()
NOTE_DETAILS=()
add_migration_note() {
  NOTE_IDS+=("$1")
  NOTE_SEVS+=("$2")
  NOTE_TITLES+=("$3")
  NOTE_DETAILS+=("$4")
}

json_escape() {
  LC_ALL=C /usr/bin/awk '
    BEGIN {
      ORS = ""
      for (i = 0; i < 32; i++) {
        c = sprintf("%c", i)
        if (length(c) == 1) {
          if (i == 8)       esc[c] = "\\b"
          else if (i == 9)  esc[c] = "\\t"
          else if (i == 10) esc[c] = "\\n"
          else if (i == 12) esc[c] = "\\f"
          else if (i == 13) esc[c] = "\\r"
          else              esc[c] = sprintf("\\u%04x", i)
        }
      }
      esc["\\"] = "\\\\"
      esc["\""] = "\\\""
    }
    {
      if (NR > 1) printf "\\n"
      n = length($0)
      for (i = 1; i <= n; i++) {
        c = substr($0, i, 1)
        if (c in esc) printf "%s", esc[c]
        else printf "%s", c
      }
    }
  ' <<<"$1"
}

is_pre_0_14() {
  [ -n "${1:-}" ] || return 1
  /usr/bin/awk -v v="$1" 'BEGIN {
    n = split(v, a, ".")
    maj = (n >= 1 ? a[1] + 0 : 0)
    min = (n >= 2 ? a[2] + 0 : 0)
    exit !(maj == 0 && min < 14)
  }'
}

append_serve_8444_audit() {
  local stanza="$1" target="$2" ts esc_stanza esc_target
  ts=$(/bin/date +%s) || return 1
  esc_stanza=$(json_escape "$stanza") || return 1
  esc_target=$(json_escape "$target") || return 1
  (
    umask 077 &&
      mkdir -p "$SUPPORT_DIR" &&
      chmod 700 "$SUPPORT_DIR" &&
      { [ -f "$AUDIT_FILE" ] || : >"$AUDIT_FILE"; } &&
      chmod 600 "$AUDIT_FILE" &&
      printf '{"event":"tailscale_serve_8444_removed","source":"installer","port":8444,"stanza":"%s","target":"%s","action":"tailscale serve --https=8444 off","ts_epoch_secs":%s}\n' \
        "$esc_stanza" "$esc_target" "$ts" >>"$AUDIT_FILE"
  )
}

write_migration_notes() {
  if [ "${#NOTE_IDS[@]}" -eq 0 ]; then
    if [ -e "$MIGRATION_NOTES_FILE" ] || [ -L "$MIGRATION_NOTES_FILE" ]; then
      rm -f "$MIGRATION_NOTES_FILE" || return 1
    fi
    return 0
  fi
  local now_iso
  now_iso=$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ) || return 1
  (
    tmp_notes=""
    cleanup_tmp_notes() {
      [ -z "${tmp_notes:-}" ] || rm -f "$tmp_notes"
    }
    trap cleanup_tmp_notes EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    umask 077 &&
      mkdir -p "$SUPPORT_DIR" &&
      chmod 700 "$SUPPORT_DIR" &&
      tmp_notes=$(mktemp "$SUPPORT_DIR/.migration-notes.XXXXXX") &&
      chmod 600 "$tmp_notes" &&
      {
        printf '{\n'
        printf '  "version": "%s",\n' "$(json_escape "$VERSION")"
        if [ -n "${OLD_VERSION:-}" ]; then
          printf '  "previousVersion": "%s",\n' "$(json_escape "$OLD_VERSION")"
        else
          printf '  "previousVersion": null,\n'
        fi
        printf '  "generatedAt": "%s",\n' "$(json_escape "$now_iso")"
        printf '  "pending": true,\n'
        printf '  "notes": [\n'
        local i last_idx=$(( ${#NOTE_IDS[@]} - 1 ))
        for i in "${!NOTE_IDS[@]}"; do
          printf '    {"id": "%s", "severity": "%s", "title": "%s", "detail": "%s"}' \
            "$(json_escape "${NOTE_IDS[$i]}")" \
            "$(json_escape "${NOTE_SEVS[$i]}")" \
            "$(json_escape "${NOTE_TITLES[$i]}")" \
            "$(json_escape "${NOTE_DETAILS[$i]}")"
          if [ "$i" -lt "$last_idx" ]; then printf ',\n'; else printf '\n'; fi
        done
        printf '  ]\n'
        printf '}\n'
      } >"$tmp_notes" &&
      [ ! -d "$MIGRATION_NOTES_FILE" ] &&
      mv "$tmp_notes" "$MIGRATION_NOTES_FILE" &&
      tmp_notes=""
  )
}

case "$SOURCE" in *.app) ;; *) echo "installer: source must be an .app bundle" >&2; exit 64 ;; esac
[ -x "$SOURCE/Contents/MacOS/oab-computer" ] || {
  echo "installer: app has no executable: $SOURCE" >&2; exit 66
}
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SOURCE/Contents/Info.plist" 2>/dev/null)" = "$BUNDLE_ID" ] || {
  echo "installer: unexpected or missing bundle id (wanted $BUNDLE_ID)" >&2; exit 65
}

# Validate all prerequisites before stopping the running service or touching disk.
if [ "${ALLOW_UNSIGNED:-0}" != "1" ]; then
  /usr/bin/codesign --verify --deep --strict "$SOURCE" || {
    echo "installer: invalid code signature" >&2; exit 65
  }
  TEAM=$(/usr/bin/codesign -dvv "$SOURCE" 2>&1 | /usr/bin/sed -n 's/^TeamIdentifier=//p')
  [ "$TEAM" = "$EXPECT_TEAM" ] || {
    echo "installer: refusing team '${TEAM:-none}', expected $EXPECT_TEAM" >&2
    echo "A different/ad-hoc signer is a different app to TCC and would drop existing grants." >&2
    exit 65
  }
fi

MACOS_MAJOR="$(sw_vers -productVersion | /usr/bin/cut -d. -f1)"
case "$MACOS_MAJOR" in
  ''|*[!0-9]*) echo "installer: cannot determine macOS major version: '$MACOS_MAJOR'" >&2; exit 69 ;;
esac
if [ "$MACOS_MAJOR" -lt 15 ]; then
  echo "installer: macOS 15 or later is required (found macOS $MACOS_MAJOR); direct-bind TLS cannot run on macOS 14" >&2
  exit 69
fi

# Warn only (read-only: never stops, removes or changes the old agent). A 0.11 or earlier agent is
# named dev.openab.instance-mcp; its Playwright agent on 8794 would fight the new Playwright agent.
# Test seam: LEGACY_LAUNCHCTL replaces /bin/launchctl for this check (and enables it under SKIP_LAUNCH=1).
LEGACY_LABEL=dev.openab.instance-mcp
LEGACY_FOUND=()
for L in "$LEGACY_LABEL" "$LEGACY_LABEL.pw-mcp"; do
  if [ -n "${LEGACY_LAUNCHCTL:-}" ] || [ "${SKIP_LAUNCH:-0}" != "1" ]; then
    if "${LEGACY_LAUNCHCTL:-/bin/launchctl}" print "gui/$UID_/$L" >/dev/null 2>&1; then
      LEGACY_FOUND+=("$L"); continue
    fi
  fi
  if [ -f "$HOME_DIR/Library/LaunchAgents/$L.plist" ]; then LEGACY_FOUND+=("$L"); fi
done
if [ "${#LEGACY_FOUND[@]}" -gt 0 ]; then
  {
    echo "installer: WARNING: the old LaunchAgent ${LEGACY_FOUND[*]} (0.11 or earlier) is still installed."
    echo "The old main agent listens on port 8795 and the old Playwright agent on 8794 (which conflicts with the new Playwright agent)."
    echo "This installer does not touch it. To stop and remove it, run:"
    for L in "${LEGACY_FOUND[@]}"; do
      echo "  launchctl bootout gui/$UID_/$L"
      echo "  rm \"$HOME_DIR/Library/LaunchAgents/$L.plist\""
    done
    echo "Leftovers this installer also does not touch: the old payload under \"/Library/Application Support/OpenAB/instance-mcp\" and the old Keychain items (service dev.openab.instance-mcp.grant)."
  } >&2
  add_migration_note \
    "legacy-instance-mcp" \
    "warning" \
    "Legacy 0.11 or earlier LaunchAgent still installed" \
    "Found ${LEGACY_FOUND[*]} (0.11 or earlier), which uses ports 8795/8794 and is left untouched by this installer. Stop and remove its plist(s) with launchctl bootout gui/$UID_/<label> and rm \"$HOME_DIR/Library/LaunchAgents/<label>.plist\"; old leftovers under /Library/Application Support/OpenAB/instance-mcp and Keychain service dev.openab.instance-mcp.grant are also untouched."
fi

TS="${TAILSCALE_CLI:-}"
if [ "${SKIP_TAILSCALE:-0}" != "1" ]; then
  if [ -z "$TS" ]; then
    if [ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]; then
      TS=/Applications/Tailscale.app/Contents/MacOS/Tailscale
    elif command -v tailscale >/dev/null 2>&1; then
      TS=$(command -v tailscale)
    else
      echo "installer: Tailscale is required (install and log in first)" >&2
      exit 69
    fi
  fi
  STATUS=$(mktemp)
  trap 'rm -f "$STATUS"' EXIT
  "$TS" status --self --peers=false --json >"$STATUS" || {
    echo "installer: cannot read Tailscale status (is it logged in?)" >&2; exit 69
  }
  DNSNAME=$(/usr/bin/plutil -extract Self.DNSName raw -o - "$STATUS" 2>/dev/null | /usr/bin/sed 's/\.$//' || true)
  case "$DNSNAME" in
    ''|*'Could not extract'*) echo "installer: Tailscale self DNSName is empty or missing" >&2; exit 69 ;;
  esac
  if [ "$LOGIN" = auto ]; then
    USER_ID=$(/usr/bin/plutil -extract Self.UserID raw -o - "$STATUS" 2>/dev/null || true)
    case "$USER_ID" in
      ''|*[!0-9]*)
        echo "installer: Tailscale self UserID is empty or missing" >&2
        exit 69
        ;;
    esac
    LOGIN=$(/usr/bin/plutil -extract "User.$USER_ID.LoginName" raw -o - "$STATUS" 2>/dev/null || true)
    case "$LOGIN" in
      ''|*'Could not extract'*)
        # Tailscale 1.94.1 on macOS prints "User": null with --peers=false (#188). The full status still maps
        # Self.UserID to its login, so read it there. Only on this path: it lists every peer.
        "$TS" status --json >"$STATUS" || {
          echo "installer: cannot read the full Tailscale status (is it logged in?)" >&2; exit 69
        }
        USER_ID=$(/usr/bin/plutil -extract Self.UserID raw -o - "$STATUS" 2>/dev/null || true)
        case "$USER_ID" in
          ''|*[!0-9]*) LOGIN="" ;;
          *) LOGIN=$(/usr/bin/plutil -extract "User.$USER_ID.LoginName" raw -o - "$STATUS" 2>/dev/null || true) ;;
        esac
        ;;
    esac
  fi
  rm -f "$STATUS"
  trap - EXIT
else
  DNSNAME="${TEST_DNSNAME:-localhost}"
  [ "$LOGIN" != auto ] || LOGIN="${TEST_LOGIN:-test@example.invalid}"
fi
  case "$LOGIN" in
    ''|*'Could not extract'*) echo "installer: could not determine the Tailscale login" >&2; exit 69 ;;
  esac

# Optional lease ceiling: ~/.config/oab-computer/max-lease holds one value (7d, 30d, 365d, 36h ...; 1h to 365d)
# and becomes `--max-lease` below. Checked here, before anything is stopped or written, with the same grammar
# as LeaseCap.parse in the daemon, so the installer never writes a flag the daemon rejects. No file: 24h.
MAX_LEASE_FILE="$HOME_DIR/.config/oab-computer/max-lease"
MAX_LEASE=""
valid_max_lease() {
  [[ "$1" =~ ^([0-9]{1,9})([smhd])$ ]] || return 1
  local n=$((10#${BASH_REMATCH[1]})) per
  case "${BASH_REMATCH[2]}" in s) per=1 ;; m) per=60 ;; h) per=3600 ;; d) per=86400 ;; esac
  [ $((n * per)) -ge 3600 ] && [ $((n * per)) -le 31536000 ]
}
if [ -L "$MAX_LEASE_FILE" ] && [ ! -e "$MAX_LEASE_FILE" ]; then
  echo "installer: $MAX_LEASE_FILE is a dangling symlink; nothing was changed" >&2
  exit 64
fi
if [ -e "$MAX_LEASE_FILE" ] && [ ! -f "$MAX_LEASE_FILE" ]; then
  echo "installer: $MAX_LEASE_FILE must be a regular file; nothing was changed" >&2
  exit 64
fi
if [ -f "$MAX_LEASE_FILE" ]; then
  IFS= read -r MAX_LEASE <"$MAX_LEASE_FILE" || true
  # One value: any further non-empty line is an error, not something to ignore. One awk
  # process, no pipe: `tail | grep -q` under pipefail accepted a file whose extra lines outgrew the pipe buffer.
  if ! /usr/bin/awk 'NR > 1 && /./ { exit 1 }' "$MAX_LEASE_FILE"; then
    echo "installer: $MAX_LEASE_FILE must hold one line (a number plus s, m, h or d, for example 7d); nothing was changed" >&2
    exit 64
  fi
  valid_max_lease "$MAX_LEASE" || {
    echo "installer: $MAX_LEASE_FILE: '$MAX_LEASE' must be 1h..365d (a number plus s, m, h or d, for example 7d); nothing was changed" >&2
    exit 64
  }
fi

VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SOURCE/Contents/Info.plist")
NEW_REQ=$(/usr/bin/codesign -d -r- "$SOURCE" 2>&1 | /usr/bin/sed -n 's/^designated => //p' || true)
OLD_VERSION=""
OLD_REQ=""
if [ -d "$APP" ]; then
  OLD_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || true)
  OLD_REQ=$(/usr/bin/codesign -d -r- "$APP" 2>&1 | /usr/bin/sed -n 's/^designated => //p' || true)
fi
OLD_PLIST_RETIRED_FLAGS=""
if [ -f "$PLIST" ]; then
  OLD_PLIST_ARGS=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST" 2>/dev/null || true)
  OLD_PLIST_RETIRED_FLAGS=$(printf '%s\n' "$OLD_PLIST_ARGS" | /usr/bin/awk '
    /^[[:space:]]*(--port|--host|--insecure-local|--direct-bind)[[:space:]]*$/ {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "")
      if (!seen[$0]++) { out = (out ? out " " : "") $0 }
    }
    END { print out }
  ')
fi

mkdir -p "$BASE" "$LOG_DIR" "$(dirname "$PLIST")" "$(dirname "$(dirname "$TOKEN_FILE")")"

# One-shot token migration. mkdir is the atomic "first run" test: only the run that creates the token's directory
# may copy an older token. Once the directory exists the old files are never read again, so deleting the token
# rotates it. FirstRunSetup.swift applies the same rule and the same source order.
MAY_MIGRATE=0
if mkdir -m 700 "$(dirname "$TOKEN_FILE")" 2>/dev/null; then MAY_MIGRATE=1; fi
# A usable token has a non-whitespace character, the same test as FirstRunSetup.readToken.
usable_token() { [ -f "$1" ] && [ -n "$(/usr/bin/tr -d '[:space:]' <"$1")" ]; }

# Generate once and preserve across every update. No release artifact or package
# ever contains a user bearer token. An atomic mkdir lock prevents two concurrent
# Installer.app attempts from racing and rotating the token clients already hold.
# The lock directory and every staged file are private (umask 077): no byte of a token is group/other readable.
(
  umask 077
  LOCK="$TOKEN_FILE.lock"
  acquired=0
  for _ in $(/usr/bin/seq 1 50); do
    if mkdir "$LOCK" 2>/dev/null; then acquired=1; break; fi
    sleep 0.1
  done
  [ "$acquired" = 1 ] || { echo "installer: timed out waiting for token lock" >&2; exit 70; }
  TMP_TOKEN="$LOCK/token"
  trap 'rm -rf "$LOCK"' EXIT
  # Copy, never move: the installed 0.11.0 agent keeps reading its file. The 0.11.0 path wins over the pre-0.4.0 one.
  if [ "$MAY_MIGRATE" = 1 ] && [ ! -s "$TOKEN_FILE" ]; then
    for src in "$LEGACY_TOKEN_FILE" "$OLDEST_TOKEN_FILE"; do
      if usable_token "$src"; then
        cat "$src" >"$TMP_TOKEN"
        mv "$TMP_TOKEN" "$TOKEN_FILE"
        echo "installer: token copied from $src (the old file is left in place)" >&2
        break
      fi
    done
  fi
  if [ ! -s "$TOKEN_FILE" ]; then
    /usr/bin/openssl rand -hex 32 >"$TMP_TOKEN"
    mv "$TMP_TOKEN" "$TOKEN_FILE"
  fi
)
chmod 600 "$TOKEN_FILE"

if [ "${SKIP_LAUNCH:-0}" != "1" ]; then
  /bin/launchctl bootout "gui/$UID_/$LABEL" >/dev/null 2>&1 || true
  /bin/launchctl bootout "gui/$UID_/$OLD_LABEL" >/dev/null 2>&1 || true
  for _ in $(/usr/bin/seq 1 40); do
    /bin/launchctl print "gui/$UID_/$LABEL" >/dev/null 2>&1 || break
    sleep 0.25
  done
  if /bin/launchctl print "gui/$UID_/$LABEL" >/dev/null 2>&1; then
    echo "installer: the old LaunchAgent did not stop after 10 seconds; app was not replaced" >&2
    echo "Try: launchctl bootout gui/$UID_/$LABEL, then run the installer again." >&2
    exit 70
  fi
fi
rm -f "$HOME_DIR/Library/LaunchAgents/$OLD_LABEL.plist"

# Copy to a sibling and verify there, then replace atomically. `ditto` preserves
# the Developer ID signature and notarization ticket; we never run codesign here.
STAGED="$BASE/.oab-computer.app.installing.$$"
BACKUP="$BASE/.oab-computer.app.previous.$$"
rm -rf "$STAGED" "$BACKUP"
/usr/bin/ditto "$SOURCE" "$STAGED"
if [ "${ALLOW_UNSIGNED:-0}" != "1" ]; then
  /usr/bin/codesign --verify --deep --strict "$STAGED"
fi
if [ -e "$APP" ]; then mv "$APP" "$BACKUP"; fi
mv "$STAGED" "$APP"
rm -rf "$BACKUP"

MCP_URL="https://$DNSNAME:$DIRECT_PORT/mcp"

# Build the plist with PlistBuddy rather than interpolated XML: paths/logins with
# XML metacharacters remain data, not markup.
rm -f "$PLIST"
/usr/bin/plutil -create xml1 "$PLIST"
PB=/usr/libexec/PlistBuddy
"$PB" -c "Add :Label string $LABEL" "$PLIST"
"$PB" -c 'Add :ProgramArguments array' "$PLIST"
ARGS=(
  "$APP/Contents/MacOS/oab-computer"
  --allow-login "$LOGIN"
  --token-file "$TOKEN_FILE"
  --menu-bar
  --direct-bind-port "$DIRECT_PORT"
  --public-url "$MCP_URL"
)
if [ "${SKIP_LAUNCH:-0}" != "1" ] && /bin/launchctl print "gui/$UID_/dev.openab.computer.pw-mcp" >/dev/null 2>&1; then
  ARGS+=(--upstream browser=http://127.0.0.1:8794/mcp)
elif [ "${TEST_WITH_UPSTREAM:-0}" = "1" ]; then
  ARGS+=(--upstream browser=http://127.0.0.1:8794/mcp)
fi
# Switchboard mode is configured by files, so an update keeps it: the URL in
# switchboard.url plus the secret in switchboard.secret turn it on, and
# switchboard.profile (observe|owner) optionally picks the profile. The retired
# `desktop` (#59) is written as `observe`, never `owner`, with a warning; the
# file itself is left as it is.
SB_DIR="$HOME_DIR/.config/oab-computer"
if [ -s "$SB_DIR/switchboard.url" ] && [ -s "$SB_DIR/switchboard.secret" ]; then
  SB_URL=$(/usr/bin/head -n 1 "$SB_DIR/switchboard.url" | /usr/bin/tr -d '[:space:]')
  ARGS+=(--switchboard "$SB_URL" --switchboard-secret-file "$SB_DIR/switchboard.secret")
  if [ -s "$SB_DIR/switchboard.profile" ]; then
    SB_PROFILE=$(/usr/bin/head -n 1 "$SB_DIR/switchboard.profile" | /usr/bin/tr -d '[:space:]')
    if [ "$SB_PROFILE" = "desktop" ]; then
      echo "installer: warning: $SB_DIR/switchboard.profile says 'desktop', which was removed (openab-computer#59); serving 'observe' (sys_info and screenshot only). Write 'observe' or 'owner' to that file and re-run the installer." >&2
      add_migration_note \
        "switchboard-profile-desktop" \
        "warning" \
        "Retired switchboard profile 'desktop' mapped to 'observe'" \
        "$SB_DIR/switchboard.profile says 'desktop', which was removed (openab-computer#59). Serving 'observe' (sys_info and screenshot only). Write 'observe' or 'owner' to that file and re-run the installer."
      SB_PROFILE=observe
    fi
    ARGS+=(--switchboard-profile "$SB_PROFILE")
  fi
  # ui_action set_value on secure fields is refused through the switchboard unless
  # switchboard.secure-set-value says `allow`: openab-sb audits call arguments
  # (redaction pending in openab-sb#16). Write `allow` only for a switchboard with
  # audit_args = false.
  if [ -s "$SB_DIR/switchboard.secure-set-value" ]; then
    SB_SECURE=$(/usr/bin/head -n 1 "$SB_DIR/switchboard.secure-set-value" | /usr/bin/tr -d '[:space:]')
    if [ "$SB_SECURE" = "allow" ]; then
      ARGS+=(--switchboard-allow-secure-set-value)
    else
      echo "installer: warning: $SB_DIR/switchboard.secure-set-value says '$SB_SECURE', not 'allow'; secure set_value stays refused through the switchboard." >&2
      add_migration_note \
        "switchboard-secure-set-value" \
        "warning" \
        "Switchboard secure set_value stays refused" \
        "$SB_DIR/switchboard.secure-set-value says '$SB_SECURE', not 'allow'; secure set_value stays refused through the switchboard."
    fi
  fi
fi
if [ -n "$MAX_LEASE" ]; then ARGS+=(--max-lease "$MAX_LEASE"); fi
for i in "${!ARGS[@]}"; do "$PB" -c "Add :ProgramArguments:$i string ${ARGS[$i]}" "$PLIST"; done
"$PB" -c 'Add :RunAtLoad bool true' "$PLIST"
"$PB" -c 'Add :KeepAlive bool true' "$PLIST"
"$PB" -c 'Add :ProcessType string Interactive' "$PLIST"
"$PB" -c "Add :StandardOutPath string $LOG_DIR/agent.log" "$PLIST"
"$PB" -c "Add :StandardErrorPath string $LOG_DIR/agent.log" "$PLIST"
/usr/bin/plutil -lint "$PLIST" >/dev/null

if is_pre_0_14 "$OLD_VERSION" || [ -n "$OLD_PLIST_RETIRED_FLAGS" ]; then
  add_migration_note \
    "loopback-retired-direct-bind" \
    "info" \
    "Direct-bind TLS (:$DIRECT_PORT) replaced loopback & tailscale serve (:8444)" \
    "OpenAB Computer now requires macOS 15+ and binds only your tailnet IPv4 address with TLS on port $DIRECT_PORT ($MCP_URL). The loopback HTTP listener (127.0.0.1:8795) and retired flags${OLD_PLIST_RETIRED_FLAGS:+ ($OLD_PLIST_RETIRED_FLAGS)} were removed, and your LaunchAgent plist ($PLIST) was rewritten. Re-apply any custom LaunchAgent flags if needed and update clients to $MCP_URL."
fi

if [ "${SKIP_TAILSCALE:-0}" != "1" ]; then
  SERVE_STATUS=$("$TS" serve status 2>/dev/null || true)
  # Only remove :8444 when it matches the historical app-created invariant:
  # single (tailnet only) stanza, never Funnel, single `|-- / proxy http://(127.0.0.1|[::1]|localhost):8795` handler with no subpath.
  SERVE_8444_RESULT=$(printf '%s\n' "$SERVE_STATUS" | /usr/bin/awk '
    BEGIN { in_8444=0; stanzas=0; handlers=0; matched=0; bad=0; other_8444=0; stanza=""; target="" }
    { sub(/\r$/, "") }
    /^[[:space:]]*$/ { in_8444=0; next }
    /^[^[:space:]|]/ {
      if ($0 ~ /^https:\/\/[^[:space:]]+:8444[[:space:]]+\(tailnet only\)[[:space:]]*$/) {
        stanzas++; in_8444=1
        stanza = $1
        next
      } else {
        in_8444=0
        if ($0 ~ /(^|[[:space:]]|https?:\/\/[^[:space:]]*|tcp:\/\/[^[:space:]]*|tls-terminated-tcp:\/\/[^[:space:]]*):8444([[:space:]\/]|$)/) {
          other_8444=1
        }
        next
      }
    }
    in_8444 {
      handlers++
      if ($0 ~ /^[[:space:]]*\|--[[:space:]]+\/[[:space:]]+proxy[[:space:]]+http:\/\/(127\.0\.0\.1|\[::1\]|localhost):8795[[:space:]]*$/) {
        matched++
        target = $4
      } else {
        bad=1
      }
      next
    }
    {
      if ($0 !~ /^[[:space:]]*\|--/ && $0 ~ /(^|[[:space:]]|https?:\/\/[^[:space:]]*|tcp:\/\/[^[:space:]]*|tls-terminated-tcp:\/\/[^[:space:]]*):8444([[:space:]\/]|$)/) {
        other_8444=1
      }
    }
    END {
      if (stanzas == 1 && handlers == 1 && matched == 1 && bad == 0 && other_8444 == 0) {
        print "owned|" stanza "|" target
      } else if (stanzas > 0 || other_8444 > 0) {
        print "other||"
      } else {
        print "none||"
      }
    }
  ')
  IFS='|' read -r SERVE_8444_KIND SERVE_STANZA_8444 SERVE_TARGET_8444 <<<"$SERVE_8444_RESULT"
  if [ "$SERVE_8444_KIND" = "owned" ] && "$TS" serve --https=8444 off >/dev/null 2>&1; then
    echo "installer: removed stale app-owned tailscale serve :8444 mapping ($SERVE_TARGET_8444)" >&2
    if ! append_serve_8444_audit "$SERVE_STANZA_8444" "$SERVE_TARGET_8444"; then
      echo "installer: WARNING: failed to record tailscale serve :8444 removal in $AUDIT_FILE" >&2
    fi
    add_migration_note \
      "tailscale-serve-8444-removed" \
      "info" \
      "Removed retired tailscale serve :8444 mapping" \
      "Removed the stale app-owned tailscale serve :8444 mapping ($SERVE_STANZA_8444 -> $SERVE_TARGET_8444) and recorded the removal in $AUDIT_FILE. Clients should connect to $MCP_URL instead."
  elif [ "$SERVE_8444_KIND" != "none" ]; then
    echo "installer: WARNING: pre-existing tailscale serve :8444 mapping is still active and forwards over loopback (left untouched by this installer). Remove it with:" >&2
    echo "  tailscale serve --https=8444 off" >&2
    add_migration_note \
      "tailscale-serve-8444-untouched" \
      "warning" \
      "Pre-existing tailscale serve :8444 mapping left untouched" \
      "A pre-existing tailscale serve :8444 mapping did not match the retired app-owned loopback route (or could not be removed) and was left untouched. If it is leftover from an earlier OpenAB Computer install, remove it manually: tailscale serve --https=8444 off"
  fi
fi

SIGNING_REQ_CHANGED=0
if [ -n "$OLD_REQ" ] && [ -n "$NEW_REQ" ] && [ "$OLD_REQ" != "$NEW_REQ" ]; then
  SIGNING_REQ_CHANGED=1
  add_migration_note \
    "signing-requirement-changed" \
    "warning" \
    "Code-signing requirement changed" \
    "The signing requirement changed; macOS may ask once to re-grant TCC permissions (Screen Recording, Accessibility, Full Disk Access). Future Developer-ID releases keep this requirement stable."
fi

# Write (or clear) pending GUI migration notes before bootstrapping the LaunchAgent so the app reads the
# final state without racing the installer. Failure is warn-and-continue so LaunchAgent bootstrap still runs.
if ! write_migration_notes; then
  echo "installer: WARNING: failed to update migration notes at $MIGRATION_NOTES_FILE" >&2
fi

if [ "${SKIP_LAUNCH:-0}" != "1" ]; then
  /bin/launchctl bootstrap "gui/$UID_" "$PLIST"
  AGENT_PID=$(/bin/launchctl print "gui/$UID_/$LABEL" 2>/dev/null | /usr/bin/awk '/pid = / { print $3; exit }' || true)
  DIRECT_READY=0
  if [ -n "$AGENT_PID" ]; then
    for _ in $(/usr/bin/seq 1 20); do
      if /usr/sbin/lsof -nP -a -p "$AGENT_PID" -iTCP:"$DIRECT_PORT" -sTCP:LISTEN >/dev/null 2>&1; then
        DIRECT_READY=1
        break
      fi
      sleep 0.25
    done
  fi
  if [ "$DIRECT_READY" != 1 ]; then
    echo "installer: WARNING: direct-bind listener on port $DIRECT_PORT is not listening yet (first certificate issuance may still be in progress); see $LOG_DIR/agent.log" >&2
  fi
fi

if [ "$SIGNING_REQ_CHANGED" = 1 ]; then
  echo "NOTE: the signing requirement changed; macOS may ask once to re-grant TCC permissions."
  echo "Future Developer-ID releases keep this requirement stable."
fi

echo "installed oab-computer $VERSION"
echo "  app: $APP"
echo "  login: $LOGIN"
if [ "${SKIP_LAUNCH:-0}" != "1" ] && [ "${DIRECT_READY:-0}" != "1" ]; then
  echo "  MCP: $MCP_URL (NOT yet listening on port $DIRECT_PORT; check $LOG_DIR/agent.log)"
else
  echo "  MCP: $MCP_URL (direct-bind TLS on port $DIRECT_PORT)"
fi
echo "  token: $TOKEN_FILE (copy it from the menu bar; not printed)"
echo "  first launch: use the Set Up Mac Permissions window (also in the menu bar) for optional TCC grants"
