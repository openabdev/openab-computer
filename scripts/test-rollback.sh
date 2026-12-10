#!/bin/bash
# Installer rollback: if the app swap, the plist write or the bootstrap fails after the agent was stopped,
# the installer restores the previous app and plist and bootstraps the previous agent again. Failures are
# injected with OAB_TEST_FAIL and launchctl is a recording stub (OAB_TEST_LAUNCHCTL); both seams are unset in
# production. Runs in a mktemp fake HOME under /tmp.
#
#   scripts/test-rollback.sh     exit 0 = pass, 1 = fail
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
INSTALLER="$HERE/install-prebuilt.sh"
T=$(mktemp -d /tmp/oab-rollback.XXXXXX)
FAIL=0
cleanup() {
  case "$T" in /tmp/oab-rollback.*) rm -rf "$T" ;; esac
}
trap cleanup EXIT
ok() { echo "ok: $*"; }
fail() { echo "FAIL: $*" >&2; FAIL=1; }

APP="$T/src/oab-computer.app"
mkdir -p "$APP/Contents/MacOS"
printf '#!/bin/sh\necho 0.0.0\n' >"$APP/Contents/MacOS/oab-computer"
chmod 755 "$APP/Contents/MacOS/oab-computer"
/usr/bin/plutil -create xml1 "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string dev.openab.computer' "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleShortVersionString string 0.0.0' "$APP/Contents/Info.plist"

# Stub launchctl: records every call; `print` reports the service as not loaded; `bootstrap` copies the plist it was given.
cat >"$T/launchctl" <<'STUB'
#!/bin/bash
echo "$*" >>"$LCTL_LOG"
if [ "$1" = bootstrap ]; then cp "$3" "$LCTL_LOG.bootstrapped-plist"; exit 0; fi
[ "$1" = print ] && exit 1
exit 0
STUB
chmod 755 "$T/launchctl"

# The previous app must be runnable for the rollback to bootstrap its plist.
mk_prev_exe() { mkdir -p "$1/Contents/MacOS"; printf '#!/bin/sh\necho previous\n' >"$1/Contents/MacOS/oab-computer"; chmod 755 "$1/Contents/MacOS/oab-computer"; }

for POINT in swap plist bootstrap; do
  H=$T/home-$POINT
  PLIST=$H/Library/LaunchAgents/dev.openab.computer.plist
  mkdir -p "$H/.local/oab-computer/oab-computer.app/Contents" "$H/Library/LaunchAgents"
  echo previous-app >"$H/.local/oab-computer/oab-computer.app/Contents/marker"
  mk_prev_exe "$H/.local/oab-computer/oab-computer.app"
  echo previous-plist >"$PLIST"
  export LCTL_LOG=$T/launchctl-$POINT.log
  : >"$LCTL_LOG"
  ALLOW_UNSIGNED=1 INSTALL_HOME="$H" SKIP_TAILSCALE=1 OAB_TEST_LAUNCHCTL="$T/launchctl" OAB_TEST_FAIL=$POINT \
    /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$T/out-$POINT.log" 2>&1
  RC=$?
  [ "$RC" != 0 ] && ok "$POINT: installer failed as injected (exit $RC)" || fail "$POINT: installer exit 0, wanted a failure"
  grep -q "injected failure at $POINT" "$T/out-$POINT.log" && ok "$POINT: failure was injected at the right step" || { cat "$T/out-$POINT.log" >&2; fail "$POINT: injection did not fire"; }
  grep -q '^bootout ' "$LCTL_LOG" && ok "$POINT: the agent was booted out first" || fail "$POINT: no bootout"
  [ "$(cat "$H/.local/oab-computer/oab-computer.app/Contents/marker" 2>/dev/null)" = previous-app ] && ok "$POINT: previous app restored" || fail "$POINT: previous app not restored"
  [ "$(cat "$PLIST" 2>/dev/null)" = previous-plist ] && ok "$POINT: previous plist restored" || fail "$POINT: previous plist not restored"
  grep -q "^bootstrap gui/$(id -u) $PLIST\$" "$LCTL_LOG" && ok "$POINT: previous agent bootstrapped again" || fail "$POINT: no bootstrap of the previous agent"
  [ "$(cat "$LCTL_LOG.bootstrapped-plist" 2>/dev/null)" = previous-plist ] && ok "$POINT: the bootstrapped plist is the previous one" || fail "$POINT: bootstrapped plist is not the previous one"
  grep -q 'restoring the previous app and LaunchAgent' "$T/out-$POINT.log" && ok "$POINT: rollback was announced" || fail "$POINT: rollback not announced"
  # shellcheck disable=SC2010  # names are fixed ASCII; ls -A also lists dotfiles
  LEFT=$(ls -A "$H/.local/oab-computer" "$H/Library/LaunchAgents" | grep -E 'previous\.|installing\.' || true)
  [ -z "$LEFT" ] && ok "$POINT: no leftover staging or backup entries" || fail "$POINT: leftovers: $LEFT"
