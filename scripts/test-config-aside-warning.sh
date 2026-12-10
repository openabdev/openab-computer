#!/bin/bash
# Installer ownership hardening: when a root-owned ~/.config/oab-computer is moved aside, the installer exits 0, carries
# over by CONTENT the token and switchboard files that are readable regular single-link files (as user-owned
# 0600 copies), never follows a symlink or hard link, leaves the root-owned original untouched, and warns,
# naming exactly the files that were lost. Runs in a mktemp fake HOME under /tmp; root fixtures use `sudo -n` only there.
#
#   scripts/test-config-aside-warning.sh     exit 0 = pass, 1 = fail
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
INSTALLER="$HERE/install-prebuilt.sh"
T=$(mktemp -d /tmp/oab-cfgwarn.XXXXXX)
FAIL=0
cleanup() {
  case "$T" in /tmp/oab-cfgwarn.*) ;; *) echo "cleanup: refusing to remove '$T'" >&2; return ;; esac
  chmod -R u+rwX "$T" 2>/dev/null
  sudo -n /bin/rm -rf "$T" 2>/dev/null || rm -rf "$T"
}
trap cleanup EXIT
ok() { echo "ok: $*"; }
fail() { echo "FAIL: $*" >&2; FAIL=1; }
sudo -n true 2>/dev/null || { echo "FAIL: sudo -n is unavailable" >&2; exit 1; }

# Probe whether this macOS kernel allows an unprivileged user to rename a root-owned 0755 directory
# inside a user-owned writable parent directory (macOS 15 returns EACCES; newer macOS allows it).
CAN_RENAME_ROOT_DIR=0
mkdir -p "$T/probe-parent"
if sudo -n /bin/mkdir -m 755 "$T/probe-parent/rootdir"; then
  if mv "$T/probe-parent/rootdir" "$T/probe-parent/rootdir.moved" 2>/dev/null; then
    CAN_RENAME_ROOT_DIR=1
  fi
else
  echo "FAIL: cannot create root-owned probe directory" >&2
  exit 1
fi
echo "info: unprivileged rename of root-owned 0755 dir: CAN_RENAME_ROOT_DIR=$CAN_RENAME_ROOT_DIR"

APP="$T/src/oab-computer.app"
mkdir -p "$APP/Contents/MacOS"
printf '#!/bin/sh\necho 0.0.0\n' >"$APP/Contents/MacOS/oab-computer"
chmod 755 "$APP/Contents/MacOS/oab-computer"
/usr/bin/plutil -create xml1 "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string dev.openab.computer' "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleShortVersionString string 0.0.0' "$APP/Contents/Info.plist"

newcase() { # $1 = case name; builds a root-owned config dir with token + switchboard.url/secret
  H=$T/$1; CFG=$H/.config/oab-computer
  mkdir -p "$H/.local" "$H/.config" "$H/Library/LaunchAgents" "$H/Library/Logs"
  printf 'https://sb.example.invalid\n' >"$T/sb.url"
  printf 'secret-value-%s\n' "$1" >"$T/sb.secret"
  printf 'oldtoken-%s\n' "$1" >"$T/old.token"
  sudo -n /usr/bin/install -d -o root -g wheel -m 755 "$CFG"
  sudo -n /usr/bin/install -o root -g wheel -m 644 "$T/sb.url" "$CFG/switchboard.url"
  sudo -n /usr/bin/install -o root -g wheel -m 644 "$T/sb.secret" "$CFG/switchboard.secret"
  sudo -n /usr/bin/install -o root -g wheel -m 644 "$T/old.token" "$CFG/token"
}
runit() {
  ALLOW_UNSIGNED=1 INSTALL_HOME="$H" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
    /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$T/$1.log" 2>&1
  RC=$?
  ASIDE=$(ls -d "$H"/.config/.oab-computer.moved-aside.* 2>/dev/null | head -n 1)
}
mode_of() { /usr/bin/stat -f '%Lp %u' "$1" 2>/dev/null; }
check_user_0600() { [ "$(mode_of "$1")" = "600 $(id -u)" ]; }

