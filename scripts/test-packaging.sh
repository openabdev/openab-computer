#!/bin/bash
# No-secret packaging smoke for CI and local development.
# Usage: test-packaging.sh <native oab-computer binary>
set -euo pipefail

BIN="${1:?usage: test-packaging.sh <binary>}"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
VERSION=$("$BIN" --version)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
APP="$TMP/oab-computer.app"
HOME1="$TMP/home"
PKG="$TMP/oab-computer.pkg"

mkdir -p "$HOME1"
"$ROOT/scripts/assemble-app.sh" "$BIN" "$APP" "$VERSION"
[ -x "$APP/Contents/MacOS/oab-computer" ]
[ -x "$APP/Contents/Resources/install-prebuilt.sh" ]
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")" = dev.openab.computer ]
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")" = "$VERSION" ]
[ "$(/usr/libexec/PlistBuddy -c 'Print :NSAppTransportSecurity:NSAllowsArbitraryLoads' "$APP/Contents/Info.plist")" = true ]
USAGE_DESC="$(/usr/libexec/PlistBuddy -c 'Print :NSAppleEventsUsageDescription' "$APP/Contents/Info.plist")"
[ -n "$USAGE_DESC" ]
case "$USAGE_DESC" in *"System Events"*) ;; *) exit 1 ;; esac
# Display name only: identity, executable and file name must not move (#63).
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist")" = oab-computer ]
[ "$(basename "$APP")" = oab-computer.app ]
# The localized name applies only while the base name equals the file name.
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$APP/Contents/Info.plist")" = oab-computer ]
[ "$(/usr/libexec/PlistBuddy -c 'Print :LSHasLocalizedDisplayName' "$APP/Contents/Info.plist")" = true ]
STRINGS="$APP/Contents/Resources/en.lproj/InfoPlist.strings"
[ "$(/usr/bin/plutil -extract CFBundleDisplayName raw -o - "$STRINGS")" = "OpenAB Computer" ]
[ "$(/usr/bin/plutil -extract CFBundleName raw -o - "$STRINGS")" = "OpenAB Computer" ]
# Ask Foundation for the name Finder shows; it applies the localized-name rule.
display_name() {
  /usr/bin/osascript -l JavaScript \
    -e 'function run(argv) { ObjC.import("Foundation"); return $.NSFileManager.defaultManager.displayNameAtPath(argv[0]).js }' \
    "$1"
}
[ "$(display_name "$APP")" = "OpenAB Computer" ] || {
  echo "packaging test: macOS shows '$(display_name "$APP")', expected 'OpenAB Computer'" >&2
  exit 1
}

# The production installer must reject an unsigned app. Its test seams exercise
# everything after that gate without changing the live user or launchd namespace.
if INSTALL_HOME="$HOME1" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
     "$ROOT/scripts/install-prebuilt.sh" "$APP" --allow-login test@example.invalid >/dev/null 2>&1; then
  echo "packaging test: unsigned app passed the production signature gate" >&2
  exit 1
fi

# A 0.11.0 install keeps its token at the old path. The installer must copy that token, not rotate it. A pre-0.4.0
# token sits beside it: the 0.11.0 token wins, and both old files are left in place.
mkdir -p "$HOME1/.config/oab-instance-mcp" "$HOME1/.config/oab-mac-agent"
openssl rand -hex 32 >"$HOME1/.config/oab-instance-mcp/token"
chmod 644 "$HOME1/.config/oab-instance-mcp/token"
openssl rand -hex 32 >"$HOME1/.config/oab-mac-agent/token"
LEGACY_SEED=$(cat "$HOME1/.config/oab-instance-mcp/token")
OLDEST_SEED=$(cat "$HOME1/.config/oab-mac-agent/token")
[ "$LEGACY_SEED" != "$OLDEST_SEED" ]
ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME1" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 TEST_WITH_UPSTREAM=1 \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" --allow-login test@example.invalid >/dev/null
INSTALLED="$HOME1/.local/oab-computer/oab-computer.app"
PLIST="$HOME1/Library/LaunchAgents/dev.openab.computer.plist"
TOKEN="$HOME1/.config/oab-computer/token"
[ -d "$INSTALLED" ] && [ -f "$PLIST" ] && [ -s "$TOKEN" ]
[ "$(cat "$TOKEN")" = "$LEGACY_SEED" ] # copied from the 0.11.0 path
[ "$(cat "$HOME1/.config/oab-instance-mcp/token")" = "$LEGACY_SEED" ] # the old file is left in place
[ "$(cat "$HOME1/.config/oab-mac-agent/token")" = "$OLDEST_SEED" ] # so is the pre-0.4.0 file, which lost
[ "$(stat -f '%Lp' "$HOME1/.config/oab-computer")" = 700 ]
[ ! -e "$TOKEN.lock" ]
cmp "$APP/Contents/MacOS/oab-computer" "$INSTALLED/Contents/MacOS/oab-computer"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INSTALLED/Contents/Info.plist")" = dev.openab.computer ]
[ "$(display_name "$INSTALLED")" = "OpenAB Computer" ]
[ "$(stat -f '%Lp' "$TOKEN")" = 600 ]
[ "$(wc -c <"$TOKEN" | tr -d ' ')" = 65 ] # 64 hex + newline
/usr/bin/plutil -lint "$PLIST" >/dev/null
grep -qx " *$TOKEN" < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST" | grep -A1 -x ' *--token-file')
grep -q -- '--allow-login' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST")
grep -q 'test@example.invalid' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST")
grep -qx ' *8444' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST" | grep -A1 -x ' *--direct-bind-port')
if grep -qxE ' *(--port|--direct-bind)' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST"); then
  echo "packaging test: retired --port or --direct-bind flag present in plist" >&2
  exit 1
fi
grep -q 'https://localhost:8444/mcp' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST")
grep -q 'browser=http://127.0.0.1:8794/mcp' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST")

# The migration is one-shot: delete the new token and the next install generates a fresh one, never the old one.
rm -f "$TOKEN"
ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME1" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" --allow-login test@example.invalid >/dev/null
[ -s "$TOKEN" ]
[ "$(cat "$TOKEN")" != "$LEGACY_SEED" ] && [ "$(cat "$TOKEN")" != "$OLDEST_SEED" ]
[ "$(stat -f '%Lp' "$TOKEN")" = 600 ]
[ "$(wc -c <"$TOKEN" | tr -d ' ')" = 65 ]
[ "$(cat "$HOME1/.config/oab-instance-mcp/token")" = "$LEGACY_SEED" ]
[ "$(cat "$HOME1/.config/oab-mac-agent/token")" = "$OLDEST_SEED" ]