done

# A failing plist snapshot happens before the ERR trap is armed: the original plist stays in place and no
# restore is claimed.
H=$T/home-snapshot
PLIST=$H/Library/LaunchAgents/dev.openab.computer.plist
mkdir -p "$H/.local/oab-computer/oab-computer.app/Contents" "$H/Library/LaunchAgents"
echo previous-app >"$H/.local/oab-computer/oab-computer.app/Contents/marker"
mk_prev_exe "$H/.local/oab-computer/oab-computer.app"
echo previous-plist >"$PLIST"
export LCTL_LOG=$T/launchctl-snapshot.log
: >"$LCTL_LOG"
ALLOW_UNSIGNED=1 INSTALL_HOME="$H" SKIP_TAILSCALE=1 OAB_TEST_LAUNCHCTL="$T/launchctl" OAB_TEST_FAIL=snapshot \
  /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$T/out-snapshot.log" 2>&1
RC=$?
[ "$RC" != 0 ] && ok "snapshot: installer failed as injected (exit $RC)" || fail "snapshot: installer exit 0, wanted a failure"
grep -q "injected failure at snapshot" "$T/out-snapshot.log" && ok "snapshot: failure was injected at the snapshot" || fail "snapshot: injection did not fire"
[ "$(cat "$PLIST" 2>/dev/null)" = previous-plist ] && ok "snapshot: original plist left in place" || fail "snapshot: original plist was deleted or changed"
[ "$(cat "$H/.local/oab-computer/oab-computer.app/Contents/marker" 2>/dev/null)" = previous-app ] && ok "snapshot: previous app untouched" || fail "snapshot: previous app changed"
grep -q '^bootout ' "$LCTL_LOG" && fail "snapshot: the agent was stopped before the snapshot" || ok "snapshot: the agent was never stopped"
grep -q 'earlier steps of this run' "$T/out-snapshot.log" && ! grep -q 'nothing was changed' "$T/out-snapshot.log" && ok "snapshot: printed message does not claim nothing changed" || fail "snapshot: printed message is stale"
grep -q 'restored the previous\|restoring the previous' "$T/out-snapshot.log" && fail "snapshot: claimed a restore that did not happen" || ok "snapshot: no restore claimed"
# shellcheck disable=SC2010  # names are fixed ASCII; ls -A also lists dotfiles
[ -z "$(ls -A "$H/Library/LaunchAgents" | grep -E 'previous\.|installing\.' || true)" ] && ok "snapshot: no leftover snapshot file" || fail "snapshot: leftover snapshot file"

# Exits between the bootout and the rollback trap must not leave the Mac without a running agent.
# The snapshot now happens BEFORE the bootout, so a failing snapshot stops nothing; the
# old-label plist removal runs inside the trap, so a failure there restarts the previous agent.
awk '/PLIST_PREV=/ && !p {p=NR} /rm -f "\$PLIST_PREV"/ && !r {r=NR} /bootout "gui/ && !b {b=NR} END{exit !(p && r && b && p<b && r<b)}' "$INSTALLER" \
  && ok "snapshot setup and rm -f of the snapshot precede the first bootout" || fail "snapshot setup does not precede the first bootout"
grep -q 'the agent was not stopped and the plist is left in place, but earlier steps of this run' "$INSTALLER" \
  && ! grep -q 'nothing was changed' < <(grep -A1 'could not snapshot' "$INSTALLER") \
  && ok "snapshot failure message is accurate" || fail "snapshot failure message is stale"

# Old-label plist cannot be removed (a directory stands in its place, so rm -f fails): the rollback runs, the
# previous agent is bootstrapped again, and the installer exits non-zero.
H=$T/home-oldlabel
PLIST=$H/Library/LaunchAgents/dev.openab.computer.plist
mkdir -p "$H/.local/oab-computer/oab-computer.app/Contents" "$H/Library/LaunchAgents/dev.openab.mac-agent.plist"
echo previous-app >"$H/.local/oab-computer/oab-computer.app/Contents/marker"
mk_prev_exe "$H/.local/oab-computer/oab-computer.app"
echo previous-plist >"$PLIST"
export LCTL_LOG=$T/launchctl-oldlabel.log
: >"$LCTL_LOG"
ALLOW_UNSIGNED=1 INSTALL_HOME="$H" SKIP_TAILSCALE=1 OAB_TEST_LAUNCHCTL="$T/launchctl" \
  /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$T/out-oldlabel.log" 2>&1