if [ "$CAN_RENAME_ROOT_DIR" = 0 ]; then
  # macOS 15 EACCES path: unprivileged rename of a top-level root-owned config dir fails closed (exit 73),
  # leaving the root-owned config dir and any fixtures untouched and writing no plist or app.
  newcase readable
  BEFORE=$(sudo -n /usr/bin/stat -f '%u %Lp %i' "$CFG/token" "$CFG/switchboard.url" "$CFG/switchboard.secret"; sudo -n /usr/bin/stat -f '%u %Lp %i' "$CFG")
  runit readable
  [ "$RC" = 73 ] && ok "readable (EACCES): installer failed closed with exit 73" || { cat "$T/readable.log" >&2; fail "readable (EACCES): installer exit $RC, want 73"; }
  [ -z "$ASIDE" ] && ok "readable (EACCES): config directory not moved aside" || fail "readable (EACCES): unexpected moved-aside dir $ASIDE"
  grep -qF "cannot move $CFG aside" "$T/readable.log" && ok "readable (EACCES): error names $CFG" || fail "readable (EACCES): error does not name $CFG"
  AFTER=$(sudo -n /usr/bin/stat -f '%u %Lp %i' "$CFG/token" "$CFG/switchboard.url" "$CFG/switchboard.secret"; sudo -n /usr/bin/stat -f '%u %Lp %i' "$CFG")
  [ "$BEFORE" = "$AFTER" ] && ok "readable (EACCES): root-owned original untouched (owner, mode, inode)" || fail "readable (EACCES): original changed"
  [ "$(sudo -n /bin/cat "$CFG/switchboard.secret")" = "secret-value-readable" ] && ok "readable (EACCES): original content untouched" || fail "readable (EACCES): original content changed"
  [ ! -e "$H/Library/LaunchAgents/dev.openab.computer.plist" ] && ok "readable (EACCES): no plist written" || fail "readable (EACCES): plist was written"
  [ ! -e "$H/.local/oab-computer/oab-computer.app" ] && ok "readable (EACCES): no app written" || fail "readable (EACCES): app was written"

  newcase symlink
  printf 'VICTIM-CONTENT\n' >"$T/victim"
  sudo -n /bin/rm -f "$CFG/switchboard.url"
  sudo -n /bin/ln -s "$T/victim" "$CFG/switchboard.url"
  runit symlink
  [ "$RC" = 73 ] && ok "symlink (EACCES): installer failed closed with exit 73" || { cat "$T/symlink.log" >&2; fail "symlink (EACCES): installer exit $RC, want 73"; }
  [ -z "$ASIDE" ] && ok "symlink (EACCES): config directory not moved aside" || fail "symlink (EACCES): unexpected moved-aside dir $ASIDE"
  [ "$(cat "$T/victim")" = "VICTIM-CONTENT" ] && ok "symlink (EACCES): victim untouched" || fail "symlink (EACCES): victim changed"
  [ -L "$CFG/switchboard.url" ] && ok "symlink (EACCES): symlink entry untouched" || fail "symlink (EACCES): symlink entry changed"
  [ ! -e "$H/Library/LaunchAgents/dev.openab.computer.plist" ] && ok "symlink (EACCES): no plist written" || fail "symlink (EACCES): plist was written"
  [ ! -e "$H/.local/oab-computer/oab-computer.app" ] && ok "symlink (EACCES): no app written" || fail "symlink (EACCES): app was written"

  newcase hardlink
  printf 'HARDLINK-VICTIM\n' >"$T/hvictim"
  sudo -n /usr/sbin/chown root:wheel "$T/hvictim"
  sudo -n /bin/chmod 644 "$T/hvictim"
  sudo -n /bin/rm -f "$CFG/switchboard.secret"
  sudo -n /bin/ln "$T/hvictim" "$CFG/switchboard.secret"
  runit hardlink
  [ "$RC" = 73 ] && ok "hardlink (EACCES): installer failed closed with exit 73" || { cat "$T/hardlink.log" >&2; fail "hardlink (EACCES): installer exit $RC, want 73"; }
  [ -z "$ASIDE" ] && ok "hardlink (EACCES): config directory not moved aside" || fail "hardlink (EACCES): unexpected moved-aside dir $ASIDE"
  [ "$(sudo -n /usr/bin/stat -f '%u %Lp %l' "$T/hvictim")" = "0 644 2" ] && ok "hardlink (EACCES): victim untouched (root, 644, still 2 links)" || fail "hardlink (EACCES): victim changed"
  [ ! -e "$H/Library/LaunchAgents/dev.openab.computer.plist" ] && ok "hardlink (EACCES): no plist written" || fail "hardlink (EACCES): plist was written"
  [ ! -e "$H/.local/oab-computer/oab-computer.app" ] && ok "hardlink (EACCES): no app written" || fail "hardlink (EACCES): app was written"

  ok "eacces-kernel: carry-over cases not reached (installer fails closed with exit 73 before touching config dir)"
