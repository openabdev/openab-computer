#!/bin/bash
# Behavioural check of scripts/pkg/postinstall (installer ownership hardening). The root phase is run as root with `sudo -n`
# against a fake home under /tmp. Before and after the run, the whole fake home is snapshotted (path, owner, group,
# mode, mtime, size, inode), so any write the root phase makes under it shows up, whatever command or redirection made
# it. A mutant with one injected root-phase write must be detected, which shows the snapshot check can fail.
#
# The copy of postinstall that runs has its external lookup/launch binaries replaced by stubs (scutil, stat, dscl,
# launchctl) and its payload path pointed under the temp directory. Its own logic is otherwise unchanged. The helper is a
# stub that records its uid and HOME; the real sudo -H -u drops to the current user, so the helper's uid shows the
# credential change.
#
#   scripts/test-postinstall.sh     exit 0 = all cases pass, 1 = any case failed
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
POST="$HERE/pkg/postinstall"
ME=$(id -un)
MEUID=$(id -u)
T=$(mktemp -d /tmp/oab-postinstall.XXXXXX)
FAIL=0

cleanup() {
  case "$T" in /tmp/oab-postinstall.*) ;; *) echo "cleanup: refusing to remove '$T'" >&2; return ;; esac
  chmod -R u+rwX "$T" 2>/dev/null
  sudo -n /bin/rm -rf "$T" 2>/dev/null || rm -rf "$T"
  if [ -e "$T" ]; then echo "cleanup: $T still exists" >&2; fi
}
trap cleanup EXIT

ok() { echo "ok: $*"; }
fail() { echo "FAIL: $*" >&2; FAIL=1; }

if ! sudo -n true 2>/dev/null; then
  echo "FAIL: sudo -n is unavailable, so the root phase cannot be run; no case was run" >&2
  exit 1
fi

FH="$T/home"
S="$T/stubs"
CALLS="$T/calls.log"
HELPER_LOG="$T/helper.log"
mkdir -p "$FH/.local/oab-computer/oab-computer.app/Contents/MacOS" "$FH/.config/oab-computer" \
  "$FH/Library/LaunchAgents" "$FH/Library/Logs" "$S" "$T/pkg" "$T/payload/oab-computer.app"
printf 'fixture-token\n' >"$FH/.config/oab-computer/token"
printf '<plist/>\n' >"$FH/Library/LaunchAgents/dev.openab.computer.plist"
: >"$CALLS"

# Stubs. Each records its own uid, so the log shows which context ran it.
# Simulate `/dev/console` owned by root even when a desktop user is logged in in DynamicStore.
cat >"$S/stat" <<SH
#!/bin/bash
echo "uid=\$(/usr/bin/id -u) stat \$*" >>"$CALLS"
echo "root"
SH
cat >"$S/scutil" <<SH
#!/bin/bash
QUERY=\$(cat)
echo "uid=\$(/usr/bin/id -u) scutil \$* query=\$QUERY" >>"$CALLS"
[ "\$QUERY" = "show State:/Users/ConsoleUser" ] || { echo "unexpected scutil query: \$QUERY" >&2; exit 64; }
U=\$(cat "$T/console-user")
cat <<EOF
<dictionary> {
  GID : 20
EOF
if [ -n "\$U" ]; then
  printf '  Name : %s\n' "\$U"
else
  printf '  Name : \n'
fi
cat <<EOF
  SessionInfo : <dictionary> {
    Name : nesteduser
  }
  UID : 501
}
EOF
SH
cat >"$S/dscl" <<SH
#!/bin/bash
echo "uid=\$(/usr/bin/id -u) dscl \$*" >>"$CALLS"
echo "NFSHomeDirectory: $FH"
SH
cat >"$S/launchctl" <<SH
#!/bin/bash
echo "uid=\$(/usr/bin/id -u) launchctl \$*" >>"$CALLS"
[ "\$1" = asuser ] || exit 64
shift 2
exec "\$@"
SH
cat >"$T/pkg/install-prebuilt.sh" <<SH
#!/bin/bash
echo "uid=\$(/usr/bin/id -u) home=\$HOME args=\$*" >>"$HELPER_LOG"
SH
chmod 755 "$S/stat" "$S/scutil" "$S/dscl" "$S/launchctl" "$T/pkg/install-prebuilt.sh"

# The copy of postinstall that runs: the external binary paths become stubs, and the payload path moves under $T.
sed -e "s|/usr/bin/stat |$S/stat |" -e "s|/usr/sbin/scutil|$S/scutil|" -e "s|/usr/bin/dscl |$S/dscl |" -e "s|/bin/launchctl |$S/launchctl |" \
  -e "s|^SOURCE=\"/Library/Application Support/OpenAB/computer/oab-computer.app\"|SOURCE=\"$T/payload/oab-computer.app\"|" \
  "$POST" >"$T/pkg/postinstall"
chmod 755 "$T/pkg/postinstall"
if ! grep -q "^SOURCE=\"$T/payload" "$T/pkg/postinstall" || ! grep -q "$S/scutil" "$T/pkg/postinstall" || ! grep -q "$S/dscl ." "$T/pkg/postinstall"; then
  echo "FAIL: the stub substitution did not apply to postinstall" >&2; exit 1
fi