RC=$?
[ "$RC" != 0 ] && ok "oldlabel: installer failed (exit $RC)" || fail "oldlabel: installer exit 0, wanted a failure"
grep -q '^bootout ' "$LCTL_LOG" && ok "oldlabel: the agent was booted out" || fail "oldlabel: no bootout (the test did not reach the window)"
grep -q "^bootstrap gui/$(id -u) $PLIST\$" "$LCTL_LOG" && ok "oldlabel: previous agent bootstrapped again" || { cat "$T/out-oldlabel.log" >&2; fail "oldlabel: no agent restarted after the bootout"; }
[ "$(cat "$PLIST" 2>/dev/null)" = previous-plist ] && ok "oldlabel: previous plist intact" || fail "oldlabel: previous plist changed"

# Only the pre-0.6.0 plist exists (no new-label plist) and the install fails after the old agent was stopped:
# the old-label plist is restored and bootstrapped again, so the Mac is not left with no agent.
H=$T/home-oldonly
OLDP=$H/Library/LaunchAgents/dev.openab.mac-agent.plist
mkdir -p "$H/.local/oab-computer/oab-computer.app/Contents" "$H/Library/LaunchAgents"
echo previous-app >"$H/.local/oab-computer/oab-computer.app/Contents/marker"
mk_prev_exe "$H/.local/oab-computer/oab-computer.app"
echo old-label-plist >"$OLDP"
export LCTL_LOG=$T/launchctl-oldonly.log
: >"$LCTL_LOG"
ALLOW_UNSIGNED=1 INSTALL_HOME="$H" SKIP_TAILSCALE=1 OAB_TEST_LAUNCHCTL="$T/launchctl" OAB_TEST_FAIL=swap \
  /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$T/out-oldonly.log" 2>&1
RC=$?
[ "$RC" != 0 ] && [ "$RC" != 75 ] && ok "oldonly: installer failed as injected (exit $RC)" || { cat "$T/out-oldonly.log" >&2; fail "oldonly: exit $RC, wanted a recovered failure"; }
[ "$(cat "$OLDP" 2>/dev/null)" = old-label-plist ] && ok "oldonly: old-label plist restored" || fail "oldonly: old-label plist not restored"
grep -q "^bootstrap gui/$(id -u) $OLDP\$" "$LCTL_LOG" && ok "oldonly: old-label agent bootstrapped again" || fail "oldonly: old-label agent not restarted"
[ ! -e "$H/Library/LaunchAgents/dev.openab.computer.plist" ] && ok "oldonly: no new-label plist left behind" || fail "oldonly: new-label plist left behind"
# shellcheck disable=SC2010  # names are fixed ASCII; ls -A also lists dotfiles
[ -z "$(ls -A "$H/.local/oab-computer" "$H/Library/LaunchAgents" | grep -E 'previous\.|installing\.' || true)" ] && ok "oldonly: no leftover staging or backup entries" || fail "oldonly: leftovers"

# Production-shaped legacy-only home: a real dev.openab.mac-agent.plist whose
# ProgramArguments:0 is the historical bundle, that bundle present, and NO ~/.local/oab-computer app. The rollback
# must judge the restored plist by its own program path, so the legacy agent is bootstrapped again.
mk_legacy_home() { # $1 = home, $2 = 1 to create the historical executable
  local h=$1 exe=$1/.local/oab-mac-agent/oab-mc-agent.app/Contents/MacOS/oab-mc-agent
  mkdir -p "$h/Library/LaunchAgents"
  /usr/bin/plutil -create xml1 "$h/Library/LaunchAgents/dev.openab.mac-agent.plist"
  /usr/libexec/PlistBuddy -c 'Add :Label string dev.openab.mac-agent' -c 'Add :ProgramArguments array' -c "Add :ProgramArguments:0 string $exe" "$h/Library/LaunchAgents/dev.openab.mac-agent.plist"
  if [ "$2" = 1 ]; then mkdir -p "$(dirname "$exe")"; printf '#!/bin/sh\necho legacy\n' >"$exe"; chmod 755 "$exe"; fi
}
H=$T/home-legacyonly
mk_legacy_home "$H" 1
OLDP=$H/Library/LaunchAgents/dev.openab.mac-agent.plist
cp -p "$OLDP" "$T/legacyonly.orig"
export LCTL_LOG=$T/launchctl-legacyonly.log
: >"$LCTL_LOG"
ALLOW_UNSIGNED=1 INSTALL_HOME="$H" SKIP_TAILSCALE=1 OAB_TEST_LAUNCHCTL="$T/launchctl" OAB_TEST_FAIL=swap \
  /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$T/out-legacyonly.log" 2>&1