else
# --- case 1: everything readable is carried over as user-owned 0600 copies; the original is untouched
newcase readable
BEFORE=$(sudo -n /usr/bin/stat -f '%u %Lp %i' "$CFG/token" "$CFG/switchboard.url" "$CFG/switchboard.secret"; sudo -n /usr/bin/stat -f '%u %Lp %i' "$CFG")
runit readable
[ "$RC" = 0 ] && ok "readable: installer exit 0" || { cat "$T/readable.log" >&2; fail "readable: installer exit $RC, want 0"; }
[ -n "$ASIDE" ] && ok "readable: config directory was moved aside" || fail "readable: config directory was not moved aside"
for f in token switchboard.url switchboard.secret; do
  check_user_0600 "$H/.config/oab-computer/$f" && ok "readable: $f carried over as user-owned 0600" || fail "readable: $f not a user-owned 0600 copy ($(mode_of "$H/.config/oab-computer/$f"))"
done
[ "$(cat "$H/.config/oab-computer/token")" = "oldtoken-readable" ] && ok "readable: token content preserved (not rotated)" || fail "readable: token changed"
[ "$(cat "$H/.config/oab-computer/switchboard.secret")" = "secret-value-readable" ] && ok "readable: secret content preserved" || fail "readable: secret content differs"
[ "$(/usr/bin/stat -f %i "$H/.config/oab-computer/token")" != "$(sudo -n /usr/bin/stat -f %i "$ASIDE/token")" ] && ok "readable: copies are new inodes" || fail "readable: inode was kept"
AFTER=$(sudo -n /usr/bin/stat -f '%u %Lp %i' "$ASIDE/token" "$ASIDE/switchboard.url" "$ASIDE/switchboard.secret"; sudo -n /usr/bin/stat -f '%u %Lp %i' "$ASIDE")
# the directory inode differs only in %i of the path name, which does not change on rename
[ "$BEFORE" = "$AFTER" ] && ok "readable: root-owned original untouched (owner, mode, inode)" || fail "readable: original changed"
[ "$(sudo -n /bin/cat "$ASIDE/switchboard.secret")" = "secret-value-readable" ] && ok "readable: original content untouched" || fail "readable: original content changed"
grep -q -- '--switchboard' "$H/Library/LaunchAgents/dev.openab.computer.plist" && ok "readable: plist keeps --switchboard" || fail "readable: plist lost --switchboard"
! grep -q 'NOT carried over' "$T/readable.log" && ok "readable: no loss warning" || fail "readable: unexpected loss warning"
grep -qF "$ASIDE" < <(grep -F WARNING "$T/readable.log") && grep -q 'sudo rm -rf' < <(grep -F WARNING "$T/readable.log") && ok "readable: warning names the old path and says to delete it with sudo" || fail "readable: leftover warning missing or lacks path/sudo"
[ -d "$ASIDE" ] && ok "readable: old directory not deleted by the installer" || fail "readable: old directory was deleted"

# --- case 2: an unreadable file is reported by name and not carried over
newcase unreadable
sudo -n /bin/chmod 600 "$CFG/switchboard.secret"
runit unreadable
[ "$RC" = 0 ] && ok "unreadable: installer exit 0" || fail "unreadable: installer exit $RC"
grep -q 'WARNING.*NOT carried over: switchboard.secret$' "$T/unreadable.log" && ok "unreadable: warning lists exactly switchboard.secret" || { cat "$T/unreadable.log" >&2; fail "unreadable: warning does not list exactly switchboard.secret"; }
[ ! -e "$H/.config/oab-computer/switchboard.secret" ] && ok "unreadable: nothing created for the unreadable file" || fail "unreadable: file was created"
[ -n "$ASIDE" ] && grep -qF "$ASIDE" < <(grep -F WARNING "$T/unreadable.log") && ok "unreadable: warning names the moved-aside path" || fail "unreadable: warning lacks the path"
check_user_0600 "$H/.config/oab-computer/token" && ok "unreadable: readable token still carried" || fail "unreadable: token not carried"
! grep -q -- '--switchboard' "$H/Library/LaunchAgents/dev.openab.computer.plist" && ok "unreadable: plist has no --switchboard (secret missing)" || fail "unreadable: plist has --switchboard"