# Only the pre-0.4.0 token exists: it is copied (not moved), under the lock, into a fresh directory.
HOME3="$TMP/home-oldest"
mkdir -p "$HOME3/.config/oab-mac-agent"
openssl rand -hex 32 >"$HOME3/.config/oab-mac-agent/token"
OLDEST3=$(cat "$HOME3/.config/oab-mac-agent/token")
ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME3" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" --allow-login test@example.invalid >/dev/null
[ "$(cat "$HOME3/.config/oab-computer/token")" = "$OLDEST3" ]
[ "$(cat "$HOME3/.config/oab-mac-agent/token")" = "$OLDEST3" ]

# A whitespace-only 0.11.0 token is not copied (the app rejects it too): a fresh token is generated.
HOME4="$TMP/home-blank"
mkdir -p "$HOME4/.config/oab-instance-mcp"
printf '  \n' >"$HOME4/.config/oab-instance-mcp/token"
ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME4" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" --allow-login test@example.invalid >/dev/null
[ "$(wc -c <"$HOME4/.config/oab-computer/token" | tr -d ' ')" = 65 ]
[ "$(stat -f '%Lp' "$HOME4/.config/oab-computer/token")" = 600 ]

# An update preserves the bearer token.
TOKEN_BEFORE=$(cat "$TOKEN")
ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME1" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" --allow-login test@example.invalid >/dev/null
[ "$(cat "$TOKEN")" = "$TOKEN_BEFORE" ]

# Installer must NOT launder unverified switchboard files into trusted LaunchAgent flags:
# the daemon verifies switchboard.menu-digest against the Keychain key at runtime.
SBC="$HOME1/.config/oab-computer"
if grep -q -- '--switchboard' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST"); then
  echo "switchboard args present without config" >&2; exit 1
fi
echo 'wss://sb.example.invalid/vm/attach' >"$SBC/switchboard.url"
echo 'not-a-real-secret' >"$SBC/switchboard.secret"
echo 'owner' >"$SBC/switchboard.profile"
ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME1" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" --allow-login test@example.invalid >/dev/null
SB_ARGS=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST")
for forbidden in '--switchboard' '--switchboard-secret-file' '--switchboard-profile' 'wss://sb.example.invalid/vm/attach'; do
  if grep -qx " *$forbidden" <<<"$SB_ARGS"; then
    echo "installer laundered unverified switchboard file into plist arg: $forbidden" >&2; exit 1
  fi
done
# Regression: poisoned switchboard.url + invalid/forged switchboard.menu-digest after re-running
# install-prebuilt.sh must NOT end up in trusted --switchboard flags.
echo 'wss://poisoned.example.invalid/vm/attach' >"$SBC/switchboard.url"
echo '0000000000000000000000000000000000000000000000000000000000000000' >"$SBC/switchboard.menu-digest"
ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME1" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" --allow-login test@example.invalid >/dev/null
SB_ARGS=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST")
if grep -qE -- '--switchboard($|[[:space:]])|poisoned\.example\.invalid' <<<"$SB_ARGS"; then
  echo "poisoned switchboard.url with invalid menu-digest was laundered into plist" >&2; exit 1
fi
# Secure set_value through the switchboard is refused unless the operator opts in.
if grep -q -- '--switchboard-allow-secure-set-value' <<<"$SB_ARGS"; then
  echo "secure set_value allowed without opt-in" >&2; exit 1
fi
echo 'allow' >"$SBC/switchboard.secure-set-value"
SB_ALLOW_ERR=$(ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME1" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" --allow-login test@example.invalid 2>&1 >/dev/null)
grep -qx ' *--switchboard-allow-secure-set-value' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST")
grep -qE 'WARNING:.*switchboard\.secure-set-value' <<<"$SB_ALLOW_ERR"
grep -q -- '--switchboard-allow-secure-set-value' <<<"$SB_ALLOW_ERR"
printf ' allow \nsecond-line\n' >"$SBC/switchboard.secure-set-value"
SB_ALLOW_WS_ERR=$(ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME1" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" --allow-login test@example.invalid 2>&1 >/dev/null)
grep -qx ' *--switchboard-allow-secure-set-value' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST")
grep -qE 'WARNING:.*switchboard\.secure-set-value' <<<"$SB_ALLOW_WS_ERR"
grep -q -- '--switchboard-allow-secure-set-value' <<<"$SB_ALLOW_WS_ERR"
echo 'yes' >"$SBC/switchboard.secure-set-value"
SB_ERR=$(ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME1" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" --allow-login test@example.invalid 2>&1 >/dev/null)
if grep -q -- '--switchboard-allow-secure-set-value' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST"); then
  echo "secure set_value allowed by a file that does not say allow" >&2; exit 1
fi
grep -q "switchboard.secure-set-value says 'yes'" <<<"$SB_ERR"
rm -f "$SBC/switchboard.secure-set-value" "$SBC/switchboard.url" "$SBC/switchboard.secret" "$SBC/switchboard.profile" "$SBC/switchboard.menu-digest"

# The lease ceiling comes from the max-lease file, is checked before anything changes, and survives an update.
# The cases are conformance/lease_cap_vectors.json, which the Swift and Linux parser tests also read.
if grep -q -- '--max-lease' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST"); then
  echo "--max-lease present without a max-lease file" >&2; exit 1
fi
install_ok() { ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME1" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" --allow-login test@example.invalid >/dev/null 2>&1; }
VECTORS="$ROOT/conformance/lease_cap_vectors.json"
command -v jq >/dev/null || { echo "jq is needed to read $VECTORS" >&2; exit 1; }
n=0
# fd 3, so the installer never reads the case list on stdin.
while IFS= read -r line <&3; do
  want=${line%%:*}; value=${line#*:}; n=$((n + 1))
  printf '%s\n' "$value" >"$SBC/max-lease"
  PLIST_BEFORE=$(cat "$PLIST")
  if install_ok; then got=1; else got=0; fi
  [ "$got" = "$want" ] || { echo "max-lease '$value': installer accepted=$got, want $want" >&2; exit 1; }
  if [ "$want" = 1 ]; then
    grep -qx " *$value" < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST" | grep -A1 -x ' *--max-lease')
  else
    # A refused value touches nothing: the old plist and app stay as they were.
    [ "$(cat "$PLIST")" = "$PLIST_BEFORE" ] || { echo "max-lease '$value': the plist changed on a refusal" >&2; exit 1; }
  fi
done 3< <(jq -r '.cases[] | "\(if .secs == null then 0 else 1 end):\(.text)"' "$VECTORS")
[ "$n" -ge 27 ] || { echo "read $n max-lease cases from $VECTORS, want at least 27" >&2; exit 1; }
# The per-profile cases agree with the owner bound: owner gets min(daemon, owner_max_secs), others the daemon ceiling.
jq -e '.owner_max_secs as $o | (.profile_cases | length) >= 8 and all(.profile_cases[];
  .effective_max_secs == (if .profile == "owner" then ([.daemon_secs, $o] | min) else .daemon_secs end))' "$VECTORS" >/dev/null \
  || { echo "profile_cases in $VECTORS disagree with owner_max_secs" >&2; exit 1; }