RC=$?
[ "$RC" != 0 ] && [ "$RC" != 75 ] && ok "legacyonly: installer failed as injected, recovered (exit $RC)" || { cat "$T/out-legacyonly.log" >&2; fail "legacyonly: exit $RC, wanted a recovered failure"; }
cmp -s "$OLDP" "$T/legacyonly.orig" && ok "legacyonly: legacy plist restored unchanged" || fail "legacyonly: legacy plist not restored"
grep -q "^bootstrap gui/$(id -u) $OLDP\$" "$LCTL_LOG" && ok "legacyonly: legacy agent bootstrapped again" || fail "legacyonly: legacy agent not restarted"
grep -q 'RECOVERY FAILED' "$T/out-legacyonly.log" && fail "legacyonly: RECOVERY FAILED on a recoverable legacy home" || ok "legacyonly: no RECOVERY FAILED"

# Same home but the historical bundle is gone: the plist is restored, nothing is bootstrapped, exit 75, and the
# message names only paths that exist and the legacy plist as the one to bootstrap (not the new-label plist).
H=$T/home-legacygone
mk_legacy_home "$H" 0
OLDP=$H/Library/LaunchAgents/dev.openab.mac-agent.plist
export LCTL_LOG=$T/launchctl-legacygone.log
: >"$LCTL_LOG"
ALLOW_UNSIGNED=1 INSTALL_HOME="$H" SKIP_TAILSCALE=1 OAB_TEST_LAUNCHCTL="$T/launchctl" OAB_TEST_FAIL=swap \
  /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$T/out-legacygone.log" 2>&1
RC=$?
[ "$RC" = 75 ] && ok "legacygone: exit 75 when the legacy bundle is missing" || fail "legacygone: exit $RC, wanted 75"
grep -q '^bootstrap ' "$LCTL_LOG" && fail "legacygone: bootstrapped a plist whose program is missing" || ok "legacygone: nothing bootstrapped"
grep -q 'oab-mc-agent' "$T/out-legacygone.log" && ok "legacygone: message names the missing legacy executable" || fail "legacygone: message does not name the legacy executable"
grep -q "launchctl bootstrap gui/$(id -u) $OLDP" "$T/out-legacygone.log" && ok "legacygone: message bootstraps the legacy plist" || fail "legacygone: message does not name the legacy plist to bootstrap"
grep -q "gui/$(id -u) $H/Library/LaunchAgents/dev.openab.computer.plist" "$T/out-legacygone.log" && fail "legacygone: message names the absent new-label plist" || ok "legacygone: message does not name the absent new-label plist"
grep -q 'previous app: \|previous plist: \|previous old-label plist: ' "$T/out-legacygone.log" && fail "legacygone: message lists recovery paths that do not exist" || ok "legacygone: message lists no nonexistent recovery paths"

# The 10 s stop timeout (exit 70) goes through the checked rollback: the new-label job stays
# loaded (stub `print` succeeds for it), the legacy job was booted out, and its plist snapshot must bring it back.
cat >"$T/launchctl-stuck" <<'STUB'
#!/bin/bash
echo "$*" >>"$LCTL_LOG"
if [ "$1" = bootstrap ]; then cp "$3" "$LCTL_LOG.bootstrapped-plist"; exit 0; fi
if [ "$1" = print ]; then case "$2" in */dev.openab.computer) exit 0 ;; *) exit 1 ;; esac; fi
exit 0
STUB
chmod 755 "$T/launchctl-stuck"
H=$T/home-stoptimeout
mk_legacy_home "$H" 1
OLDP=$H/Library/LaunchAgents/dev.openab.mac-agent.plist
cp -p "$OLDP" "$T/stoptimeout.orig"
export LCTL_LOG=$T/launchctl-stoptimeout.log
: >"$LCTL_LOG"
ALLOW_UNSIGNED=1 INSTALL_HOME="$H" SKIP_TAILSCALE=1 OAB_TEST_LAUNCHCTL="$T/launchctl-stuck" \
  /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$T/out-stoptimeout.log" 2>&1
RC=$?
[ "$RC" = 70 ] && ok "stoptimeout: installer exited 70" || { cat "$T/out-stoptimeout.log" >&2; fail "stoptimeout: exit $RC, wanted 70"; }
grep -q 'did not stop after 10 seconds' "$T/out-stoptimeout.log" && ok "stoptimeout: the timeout branch was reached" || fail "stoptimeout: the timeout branch was not reached"
cmp -s "$OLDP" "$T/stoptimeout.orig" && ok "stoptimeout: legacy plist restored unchanged" || fail "stoptimeout: legacy plist not restored"
grep -q "^bootstrap gui/$(id -u) $OLDP\$" "$LCTL_LOG" && ok "stoptimeout: legacy agent bootstrapped again" || fail "stoptimeout: legacy agent not restarted"
grep -q 'restoring the previous app and LaunchAgent' "$T/out-stoptimeout.log" && ok "stoptimeout: rollback was announced" || fail "stoptimeout: rollback not announced"
# shellcheck disable=SC2010  # names are fixed ASCII; ls -A also lists dotfiles
[ -z "$(ls -A "$H/Library/LaunchAgents" | grep -E 'previous\.|installing\.' || true)" ] && ok "stoptimeout: no leftover snapshot file" || fail "stoptimeout: leftover snapshot file"