# --- case 3: a symlink planted as a file is not followed or copied
newcase symlink
printf 'VICTIM-CONTENT\n' >"$T/victim"
sudo -n /bin/rm -f "$CFG/switchboard.url"
sudo -n /bin/ln -s "$T/victim" "$CFG/switchboard.url"
runit symlink
[ "$RC" = 0 ] && ok "symlink: installer exit 0" || fail "symlink: installer exit $RC"
[ ! -e "$H/.config/oab-computer/switchboard.url" ] && ok "symlink: target not copied" || fail "symlink: symlink target was copied"
! grep -rqF VICTIM-CONTENT "$H/.config/oab-computer" && ok "symlink: victim content absent from the new directory" || fail "symlink: victim content leaked"
grep -q 'WARNING.*NOT carried over: switchboard.url$' "$T/symlink.log" && ok "symlink: reported as lost" || fail "symlink: not reported"
[ "$(cat "$T/victim")" = "VICTIM-CONTENT" ] && [ "$(sudo -n /usr/bin/stat -f %u "$T/victim")" = "$(id -u)" ] && ok "symlink: victim untouched" || fail "symlink: victim changed"
[ -L "$ASIDE/switchboard.url" ] && ok "symlink: original link untouched" || fail "symlink: original link changed"

# --- case 4: a hard link planted as a file is not copied
newcase hardlink
printf 'HARDLINK-VICTIM\n' >"$T/hvictim"
sudo -n /usr/sbin/chown root:wheel "$T/hvictim"
sudo -n /bin/chmod 644 "$T/hvictim"
sudo -n /bin/rm -f "$CFG/switchboard.secret"
sudo -n /bin/ln "$T/hvictim" "$CFG/switchboard.secret"
runit hardlink
[ "$RC" = 0 ] && ok "hardlink: installer exit 0" || fail "hardlink: installer exit $RC"
[ ! -e "$H/.config/oab-computer/switchboard.secret" ] && ok "hardlink: linked file not copied" || fail "hardlink: linked file was copied"
! grep -rqF HARDLINK-VICTIM "$H/.config/oab-computer" && ok "hardlink: victim content absent from the new directory" || fail "hardlink: victim content leaked"
grep -q 'WARNING.*NOT carried over: switchboard.secret$' "$T/hardlink.log" && ok "hardlink: reported as lost" || fail "hardlink: not reported"
[ "$(sudo -n /usr/bin/stat -f '%u %Lp %l' "$T/hvictim")" = "0 644 2" ] && ok "hardlink: victim untouched (root, 644, still 2 links)" || fail "hardlink: victim changed"

# --- case 5: privilege flags in the moved-aside directory are not carried; the profile is observe
newcase privflags
printf 'owner\n' >"$T/p.profile"; printf 'allow\n' >"$T/p.secure"
sudo -n /usr/bin/install -o root -g wheel -m 644 "$T/p.profile" "$CFG/switchboard.profile"
sudo -n /usr/bin/install -o root -g wheel -m 644 "$T/p.secure" "$CFG/switchboard.secure-set-value"
runit privflags
[ "$RC" = 0 ] && ok "privflags: installer exit 0" || fail "privflags: installer exit $RC"
PL="$H/Library/LaunchAgents/dev.openab.computer.plist"
grep -q -- '--switchboard' "$PL" && ok "privflags: plist keeps --switchboard" || fail "privflags: plist lost --switchboard"
! grep -q -- 'owner' "$PL" && ok "privflags: no owner profile in the plist" || fail "privflags: owner profile in the plist"
! grep -q -- 'allow-secure-set-value' "$PL" && ok "privflags: no secure set_value flag in the plist" || fail "privflags: secure flag in the plist"
grep -q observe < <(grep -A1 -- '--switchboard-profile' "$PL") && ok "privflags: profile is observe" || fail "privflags: profile is not observe"
[ ! -e "$H/.config/oab-computer/switchboard.secure-set-value" ] && ok "privflags: secure-set-value not copied" || fail "privflags: secure-set-value copied"
[ "$(cat "$H/.config/oab-computer/switchboard.profile")" = observe ] && ok "privflags: carried profile file says observe" || fail "privflags: profile file wrong"
[ -n "$ASIDE" ] && grep -qF "$ASIDE" < <(grep -F WARNING "$T/privflags.log") && ok "privflags: warning names the old path" || fail "privflags: warning lacks the old path"
check_user_0600 "$H/.config/oab-computer/token" && ok "privflags: token carried as user-owned 0600" || fail "privflags: token not carried"
fi

[ "$FAIL" = 0 ] && echo "config-aside-warning: passed" || echo "config-aside-warning: FAILED" >&2
exit "$FAIL"