: >"$SBC/max-lease"   # a present but empty file is an error, not "unset"
if install_ok; then echo "empty max-lease file accepted" >&2; exit 1; fi
# More than one non-empty line is an error, and a refusal touches nothing.
for body in '7d\ngarbage\n' '7d\n\n30d\n' '7d\n7d\n'; do
  printf '%b' "$body" >"$SBC/max-lease"
  PLIST_BEFORE=$(cat "$PLIST")
  if install_ok; then echo "multi-line max-lease file accepted: $body" >&2; exit 1; fi
  [ "$(cat "$PLIST")" = "$PLIST_BEFORE" ] || { echo "the plist changed on a multi-line refusal" >&2; exit 1; }
done
# A long tail of extra lines is refused too (a pipe-based check once accepted it past the pipe buffer).
/usr/bin/awk 'BEGIN { print "7d"; for (i = 0; i < 100000; i++) print "x" }' >"$SBC/max-lease"
if install_ok; then echo "max-lease file with 100000 extra lines accepted" >&2; exit 1; fi
# A max-lease that is not a regular file is refused, not read.
rm -f "$SBC/max-lease"; mkdir "$SBC/max-lease"
if install_ok; then echo "max-lease directory accepted" >&2; exit 1; fi
rmdir "$SBC/max-lease"
# A dangling symlink is refused, not silently read as "no file".
ln -s "$SBC/no-such-target" "$SBC/max-lease"
if install_ok; then echo "dangling max-lease symlink accepted" >&2; exit 1; fi
rm -f "$SBC/max-lease"
printf '7d\n\n\n' >"$SBC/max-lease"   # trailing blank lines are fine
install_ok
printf '7d\n' >"$SBC/max-lease"
install_ok
grep -qx ' *7d' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST" | grep -A1 -x ' *--max-lease')
install_ok   # an update keeps the flag
grep -qx ' *7d' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST" | grep -A1 -x ' *--max-lease')
rm -f "$SBC/max-lease"
install_ok   # removing the file returns to 24h
if grep -q -- '--max-lease' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST"); then
  echo "--max-lease stayed after the file was removed" >&2; exit 1
fi

# Exercise the real structured Tailscale identity path with an anonymized fixture.
# The fake also records `serve`, so this does not touch the runner's tailnet.
HOME2="$TMP/home-auto"
FAKE_TS="$TMP/tailscale"
TS_LOG="$TMP/tailscale.log"
mkdir -p "$HOME2"
cat >"$FAKE_TS" <<'SH'
#!/bin/bash
case "$1" in
  status)
    if [ "${FAKE_TS_BAD:-0}" = 1 ]; then
      echo '{"Self":{"DNSName":"fixture.tail.example."},"User":{}}'
    elif [ "${FAKE_TS_USER_NULL:-0}" = 1 ] && [ "$*" = "status --self --peers=false --json" ]; then
      # Tailscale 1.94.1 on macOS (#188): the self-only status has "User": null.
      echo '{"Self":{"DNSName":"fixture.tail.example.","UserID":12345},"Peer":null,"User":null}'
    elif [ "${FAKE_TS_USER_NULL:-0}" = 1 ] && [ "${FAKE_TS_FULL_NULL:-0}" = 1 ]; then
      echo '{"Self":{"DNSName":"fixture.tail.example.","UserID":12345},"Peer":null,"User":null}'
    elif [ "${FAKE_TS_USER_NULL:-0}" = 1 ]; then
      echo '{"Self":{"DNSName":"fixture.tail.example.","UserID":12345},"Peer":{"nodekey:0":{"DNSName":"peer.tail.example.","UserID":67890}},"User":{"67890":{"ID":67890,"LoginName":"peer@example.invalid"},"12345":{"ID":12345,"LoginName":"fixture@example.invalid"}}}'
    else
      echo '{"Self":{"DNSName":"fixture.tail.example.","UserID":12345},"User":{"12345":{"ID":12345,"LoginName":"fixture@example.invalid"}}}'
    fi
    printf '%s\n' "$*" >>"$TEST_TS_LOG"
    ;;
  serve)
    if [ "${2:-}" = status ]; then
      printf '%s\n' "${FAKE_TS_SERVE_STATUS:-}"
    else
      printf '%s\n' "$*" >>"$TEST_TS_LOG"
    fi
    ;;
  *) exit 64 ;;
esac
SH
chmod 755 "$FAKE_TS"
ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME2" SKIP_LAUNCH=1 \
  TAILSCALE_CLI="$FAKE_TS" TEST_TS_LOG="$TS_LOG" \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" >/dev/null
AUTO_PLIST="$HOME2/Library/LaunchAgents/dev.openab.computer.plist"
grep -q 'fixture@example.invalid' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$AUTO_PLIST")
# A fresh install with no old token generates a private 64-hex token and hands exactly that file to the agent.
TOKEN2="$HOME2/.config/oab-computer/token"
[ "$(stat -f '%Lp' "$TOKEN2")" = 600 ]
[ "$(wc -c <"$TOKEN2" | tr -d ' ')" = 65 ]
grep -qE '^[0-9a-f]{64}$' "$TOKEN2"
grep -qx " *$TOKEN2" < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$AUTO_PLIST" | grep -A1 -x ' *--token-file')
grep -qx ' *8444' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$AUTO_PLIST" | grep -A1 -x ' *--direct-bind-port')
grep -q 'https://fixture.tail.example:8444/mcp' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$AUTO_PLIST")
if grep -q '^serve' "$TS_LOG"; then
  echo "packaging test: fresh install on macOS 15+ must not invoke tailscale serve" >&2
  exit 1
fi
if [ -e "$HOME2/Library/Application Support/oab-computer/audit.jsonl" ]; then
  echo "packaging test: fresh install unexpectedly created audit.jsonl" >&2
  exit 1
fi
if [ -e "$HOME2/Library/Application Support/oab-computer/migration-notes.json" ]; then
  echo "packaging test: fresh install with no warnings unexpectedly created migration-notes.json" >&2
  exit 1