# A bootstrap that loads the job and still exits non-zero: the new job must be booted out before the previous
# agent is bootstrapped (BOOTSTRAPPED is set before the call). The stub fails only the first bootstrap.
cat >"$T/launchctl-loads-then-fails" <<'STUB'
#!/bin/bash
echo "$*" >>"$LCTL_LOG"
if [ "$1" = bootstrap ]; then
  cp "$3" "$LCTL_LOG.bootstrapped-plist"
  N=$(cat "$LCTL_LOG.n" 2>/dev/null || echo 0); echo $((N+1)) >"$LCTL_LOG.n"
  [ "$N" = 0 ] && exit 5
  exit 0
fi
[ "$1" = print ] && exit 1
exit 0
STUB
chmod 755 "$T/launchctl-loads-then-fails"
H=$T/home-loadfail
PLIST=$H/Library/LaunchAgents/dev.openab.computer.plist
mkdir -p "$H/.local/oab-computer/oab-computer.app/Contents" "$H/Library/LaunchAgents"
echo previous-app >"$H/.local/oab-computer/oab-computer.app/Contents/marker"
mk_prev_exe "$H/.local/oab-computer/oab-computer.app"
echo previous-plist >"$PLIST"
export LCTL_LOG=$T/launchctl-loadfail.log
: >"$LCTL_LOG"
ALLOW_UNSIGNED=1 INSTALL_HOME="$H" SKIP_TAILSCALE=1 OAB_TEST_LAUNCHCTL="$T/launchctl-loads-then-fails" \
  /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$T/out-loadfail.log" 2>&1
RC=$?
[ "$RC" = 5 ] && ok "loadfail: installer exited with the bootstrap status (5)" || { cat "$T/out-loadfail.log" >&2; fail "loadfail: exit $RC, wanted 5"; }
awk '/^bootstrap /{b++} /^bootout /&&b==1{o=1} END{exit !o}' "$LCTL_LOG" && ok "loadfail: the new job was booted out after the failed bootstrap" || fail "loadfail: no bootout after the failed bootstrap"
[ "$(grep -c '^bootstrap ' "$LCTL_LOG")" = 2 ] && ok "loadfail: previous agent bootstrapped after the bootout" || fail "loadfail: expected two bootstraps"
[ "$(cat "$PLIST" 2>/dev/null)" = previous-plist ] && ok "loadfail: previous plist restored" || fail "loadfail: previous plist not restored"

# Recovery failure: the previous agent cannot be bootstrapped either. The installer must still exit non-zero
# and print the manual command.
cat >"$T/launchctl-always-fails" <<'STUB'
#!/bin/bash
echo "$*" >>"$LCTL_LOG"
[ "$1" = bootstrap ] && exit 5
[ "$1" = print ] && exit 1
exit 0
STUB
chmod 755 "$T/launchctl-always-fails"
H=$T/home-recfail
PLIST=$H/Library/LaunchAgents/dev.openab.computer.plist
mkdir -p "$H/.local/oab-computer/oab-computer.app/Contents" "$H/Library/LaunchAgents"
echo previous-app >"$H/.local/oab-computer/oab-computer.app/Contents/marker"
mk_prev_exe "$H/.local/oab-computer/oab-computer.app"
echo previous-plist >"$PLIST"
export LCTL_LOG=$T/launchctl-recfail.log
: >"$LCTL_LOG"
ALLOW_UNSIGNED=1 INSTALL_HOME="$H" SKIP_TAILSCALE=1 OAB_TEST_LAUNCHCTL="$T/launchctl-always-fails" \
  /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$T/out-recfail.log" 2>&1
RC=$?
[ "$RC" != 0 ] && ok "recfail: installer exited non-zero ($RC)" || fail "recfail: installer exit 0 after a failed recovery"
grep -q 'RECOVERY FAILED: could not bootstrap the previous agent; run: launchctl bootstrap' "$T/out-recfail.log" && ok "recfail: the manual command is printed" || fail "recfail: no manual command"
[ "$RC" = 75 ] && ok "recfail: exit 75 marks a failed recovery" || fail "recfail: exit $RC, wanted 75"
[ "$(cat "$PLIST" 2>/dev/null)" = previous-plist ] && ok "recfail: previous plist restored" || fail "recfail: previous plist not restored"