# The mutant: the same script with one root-phase write under the fake home, injected before the helper is started.
MARK='SCRIPT_DIR=$(cd'
N=$(grep -n -F "$MARK" "$T/pkg/postinstall" | head -n 1 | cut -d: -f1)
[ -n "$N" ] || { echo "FAIL: the mutant injection point is missing" >&2; exit 1; }
{
  head -n $((N - 1)) "$T/pkg/postinstall"
  printf 'touch "%s"\n' "$FH/.root-phase-write"
  tail -n +"$N" "$T/pkg/postinstall"
} >"$T/pkg/postinstall.mutant"
chmod 755 "$T/pkg/postinstall.mutant"
if ! bash -n "$T/pkg/postinstall.mutant" || ! grep -q 'root-phase-write' "$T/pkg/postinstall.mutant"; then
  echo "FAIL: the mutant injection did not produce a valid script" >&2; exit 1
fi

# snap DIR: one line per entry (path, owner, group, mode, mtime, size, inode), sorted.
snap() { (cd "$1" && /usr/bin/find . -print0 | /usr/bin/xargs -0 /usr/bin/stat -f '%N %u %g %Lp %m %z %i' | /usr/bin/sort); }

# run_phase SCRIPT TAG: runs SCRIPT as root, the way Installer.app runs package scripts. Output and status go to $T/TAG.*.
run_phase() {
  : >"$CALLS"
  rm -f "$HELPER_LOG"
  # shellcheck disable=SC2024  # the redirect targets a user-owned temp file on purpose
  sudo -n /bin/bash "$1" >"$T/$2.out" 2>&1
  echo $? >"$T/$2.rc"
}

# ---------------------------------------------------------------- case A: a normal console user (even when /dev/console stat is root)
echo "case A: console user $ME via dynamic store, root phase runs, helper started as that user"
printf '%s\n' "$ME" >"$T/console-user"
snap "$FH" >"$T/A.before"
run_phase "$T/pkg/postinstall" A
RC=$(cat "$T/A.rc")
[ "$RC" = 0 ] && ok "case A: postinstall exit 0" || { cat "$T/A.out" >&2; fail "case A: postinstall exit $RC"; }
grep -q '^uid=0 scutil .*query=show State:/Users/ConsoleUser$' "$CALLS" && grep -q '^uid=0 dscl' "$CALLS" \
  && ok "case A: the console-user lookup ran as root (uid 0) via scutil for State:/Users/ConsoleUser" || fail "case A: the scutil console-user lookup did not run as root for State:/Users/ConsoleUser"
if grep -q 'stat ' "$CALLS"; then
  fail "case A: postinstall still invoked stat instead of scutil"
else
  ok "case A: postinstall ignores /dev/console owner (stat not called)"
fi
grep -qx "uid=$MEUID home=$FH args=$T/payload/oab-computer.app --allow-login auto" "$HELPER_LOG" 2>/dev/null \
  && ok "case A: the helper ran as uid $MEUID (not root) with HOME set to the fake home" \
  || { cat "$HELPER_LOG" 2>/dev/null >&2; fail "case A: the helper did not run as uid $MEUID with the expected HOME and arguments"; }
grep -q "^uid=0 launchctl asuser $MEUID " "$CALLS" \
  && ok "case A: launchctl asuser ran as root with the console uid" || fail "case A: no launchctl asuser call for uid $MEUID"
snap "$FH" >"$T/A.after"
if cmp -s "$T/A.before" "$T/A.after"; then
  ok "case A: no entry under the fake home changed (owner, mode, mtime, size or inode)"
else
  diff "$T/A.before" "$T/A.after" >&2; fail "case A: the root phase or the helper changed the fake home"
fi
if [ -n "$(/usr/bin/find "$FH" ! -user "$MEUID" 2>/dev/null)" ]; then
  fail "case A: the fake home has entries that are not owned by $ME"
else
  ok "case A: every entry under the fake home is still owned by $ME"
fi

# ---------------------------------------------------------------- case B: no real console user
for U in root loginwindow _mbsetupuser ""; do
  LABEL="${U:-empty}"
  echo "case B ($LABEL): console user is $LABEL, postinstall refuses before anything else"
  printf '%s' "$U" >"$T/console-user"
  [ -n "$U" ] && printf '\n' >>"$T/console-user"
  snap "$FH" >"$T/B.before"
  run_phase "$T/pkg/postinstall" B
  [ "$(cat "$T/B.rc")" = 1 ] && ok "case B ($LABEL): exit 1" || { cat "$T/B.out" >&2; fail "case B ($LABEL): exit $(cat "$T/B.rc"), want 1"; }
  grep -q 'oab-computer: no logged-in desktop user; sign in, then run the package again' "$T/B.out" \
    && ok "case B ($LABEL): original error message preserved" || fail "case B ($LABEL): expected error message missing"
  [ ! -e "$HELPER_LOG" ] && ok "case B ($LABEL): the helper was not started" || fail "case B ($LABEL): the helper was started"
  snap "$FH" >"$T/B.after"
  cmp -s "$T/B.before" "$T/B.after" && ok "case B ($LABEL): the fake home is unchanged" || fail "case B ($LABEL): the fake home changed"
done

# ---------------------------------------------------------------- case C: the check fails on a root-phase write (mutant)
echo "case C: mutant postinstall writes one root-owned file under the fake home before the helper"
printf '%s\n' "$ME" >"$T/console-user"
snap "$FH" >"$T/C.before"
run_phase "$T/pkg/postinstall.mutant" C
snap "$FH" >"$T/C.after"
if ! cmp -s "$T/C.before" "$T/C.after" && [ -e "$FH/.root-phase-write" ] \
   && [ "$(/usr/bin/stat -f %u "$FH/.root-phase-write")" = 0 ]; then
  ok "case C: the snapshot check detects the injected root-owned write"
else
  fail "case C: the snapshot check did not detect the injected root-phase write"
fi

if [ "$FAIL" = 0 ]; then
  echo "postinstall: all cases passed"
else
  echo "postinstall: FAILED" >&2
fi
exit "$FAIL"