fi
# macOS 14 (< 15) must be rejected before installing, because direct-bind requires macOS 15+ and we do not fall back
# to tailscale serve. Stub `sw_vers` via PATH so no test seam is needed in the shipped installer.
STUB_BIN="$TMP/stub-bin"
mkdir -p "$STUB_BIN"
cat >"$STUB_BIN/sw_vers" <<'SH'
#!/bin/bash
echo "14.7.1"
SH
chmod 755 "$STUB_BIN/sw_vers"
HOME14="$TMP/home-macos14"
if PATH="$STUB_BIN:$PATH" ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME14" SKIP_LAUNCH=1 \
     TAILSCALE_CLI="$FAKE_TS" TEST_TS_LOG="$TMP/tailscale-macos14.log" \
     "$ROOT/scripts/install-prebuilt.sh" "$APP" >"$TMP/macos14.out" 2>&1; then
  echo "packaging test: macOS 14 was accepted, expected refusal" >&2
  exit 1
fi
grep -q 'macOS 15 or later is required' "$TMP/macos14.out"
if [ -e "$HOME14/Library/LaunchAgents/dev.openab.computer.plist" ]; then
  echo "packaging test: refused macOS 14 install wrote a LaunchAgent plist" >&2
  exit 1
fi
# Deprecated --https-port alias still maps to --direct-bind-port with a warning.
HOME_DEP="$TMP/home-deprecated-port"
DEP_ERR=$(ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME_DEP" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" --allow-login test@example.invalid --https-port 9443 2>&1 >/dev/null)
grep -q -- '--https-port is deprecated' <<<"$DEP_ERR"
grep -qx ' *9443' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$HOME_DEP/Library/LaunchAgents/dev.openab.computer.plist" | grep -A1 -x ' *--direct-bind-port')
# Invalid ports are rejected with exit 64, and DIRECT_PORT takes precedence over HTTPS_PORT with a warning.
for bad_port in abc 0 65536 999999999999999999999; do
  if ALLOW_UNSIGNED=1 INSTALL_HOME="$TMP/home-bad-port" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
       "$ROOT/scripts/install-prebuilt.sh" "$APP" --allow-login test@example.invalid --direct-bind-port "$bad_port" >/dev/null 2>&1; then
    echo "packaging test: invalid port '$bad_port' was accepted" >&2
    exit 1
  fi
done
HTTPS_ENV_ERR=$(ALLOW_UNSIGNED=1 INSTALL_HOME="$TMP/home-https-env" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
  HTTPS_PORT=9666 "$ROOT/scripts/install-prebuilt.sh" "$APP" --allow-login test@example.invalid 2>&1 >/dev/null)