# Restore failures: the previous plist cannot be put back (a non-empty directory stands where the plist must go, so
# rm -f / mv fail) or the previous app cannot be put back (the app dir is made immutable by a read-only parent).
# The rollback must NOT bootstrap anything, must say RECOVERY FAILED and exit 75, unlike a recovered failure.
H=$T/home-plistfail
PLIST=$H/Library/LaunchAgents/dev.openab.computer.plist
mkdir -p "$H/.local/oab-computer/oab-computer.app/Contents" "$H/Library/LaunchAgents"
echo previous-app >"$H/.local/oab-computer/oab-computer.app/Contents/marker"
mk_prev_exe "$H/.local/oab-computer/oab-computer.app"
echo previous-plist >"$PLIST"
cat >"$T/launchctl-block-plist" <<'STUB'
#!/bin/bash
echo "$*" >>"$LCTL_LOG"
if [ "$1" = bootstrap ]; then
  # first bootstrap (the new agent) succeeds, then the plist path is replaced by a non-empty directory so that the
  # restore of the previous plist fails
  N=$(cat "$LCTL_LOG.n" 2>/dev/null || echo 0); echo $((N+1)) >"$LCTL_LOG.n"
  if [ "$N" = 0 ]; then rm -f "$3"; mkdir -p "$3/x"; exit 5; fi
  exit 0
fi
[ "$1" = print ] && exit 1
exit 0
STUB
chmod 755 "$T/launchctl-block-plist"
export LCTL_LOG=$T/launchctl-plistfail.log
: >"$LCTL_LOG"
ALLOW_UNSIGNED=1 INSTALL_HOME="$H" SKIP_TAILSCALE=1 OAB_TEST_LAUNCHCTL="$T/launchctl-block-plist" \
  /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$T/out-plistfail.log" 2>&1
RC=$?
[ "$RC" = 75 ] && ok "plistfail: exit 75 marks a failed recovery" || { cat "$T/out-plistfail.log" >&2; fail "plistfail: exit $RC, wanted 75"; }
grep -q 'RECOVERY FAILED' "$T/out-plistfail.log" && ok "plistfail: RECOVERY FAILED is reported" || fail "plistfail: no RECOVERY FAILED"
grep -q 'could not restore the previous plist' "$T/out-plistfail.log" && ok "plistfail: the failed plist restore is named" || fail "plistfail: restore failure not named"
[ "$(grep -c '^bootstrap ' "$LCTL_LOG")" = 1 ] && ok "plistfail: the previous agent was not bootstrapped" || fail "plistfail: expected only the first bootstrap"
grep -q 'restored the previous plist' "$T/out-plistfail.log" && fail "plistfail: claimed a plist restore that failed" || ok "plistfail: no false plist restore claim"
chmod -R u+w "$H" 2>/dev/null

# Same for the app: the destination cannot be replaced because $APP's parent is read-only after the swap.
H=$T/home-appfail
PLIST=$H/Library/LaunchAgents/dev.openab.computer.plist
mkdir -p "$H/.local/oab-computer/oab-computer.app/Contents" "$H/Library/LaunchAgents"
echo previous-app >"$H/.local/oab-computer/oab-computer.app/Contents/marker"
mk_prev_exe "$H/.local/oab-computer/oab-computer.app"
echo previous-plist >"$PLIST"
cat >"$T/launchctl-lock-app" <<'STUB'
#!/bin/bash
echo "$*" >>"$LCTL_LOG"
if [ "$1" = bootstrap ]; then
  N=$(cat "$LCTL_LOG.n" 2>/dev/null || echo 0); echo $((N+1)) >"$LCTL_LOG.n"
  if [ "$N" = 0 ]; then chmod 555 "$(dirname "$APP_DIR")"; exit 5; fi
  exit 0
fi
[ "$1" = print ] && exit 1
exit 0
STUB
chmod 755 "$T/launchctl-lock-app"
export LCTL_LOG=$T/launchctl-appfail.log APP_DIR=$H/.local/oab-computer/oab-computer.app
: >"$LCTL_LOG"
ALLOW_UNSIGNED=1 INSTALL_HOME="$H" SKIP_TAILSCALE=1 OAB_TEST_LAUNCHCTL="$T/launchctl-lock-app" \
  /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$T/out-appfail.log" 2>&1
RC=$?
chmod -R u+w "$H" 2>/dev/null
unset APP_DIR
[ "$RC" = 75 ] && ok "appfail: exit 75 marks a failed recovery" || { cat "$T/out-appfail.log" >&2; fail "appfail: exit $RC, wanted 75"; }
grep -q 'could not restore the previous app' "$T/out-appfail.log" && ok "appfail: the failed app restore is named" || fail "appfail: restore failure not named"
[ "$(grep -c '^bootstrap ' "$LCTL_LOG")" = 1 ] && ok "appfail: the previous agent was not bootstrapped" || fail "appfail: expected only the first bootstrap"
grep -q 'restored the previous app' "$T/out-appfail.log" && fail "appfail: claimed an app restore that failed" || ok "appfail: no false app restore claim"

# A signal after the bootout runs the rollback too (set -E and the INT/TERM/HUP trap): the previous app and plist
# come back, the previous agent is bootstrapped, and the exit status is 128+signal.
for SIG in INT:130 TERM:143 HUP:129; do
  NAME=${SIG%%:*}; WANT=${SIG##*:}
  H=$T/home-sig-$NAME
  PLIST=$H/Library/LaunchAgents/dev.openab.computer.plist
  mkdir -p "$H/.local/oab-computer/oab-computer.app/Contents" "$H/Library/LaunchAgents"
  echo previous-app >"$H/.local/oab-computer/oab-computer.app/Contents/marker"
  mk_prev_exe "$H/.local/oab-computer/oab-computer.app"
  echo previous-plist >"$PLIST"
  export LCTL_LOG=$T/launchctl-sig-$NAME.log
  : >"$LCTL_LOG"
  ALLOW_UNSIGNED=1 INSTALL_HOME="$H" SKIP_TAILSCALE=1 OAB_TEST_LAUNCHCTL="$T/launchctl" OAB_TEST_SIGNAL=$NAME \
    /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$T/out-sig-$NAME.log" 2>&1
  RC=$?
  [ "$RC" = "$WANT" ] && ok "sig-$NAME: exit $RC" || { cat "$T/out-sig-$NAME.log" >&2; fail "sig-$NAME: exit $RC, wanted $WANT"; }
  grep -q 'restoring the previous app and LaunchAgent' "$T/out-sig-$NAME.log" && ok "sig-$NAME: rollback ran" || fail "sig-$NAME: rollback did not run"
  [ "$(cat "$H/.local/oab-computer/oab-computer.app/Contents/marker" 2>/dev/null)" = previous-app ] && ok "sig-$NAME: previous app restored" || fail "sig-$NAME: previous app not restored"
  [ "$(cat "$PLIST" 2>/dev/null)" = previous-plist ] && ok "sig-$NAME: previous plist restored" || fail "sig-$NAME: previous plist not restored"
  grep -q "^bootstrap gui/$(id -u) $PLIST\$" "$LCTL_LOG" && ok "sig-$NAME: previous agent bootstrapped again" || fail "sig-$NAME: no bootstrap of the previous agent"
done
# A signal during the stop window (right after the bootout, before the old agent is confirmed stopped and long
# before the app swap) runs the rollback too: the INT/TERM/HUP traps are armed BEFORE the bootout.
# The stub launchctl signals its parent installer when it is asked to boot out the agent.
cat >"$T/launchctl-sigstop" <<'STUB'
#!/bin/bash
echo "$*" >>"$LCTL_LOG"
if [ "$1" = bootstrap ]; then exit 0; fi
if [ "$1" = bootout ] && [ "$2" = "gui/$(id -u)/dev.openab.computer" ]; then kill -s "$STOP_SIG" "$PPID"; exit 0; fi
[ "$1" = print ] && exit 1
exit 0
STUB
chmod 755 "$T/launchctl-sigstop"
for SIG in INT:130 TERM:143 HUP:129; do
  NAME=${SIG%%:*}; WANT=${SIG##*:}
  H=$T/home-stopsig-$NAME
  PLIST=$H/Library/LaunchAgents/dev.openab.computer.plist
  mkdir -p "$H/.local/oab-computer/oab-computer.app/Contents" "$H/Library/LaunchAgents"
  echo previous-app >"$H/.local/oab-computer/oab-computer.app/Contents/marker"
  mk_prev_exe "$H/.local/oab-computer/oab-computer.app"
  echo previous-plist >"$PLIST"
  export LCTL_LOG=$T/launchctl-stopsig-$NAME.log STOP_SIG=$NAME
  : >"$LCTL_LOG"
  ALLOW_UNSIGNED=1 INSTALL_HOME="$H" SKIP_TAILSCALE=1 OAB_TEST_LAUNCHCTL="$T/launchctl-sigstop" \
    /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$T/out-stopsig-$NAME.log" 2>&1
  RC=$?
  [ "$RC" = "$WANT" ] && ok "stopsig-$NAME: exit $RC" || { cat "$T/out-stopsig-$NAME.log" >&2; fail "stopsig-$NAME: exit $RC, wanted $WANT"; }
  grep -q 'restoring the previous app and LaunchAgent' "$T/out-stopsig-$NAME.log" && ok "stopsig-$NAME: rollback ran during the stop window" || fail "stopsig-$NAME: rollback did not run"
  [ "$(cat "$PLIST" 2>/dev/null)" = previous-plist ] && ok "stopsig-$NAME: previous plist intact" || fail "stopsig-$NAME: previous plist lost"
  grep -q "^bootstrap gui/$(id -u) $PLIST\$" "$LCTL_LOG" && ok "stopsig-$NAME: previous agent bootstrapped again" || fail "stopsig-$NAME: agent left stopped"
done
unset STOP_SIG
# Trap ordering: the signal traps are armed before the bootout, so the comment about the window is true.
[ "$(grep -n "trap 'rollback 130' INT" "$INSTALLER" | head -1 | cut -d: -f1)" -lt "$(grep -n '^  "\$LCTL" bootout "gui/\$UID_/\$LABEL"' "$INSTALLER" | head -1 | cut -d: -f1)" ] && ok "traps are armed before the bootout" || fail "traps are armed after the bootout"

# The previous app was moved aside by the repair (dangling symlink at $APP) and the install fails after the stop:
# the app is not at the canonical path, so the rollback must not bootstrap the old plist at a missing executable.
# It reports RECOVERY FAILED (exit 75) and names the moved-aside path.
H=$T/home-asidefail
PLIST=$H/Library/LaunchAgents/dev.openab.computer.plist
mkdir -p "$H/.local/oab-computer" "$H/Library/LaunchAgents"
ln -s "$T/missing-app" "$H/.local/oab-computer/oab-computer.app"
echo previous-plist >"$PLIST"
export LCTL_LOG=$T/launchctl-asidefail.log
: >"$LCTL_LOG"
ALLOW_UNSIGNED=1 INSTALL_HOME="$H" SKIP_TAILSCALE=1 OAB_TEST_LAUNCHCTL="$T/launchctl" OAB_TEST_FAIL=swap \
  /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$T/out-asidefail.log" 2>&1
RC=$?
[ "$RC" = 75 ] && ok "asidefail: exit 75 marks a failed recovery" || { cat "$T/out-asidefail.log" >&2; fail "asidefail: exit $RC, wanted 75"; }
grep -q 'moved aside .*oab-computer.app to ' "$T/out-asidefail.log" && ok "asidefail: the app was moved aside" || fail "asidefail: the test did not move the app aside"
grep -q 'RECOVERY FAILED' "$T/out-asidefail.log" && ok "asidefail: RECOVERY FAILED reported" || fail "asidefail: no RECOVERY FAILED"
grep -q 'the previous app is not runnable' "$T/out-asidefail.log" && grep -q 'Moved aside by this run:.*moved-aside' "$T/out-asidefail.log" && ok "asidefail: the moved-aside path is named" || fail "asidefail: moved-aside path not named"
grep -q '^bootstrap ' "$LCTL_LOG" && fail "asidefail: bootstrapped a plist whose executable is missing" || ok "asidefail: no bootstrap at a missing executable"
grep -q 'bootstrapping the previous agent again' "$T/out-asidefail.log" && fail "asidefail: announced a bootstrap" || ok "asidefail: no bootstrap announced"

# Success case of the same check: the previous app is restored at the canonical path, runnable, and its plist is bootstrapped.
H=$T/home-runnable
PLIST=$H/Library/LaunchAgents/dev.openab.computer.plist
mkdir -p "$H/Library/LaunchAgents" "$H/.local/oab-computer"
mk_prev_exe "$H/.local/oab-computer/oab-computer.app"
echo previous-plist >"$PLIST"
export LCTL_LOG=$T/launchctl-runnable.log
: >"$LCTL_LOG"
ALLOW_UNSIGNED=1 INSTALL_HOME="$H" SKIP_TAILSCALE=1 OAB_TEST_LAUNCHCTL="$T/launchctl" OAB_TEST_FAIL=plist \
  /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$T/out-runnable.log" 2>&1
RC=$?
[ "$RC" != 0 ] && [ "$RC" != 75 ] && ok "runnable: installer failed as injected (exit $RC)" || fail "runnable: exit $RC"
[ "$("$H/.local/oab-computer/oab-computer.app/Contents/MacOS/oab-computer" 2>/dev/null)" = previous ] && ok "runnable: the restored previous app runs" || fail "runnable: restored app is missing or not runnable"
grep -q 'RECOVERY FAILED' "$T/out-runnable.log" && fail "runnable: reported RECOVERY FAILED on a good restore" || ok "runnable: no RECOVERY FAILED on a good restore"
grep -q "^bootstrap gui/$(id -u) $PLIST\$" "$LCTL_LOG" && ok "runnable: previous agent bootstrapped" || fail "runnable: no bootstrap"

# errtrace: the ERR trap is inherited by functions.
grep -q '^set -Eeuo pipefail' "$INSTALLER" && ok "installer sets errtrace (-E)" || fail "installer lacks set -E"

[ "$FAIL" = 0 ] && echo "rollback: passed" || echo "rollback: FAILED" >&2
exit "$FAIL"