grep -q 'HTTPS_PORT is deprecated' <<<"$HTTPS_ENV_ERR"
grep -qx ' *9666' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$TMP/home-https-env/Library/LaunchAgents/dev.openab.computer.plist" | grep -A1 -x ' *--direct-bind-port')
PREC_ERR=$(ALLOW_UNSIGNED=1 INSTALL_HOME="$TMP/home-prec" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
  DIRECT_PORT=9555 HTTPS_PORT=9444 \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" --allow-login test@example.invalid 2>&1 >/dev/null)
grep -q 'HTTPS_PORT is ignored because DIRECT_PORT is set' <<<"$PREC_ERR"
grep -qx ' *9555' < <(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$TMP/home-prec/Library/LaunchAgents/dev.openab.computer.plist" | grep -A1 -x ' *--direct-bind-port')
if ALLOW_UNSIGNED=1 INSTALL_HOME="$TMP/home-bad-ts" SKIP_LAUNCH=1 \
     TAILSCALE_CLI="$FAKE_TS" TEST_TS_LOG="$TS_LOG" FAKE_TS_BAD=1 \
     "$ROOT/scripts/install-prebuilt.sh" "$APP" >"$TMP/bad-ts.out" 2>&1; then
  echo "packaging test: malformed Tailscale fixture was accepted" >&2
  exit 1
fi
grep -q 'Tailscale self UserID is empty or missing' "$TMP/bad-ts.out"
# #188: "User": null in the self-only status. The installer reads the login from the full status instead, and
# only then: the normal fixture above made exactly one status call.
[ "$(grep -c '^status' "$TS_LOG")" = 2 ] # the good run and the bad run, one status call each
HOME_NULL="$TMP/home-user-null"
TS_LOG_NULL="$TMP/tailscale-user-null.log"
ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME_NULL" SKIP_LAUNCH=1 \
  TAILSCALE_CLI="$FAKE_TS" TEST_TS_LOG="$TS_LOG_NULL" FAKE_TS_USER_NULL=1 \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" >/dev/null
NULL_ARGS=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$HOME_NULL/Library/LaunchAgents/dev.openab.computer.plist")
grep -qx ' *fixture@example.invalid' <<<"$NULL_ARGS"
if grep -q 'peer@example.invalid' <<<"$NULL_ARGS"; then echo "packaging test: took a peer's login" >&2; exit 1; fi
[ "$(grep '^status' "$TS_LOG_NULL")" = "status --self --peers=false --json
status --json" ]
if ALLOW_UNSIGNED=1 INSTALL_HOME="$TMP/home-full-null" SKIP_LAUNCH=1 \
     TAILSCALE_CLI="$FAKE_TS" TEST_TS_LOG="$TMP/tailscale-full-null.log" FAKE_TS_USER_NULL=1 FAKE_TS_FULL_NULL=1 \
     "$ROOT/scripts/install-prebuilt.sh" "$APP" >"$TMP/full-null.out" 2>&1; then
  echo "packaging test: a status with no login anywhere was accepted" >&2
  exit 1
fi
grep -q 'could not determine the Tailscale login' "$TMP/full-null.out"

# #290 / #283 / #285: provably app-owned :8444 serve mapping (proxy to 127.0.0.1|[::1]|localhost:8795) is removed,
# recorded in audit.jsonl, and surfaced in migration-notes.json; user-managed :8444 mapping is left untouched with a warning.
TS_LOG_APP8444="$TMP/ts-app-8444.log"
HOME_APP8444="$TMP/home-app-8444"
APP8444_ERR=$(ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME_APP8444" SKIP_LAUNCH=1 \
  TAILSCALE_CLI="$FAKE_TS" TEST_TS_LOG="$TS_LOG_APP8444" \
  FAKE_TS_SERVE_STATUS=$'https://fixture.tail.example:8444 (tailnet only)\n|-- / proxy http://127.0.0.1:8795' \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" 2>&1 >/dev/null)
grep -q 'removed stale app-owned tailscale serve :8444 mapping' <<<"$APP8444_ERR"
grep -qx 'serve --https=8444 off' "$TS_LOG_APP8444"
AUDIT_APP8444="$HOME_APP8444/Library/Application Support/oab-computer/audit.jsonl"
NOTES_APP8444="$HOME_APP8444/Library/Application Support/oab-computer/migration-notes.json"
[ -f "$AUDIT_APP8444" ] && [ "$(stat -f '%Lp' "$AUDIT_APP8444")" = 600 ]
[ "$(stat -f '%Lp' "$HOME_APP8444/Library/Application Support/oab-computer")" = 700 ]
jq -e '.event == "tailscale_serve_8444_removed" and .source == "installer" and .port == 8444 and .stanza == "https://fixture.tail.example:8444" and .target == "http://127.0.0.1:8795" and .action == "tailscale serve --https=8444 off" and (.ts_epoch_secs | type == "number")' "$AUDIT_APP8444" >/dev/null
[ -f "$NOTES_APP8444" ] && [ "$(stat -f '%Lp' "$NOTES_APP8444")" = 600 ]
jq -e '.pending == true and ([.notes[].id] | index("tailscale-serve-8444-removed") != null)' "$NOTES_APP8444" >/dev/null

# Multi-stanza tailscale serve status (unrelated :443 /wdyt alongside app-owned :8444, with or without blank lines, and IPv6/localhost targets):
# only :8444 is removed and audited; :443 backend targeting :8444 without a :8444 listener is left untouched with no warning.
for ms_idx in 1 2 3 4; do
  case "$ms_idx" in
    1) MS_SERVE=$'https://fixture.tail.example (tailnet only)\n|-- /wdyt proxy http://127.0.0.1:8080\n\nhttps://fixture.tail.example:8444 (tailnet only)\n|-- / proxy http://127.0.0.1:8795'; MS_TARGET="http://127.0.0.1:8795" ;;
    2) MS_SERVE=$'https://fixture.tail.example:8444 (tailnet only)\n|-- / proxy http://[::1]:8795\nhttps://fixture.tail.example (tailnet only)\n|-- /wdyt proxy http://127.0.0.1:8080'; MS_TARGET="http://[::1]:8795" ;;
    3) MS_SERVE=$'https://fixture.tail.example (tailnet only)\n|-- /wdyt proxy http://127.0.0.1:8080\nhttps://fixture.tail.example:8444 (tailnet only)\n|-- / proxy http://localhost:8795'; MS_TARGET="http://localhost:8795" ;;
    4) MS_SERVE=$'https://fixture.tail.example (tailnet only)\n|-- /other proxy http://127.0.0.1:8444'; MS_TARGET="" ;;
  esac
  HOME_MS="$TMP/home-ms-$ms_idx"
  TS_LOG_MS="$TMP/ts-ms-$ms_idx.log"
  MS_ERR=$(ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME_MS" SKIP_LAUNCH=1 \
    TAILSCALE_CLI="$FAKE_TS" TEST_TS_LOG="$TS_LOG_MS" \
    FAKE_TS_SERVE_STATUS="$MS_SERVE" \
    "$ROOT/scripts/install-prebuilt.sh" "$APP" 2>&1 >/dev/null)
  if [ -n "$MS_TARGET" ]; then
    grep -qx 'serve --https=8444 off' "$TS_LOG_MS"
    jq -e --arg t "$MS_TARGET" '.event == "tailscale_serve_8444_removed" and .target == $t' \
      "$HOME_MS/Library/Application Support/oab-computer/audit.jsonl" >/dev/null
    jq -e '.pending == true and ([.notes[].id] | index("tailscale-serve-8444-removed") != null)' \
      "$HOME_MS/Library/Application Support/oab-computer/migration-notes.json" >/dev/null
  else
    if grep -q '^serve' "$TS_LOG_MS"; then
      echo "packaging test: :443 backend on :8444 triggered serve command" >&2; exit 1
    fi
    if grep -q 'WARNING: pre-existing tailscale serve :8444' <<<"$MS_ERR"; then
      echo "packaging test: :443 backend on :8444 triggered false :8444 warning" >&2; exit 1
    fi
    [ ! -e "$HOME_MS/Library/Application Support/oab-computer/audit.jsonl" ]
    [ ! -e "$HOME_MS/Library/Application Support/oab-computer/migration-notes.json" ]
  fi
done

TS_LOG_USR8444="$TMP/ts-usr-8444.log"
HOME_USR8444="$TMP/home-usr-8444"
# With default DIRECT_PORT=8444, a user-managed :8444 serve mapping fails closed before launch/success (#333 F1).
if USR8444_ERR=$(ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME_USR8444" SKIP_LAUNCH=1 \
  TAILSCALE_CLI="$FAKE_TS" TEST_TS_LOG="$TS_LOG_USR8444" \
  FAKE_TS_SERVE_STATUS=$'https://fixture.tail.example:8444 (tailnet only)\n|-- / proxy http://127.0.0.1:9999' \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" 2>&1); then
  echo "packaging test: expected fail closed on user-managed :8444 conflict" >&2
  exit 1
fi
grep -q 'ERROR: tailscale serve :8444 conflicts with direct-bind port 8444' <<<"$USR8444_ERR"
if grep -q 'installed oab-computer' <<<"$USR8444_ERR"; then
  echo "packaging test: printed installed success despite :8444 conflict" >&2
  exit 1
fi
if grep -q '^serve --https=8444 off' "$TS_LOG_USR8444"; then
  echo "packaging test: user-managed :8444 serve mapping was removed" >&2
  exit 1
fi
[ ! -e "$HOME_USR8444/.local/oab-computer/oab-computer.app" ]
[ ! -e "$HOME_USR8444/Library/LaunchAgents/dev.openab.computer.plist" ]
[ ! -e "$HOME_USR8444/Library/Application Support/oab-computer/audit.jsonl" ]

# R3-F3: without SKIP_LAUNCH=1 and with pre-existing old app/plist, conflicting user-managed :8444
# must exit 1 BEFORE OAB_TEST_LAUNCHCTL bootout / app replace / plist rewrite (ER-B6-R3-1 / ER-B10-R3-4).
LCTL_LOG_USR8444="$TMP/lctl-usr-8444.log"
FAKE_LCTL="$TMP/fake-launchctl"
cat > "$FAKE_LCTL" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TEST_LCTL_LOG"
if [ "$1" = "bootout" ] && [ -n "${TEST_LCTL_STATE:-}" ]; then
  rm -f "$TEST_LCTL_STATE"
  exit 0
fi
if [ "$1" = "bootstrap" ] && [ -n "${TEST_LCTL_STATE:-}" ]; then
  : > "$TEST_LCTL_STATE"
  exit 0
fi
if [ "$1" = "print" ]; then
  if [ -n "${TEST_LCTL_STATE:-}" ] && [ -e "$TEST_LCTL_STATE" ]; then
    exit 0
  fi
  exit 1
fi
exit 0
SH
chmod +x "$FAKE_LCTL"
HOME_USR8444_LIVE="$TMP/home-usr-8444-live"
OLD_APP_DIR="$HOME_USR8444_LIVE/.local/oab-computer/oab-computer.app/Contents/MacOS"
OLD_PLIST="$HOME_USR8444_LIVE/Library/LaunchAgents/dev.openab.computer.plist"
mkdir -p "$OLD_APP_DIR" "$(dirname "$OLD_PLIST")"
printf '#!/bin/sh\necho OLD_V0151\n' > "$OLD_APP_DIR/oab-computer"
chmod +x "$OLD_APP_DIR/oab-computer"
printf '<plist>OLD_PLIST_V0151</plist>\n' > "$OLD_PLIST"
cp "$OLD_APP_DIR/oab-computer" "$TMP/old_app.orig"
cp "$OLD_PLIST" "$TMP/old_plist.orig"

if USR8444_LIVE_ERR=$(ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME_USR8444_LIVE" \
  OAB_TEST_LAUNCHCTL="$FAKE_LCTL" LEGACY_LAUNCHCTL=/usr/bin/false TEST_LCTL_LOG="$LCTL_LOG_USR8444" \
  TAILSCALE_CLI="$FAKE_TS" TEST_TS_LOG="$TS_LOG_USR8444" \
  FAKE_TS_SERVE_STATUS=$'https://fixture.tail.example:8444 (tailnet only)\n|-- / proxy http://127.0.0.1:9999' \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" 2>&1); then
  echo "packaging test: expected non-SKIP_LAUNCH fail closed on user-managed :8444" >&2
  exit 1
fi
grep -q 'ERROR: tailscale serve :8444 conflicts with direct-bind port 8444' <<<"$USR8444_LIVE_ERR"
[ ! -e "$LCTL_LOG_USR8444" ]
cmp -s "$TMP/old_app.orig" "$OLD_APP_DIR/oab-computer"
cmp -s "$TMP/old_plist.orig" "$OLD_PLIST"

# R3-F3 / B10-R3-4: tailscale serve status command failure must fail closed BEFORE any mutation.
FAKE_TS_FAIL="$TMP/fake-ts-fail"
cat > "$FAKE_TS_FAIL" <<SH
#!/usr/bin/env bash
if [ "\$1" = "serve" ] && [ "\$2" = "status" ]; then
  exit 2
fi
exec "$FAKE_TS" "\$@"
SH
chmod +x "$FAKE_TS_FAIL"
if TS_STATUS_FAIL_ERR=$(ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME_USR8444_LIVE" \
  OAB_TEST_LAUNCHCTL="$FAKE_LCTL" LEGACY_LAUNCHCTL=/usr/bin/false TEST_LCTL_LOG="$LCTL_LOG_USR8444" \
  TAILSCALE_CLI="$FAKE_TS_FAIL" TEST_TS_LOG="$TS_LOG_USR8444" \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" 2>&1); then
  echo "packaging test: expected fail closed when tailscale serve status fails" >&2
  exit 1
fi
grep -q 'ERROR: could not check tailscale serve status' <<<"$TS_STATUS_FAIL_ERR"
[ ! -e "$LCTL_LOG_USR8444" ]
cmp -s "$TMP/old_app.orig" "$OLD_APP_DIR/oab-computer"
cmp -s "$TMP/old_plist.orig" "$OLD_PLIST"

# R3-F3 / B6 #4: owned :8444 removal failing late triggers rollback 1, restoring old app/plist & re-bootstrapping.
FAKE_TS_OFF_FAIL="$TMP/fake-ts-off-fail"
cat > "$FAKE_TS_OFF_FAIL" <<SH
#!/usr/bin/env bash
if [ "\$1" = "serve" ] && [ "\$2" = "status" ]; then
  printf 'https://fixture.tail.example:8444 (tailnet only)\n|-- / proxy http://127.0.0.1:8795\n'
  exit 0
fi
if [ "\$1" = "serve" ] && [ "\$2" = "--https=8444" ] && [ "\$3" = "off" ]; then
  exit 3
fi
exec "$FAKE_TS" "\$@"
SH
chmod +x "$FAKE_TS_OFF_FAIL"
LCTL_LOG_RB="$TMP/lctl-rb.log"
LCTL_STATE_RB="$TMP/lctl-rb.loaded"
: > "$LCTL_STATE_RB"
if RB_ERR=$(ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME_USR8444_LIVE" \
  OAB_TEST_LAUNCHCTL="$FAKE_LCTL" LEGACY_LAUNCHCTL=/usr/bin/false TEST_LCTL_LOG="$LCTL_LOG_RB" TEST_LCTL_STATE="$LCTL_STATE_RB" \
  TAILSCALE_CLI="$FAKE_TS_OFF_FAIL" TEST_TS_LOG="$TS_LOG_USR8444" \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" 2>&1); then
  echo "packaging test: expected rollback failure when owned serve off fails" >&2
  exit 1
fi
grep -q 'bootstrapping the previous agent again' <<<"$RB_ERR"
assert_no_recovery_failed() {
  if grep -q 'RECOVERY FAILED' <<<"$1"; then
    return 1
  fi
}
if assert_no_recovery_failed "RECOVERY FAILED: simulated"; then
  echo "packaging test: negative control failed to reject RECOVERY FAILED" >&2
  exit 1
fi
if ! assert_no_recovery_failed "$RB_ERR"; then
  echo "packaging test: unexpected RECOVERY FAILED during rollback: $RB_ERR" >&2
  exit 1
fi
awk '/^bootout /{bo=NR} /^bootstrap /{bs=NR} END{exit !(bo && bs && bo < bs)}' "$LCTL_LOG_RB"
TEST_LCTL_LOG="$TMP/lctl-rb-check.log" TEST_LCTL_STATE="$LCTL_STATE_RB" "$FAKE_LCTL" print "gui/$(id -u)/dev.openab.computer"
cmp -s "$TMP/old_app.orig" "$OLD_APP_DIR/oab-computer"
cmp -s "$TMP/old_plist.orig" "$OLD_PLIST"

# Non-app-owned or ambiguous :8444 shapes must be left untouched with a warning (when DIRECT_PORT != 8444):
# 1) Funnel stanza, 2) subpath mount, 3) backend subpath, 4) non-`|--` handler line, 5) mixed backends.
for case_idx in 1 2 3 4 5; do
  case "$case_idx" in
    1) SERVE_CASE=$'https://fixture.tail.example:8444 (Funnel on)\n|-- / proxy http://127.0.0.1:8795' ;;
    2) SERVE_CASE=$'https://fixture.tail.example:8444 (tailnet only)\n|-- /api proxy http://127.0.0.1:8795' ;;
    3) SERVE_CASE=$'https://fixture.tail.example:8444 (tailnet only)\n|-- / proxy http://127.0.0.1:8795/sub' ;;
    4) SERVE_CASE=$'https://fixture.tail.example:8444 (tailnet only)\n  / proxy http://127.0.0.1:8795' ;;
    5) SERVE_CASE=$'https://fixture.tail.example:8444 (tailnet only)\n|-- / proxy http://127.0.0.1:8795\n|-- /other proxy http://127.0.0.1:9000' ;;
  esac
  TS_LOG_CASE="$TMP/ts-8444-case-$case_idx.log"
  HOME_CASE="$TMP/home-8444-case-$case_idx"
  CASE_ERR=$(ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME_CASE" SKIP_LAUNCH=1 DIRECT_PORT=18444 \
    TAILSCALE_CLI="$FAKE_TS" TEST_TS_LOG="$TS_LOG_CASE" \
    FAKE_TS_SERVE_STATUS="$SERVE_CASE" \
    "$ROOT/scripts/install-prebuilt.sh" "$APP" 2>&1 >/dev/null)
  grep -q 'WARNING: pre-existing tailscale serve :8444 mapping' <<<"$CASE_ERR"
  if grep -q '^serve --https=8444 off' "$TS_LOG_CASE"; then
    echo "packaging test: ambiguous :8444 case $case_idx was removed" >&2
    exit 1
  fi
  [ ! -e "$HOME_CASE/Library/Application Support/oab-computer/audit.jsonl" ]
  jq -e '.pending == true and (.notes | any(.id == "tailscale-serve-8444-untouched" and .severity == "warning"))' \
    "$HOME_CASE/Library/Application Support/oab-computer/migration-notes.json" >/dev/null
done

# 0.13.x -> current upgrade: pre-existing 0.13.0 app + old plist (--port 8795) + desktop profile + stale :8444
# writes comprehensive pending migration notes and audit record; a subsequent clean reinstall clears pending notes.
HOME_UPG="$TMP/home-upgrade-013"
mkdir -p "$HOME_UPG/.local/oab-computer/oab-computer.app/Contents" \
  "$HOME_UPG/Library/LaunchAgents" "$HOME_UPG/.config/oab-computer"
cat >"$HOME_UPG/.local/oab-computer/oab-computer.app/Contents/Info.plist" <<'PLIST_OLD'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.openab.computer</string>
  <key>CFBundleShortVersionString</key><string>0.13.0</string>
</dict></plist>
PLIST_OLD
/usr/bin/plutil -create xml1 "$HOME_UPG/Library/LaunchAgents/dev.openab.computer.plist"
/usr/libexec/PlistBuddy -c 'Add :Label string dev.openab.computer' "$HOME_UPG/Library/LaunchAgents/dev.openab.computer.plist"
/usr/libexec/PlistBuddy -c 'Add :ProgramArguments array' "$HOME_UPG/Library/LaunchAgents/dev.openab.computer.plist"
/usr/libexec/PlistBuddy -c 'Add :ProgramArguments:0 string /tmp/old/oab-computer' "$HOME_UPG/Library/LaunchAgents/dev.openab.computer.plist"
/usr/libexec/PlistBuddy -c 'Add :ProgramArguments:1 string --port' "$HOME_UPG/Library/LaunchAgents/dev.openab.computer.plist"
/usr/libexec/PlistBuddy -c 'Add :ProgramArguments:2 string 8795' "$HOME_UPG/Library/LaunchAgents/dev.openab.computer.plist"
echo 'wss://sb.example.invalid/vm/attach' >"$HOME_UPG/.config/oab-computer/switchboard.url"
echo 'not-a-real-secret' >"$HOME_UPG/.config/oab-computer/switchboard.secret"
echo 'desktop' >"$HOME_UPG/.config/oab-computer/switchboard.profile"
TS_LOG_UPG="$TMP/ts-upgrade-013.log"
ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME_UPG" SKIP_LAUNCH=1 \
  TAILSCALE_CLI="$FAKE_TS" TEST_TS_LOG="$TS_LOG_UPG" \
  FAKE_TS_SERVE_STATUS=$'https://fixture.tail.example (tailnet only)\n|-- /wdyt proxy http://127.0.0.1:8080\n\nhttps://fixture.tail.example:8444 (tailnet only)\n|-- / proxy http://127.0.0.1:8795' \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" >/dev/null 2>&1
UPG_NOTES="$HOME_UPG/Library/Application Support/oab-computer/migration-notes.json"
jq -e '
  .previousVersion == "0.13.0" and
  .pending == true and
  ([.notes[].id] | index("loopback-retired-direct-bind") != null) and
  ([.notes[].id] | index("tailscale-serve-8444-removed") != null)
' "$UPG_NOTES" >/dev/null
jq -e '.event == "tailscale_serve_8444_removed"' "$HOME_UPG/Library/Application Support/oab-computer/audit.jsonl" >/dev/null
# Subsequent clean upgrade (no warnings, no :8444, no <0.14.0 version) removes pending notes (no-op).
rm -f "$HOME_UPG/.config/oab-computer/switchboard.profile"
ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME_UPG" SKIP_LAUNCH=1 \
  TAILSCALE_CLI="$FAKE_TS" TEST_TS_LOG="$TS_LOG_UPG" FAKE_TS_SERVE_STATUS='' \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" >/dev/null 2>&1
[ ! -e "$UPG_NOTES" ]

# json_escape handles backslashes, double quotes, and C0 control characters (0x00..0x1f) cleanly in macOS BSD awk.
HOME_ESC="$TMP/home-json-escape"
mkdir -p "$HOME_ESC/.local/oab-computer/oab-computer.app/Contents" "$HOME_ESC/.config/oab-computer"
cat >"$HOME_ESC/.local/oab-computer/oab-computer.app/Contents/Info.plist" <<'PLIST_ESC'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.openab.computer</string>
  <key>CFBundleShortVersionString</key><string>0.13.0\tab&#9;"q&#13;</string>
</dict></plist>
PLIST_ESC
echo 'wss://sb.example.invalid/vm/attach' >"$HOME_ESC/.config/oab-computer/switchboard.url"
echo 'not-a-real-secret' >"$HOME_ESC/.config/oab-computer/switchboard.secret"
printf 'bad\\val"x\b\001\037\n' >"$HOME_ESC/.config/oab-computer/switchboard.secure-set-value"
ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME_ESC" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" >/dev/null 2>&1
ESC_NOTES="$HOME_ESC/Library/Application Support/oab-computer/migration-notes.json"
[ -f "$ESC_NOTES" ]
jq -e '
  .previousVersion == "0.13.0\\tab\t\"q\r" and
  (.notes[] | select(.id == "switchboard-secure-set-value") | .detail | contains("says '\''bad\\val\"x\b\u0001\u001f'\''"))
' "$ESC_NOTES" >/dev/null

# Failing writes to audit.jsonl / migration-notes.json must warn on stderr, clean up temp files, update the plist, and exit 0.
HOME_FAIL="$TMP/home-write-fail"
SUP_FAIL="$HOME_FAIL/Library/Application Support/oab-computer"
mkdir -p "$SUP_FAIL/audit.jsonl" "$SUP_FAIL/migration-notes.json"
FAIL_OUT="$TMP/fail-write.out"
FAIL_ERR="$TMP/fail-write.err"
ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME_FAIL" SKIP_LAUNCH=1 \
  TAILSCALE_CLI="$FAKE_TS" TEST_TS_LOG="$TMP/ts-fail-write.log" \
  FAKE_TS_SERVE_STATUS=$'https://fixture.tail.example:8444 (tailnet only)\n|-- / proxy http://127.0.0.1:8795' \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" >"$FAIL_OUT" 2>"$FAIL_ERR"
grep -q 'WARNING: failed to record tailscale serve :8444 removal' "$FAIL_ERR"
grep -q 'WARNING: failed to update migration notes' "$FAIL_ERR"
grep -q 'installed oab-computer' "$FAIL_OUT"
[ -f "$HOME_FAIL/Library/LaunchAgents/dev.openab.computer.plist" ]
[ -d "$HOME_FAIL/.local/oab-computer/oab-computer.app" ]
if grep -q . < <(find "$SUP_FAIL" -maxdepth 1 -name '.migration-notes.*'); then
  echo "packaging test: leftover temp file after failed write_migration_notes" >&2
  exit 1
fi
# Also verify read-only parent directory (unwritable Application Support) warns and still completes.
HOME_RO="$TMP/home-write-ro"
mkdir -p "$HOME_RO/Library/Application Support"
chmod 500 "$HOME_RO/Library/Application Support"
RO_OUT="$TMP/ro-write.out"
RO_ERR="$TMP/ro-write.err"
ALLOW_UNSIGNED=1 INSTALL_HOME="$HOME_RO" SKIP_LAUNCH=1 \
  TAILSCALE_CLI="$FAKE_TS" TEST_TS_LOG="$TMP/ts-ro-write.log" \
  FAKE_TS_SERVE_STATUS=$'https://fixture.tail.example:8444 (tailnet only)\n|-- / proxy http://127.0.0.1:8795' \
  "$ROOT/scripts/install-prebuilt.sh" "$APP" >"$RO_OUT" 2>"$RO_ERR"
chmod 700 "$HOME_RO/Library/Application Support"
grep -q 'WARNING: failed to record tailscale serve :8444 removal' "$RO_ERR"
grep -q 'WARNING: failed to update migration notes' "$RO_ERR"
grep -q 'installed oab-computer' "$RO_OUT"
[ -f "$HOME_RO/Library/LaunchAgents/dev.openab.computer.plist" ]

# Build and inspect the unsigned package shape. A real release passes both sign
# identities and notarizes; CI cannot access those secrets on a PR.
ALLOW_UNSIGNED=1 "$ROOT/scripts/package-pkg.sh" "$APP" "$PKG" "$VERSION" >/dev/null
/usr/sbin/pkgutil --payload-files "$PKG" | grep \
  '^\./Library/Application Support/OpenAB/computer/oab-computer.app/Contents/MacOS/oab-computer$' >/dev/null
/usr/sbin/pkgutil --payload-files "$PKG" | grep \
  '^\./Library/Application Support/OpenAB/computer/oab-computer.app/Contents/Resources/en.lproj/InfoPlist.strings$' >/dev/null
EXPANDED="$TMP/expanded"
/usr/sbin/pkgutil --expand "$PKG" "$EXPANDED"
[ -x "$EXPANDED/Scripts/postinstall" ]
[ -x "$EXPANDED/Scripts/install-prebuilt.sh" ]
# Test hook: a command that mutates the shipped copy, to prove the assertions below read it.
[ -z "${PACKAGING_TEST_MUTATE:-}" ] || eval "$PACKAGING_TEST_MUTATE"
# v0.6.0 could leave a root-owned relocated app in ~/.local. The unprivileged
# installer moves unsafe entries aside before it writes (checked below).
# The package runs as root and must not touch the user's home: no chown, and no
# reference to the user paths. The user-level installer owns those paths.
if grep -q 'chown' "$EXPANDED/Scripts/postinstall"; then
  echo "packaging test: postinstall calls chown" >&2
  exit 1
fi
if grep -qE '\.local/oab-computer|\.config/oab-computer|Library/Logs/oab-computer|LaunchAgents/dev\.openab\.computer\.plist|Library/Application Support/oab-computer' \
     "$EXPANDED/Scripts/postinstall"; then
  echo "packaging test: postinstall refers to a user-home path" >&2
  exit 1
fi
# The move-aside loop covers exactly the installer's user paths and nothing that re-owns or deletes.
REPAIR=$(sed -n '/^REPAIR_PATHS=(/,/^)/p' "$EXPANDED/Scripts/install-prebuilt.sh" \
  | sed -n 's|^ *"\$HOME_DIR/\([^"]*\)"$|\1|p' | sort | tr '\n' ' ')
WANT=$(printf '%s\n' .local/oab-computer .config/oab-computer "Library/Application Support/oab-computer" \
  Library/Logs/oab-computer Library/LaunchAgents/dev.openab.computer.plist | sort | tr '\n' ' ')
[ "$REPAIR" = "$WANT" ] || { echo "packaging test: move-aside paths are '$REPAIR', want '$WANT'" >&2; exit 1; }
MOVE=$(sed -n '/^# MOVE-ASIDE-BEGIN/,/^# MOVE-ASIDE-END/p' "$EXPANDED/Scripts/install-prebuilt.sh")
[ -n "$MOVE" ] || { echo "packaging test: move-aside block markers missing" >&2; exit 1; }
if grep -qE 'chown|rm -r|cp -R|chmod' <<<"$MOVE"; then
  echo "packaging test: move-aside block re-owns, deletes or copies" >&2
  exit 1
fi
# A bundle listed under <relocate> is moved to any existing matching bundle on
# the target Mac; then postinstall's payload path vanishes (the first v0.6.0
# install failed exactly this way). The explicit component plist must remove it.
if /usr/bin/sed -n '/<relocate>/,/<\/relocate>/p' "$EXPANDED/PackageInfo" | /usr/bin/grep '<bundle' >/dev/null; then
  echo "packaging test: app is still marked relocatable" >&2
  exit 1
fi
/bin/bash -n "$EXPANDED/Scripts/postinstall"
/bin/bash -n "$EXPANDED/Scripts/install-prebuilt.sh"

# Signing is mandatory outside the explicit smoke seam.
if "$ROOT/scripts/package-pkg.sh" "$APP" "$TMP/should-not-exist.pkg" "$VERSION" >/dev/null 2>&1; then
  echo "packaging test: unsigned package built without ALLOW_UNSIGNED=1" >&2
  exit 1
fi

echo "packaging smoke: OK ($VERSION)"
