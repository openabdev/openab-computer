#!/bin/bash
# Move-aside test. Runs the real install-prebuilt.sh against a mktemp fake HOME under /tmp (never the
# real home) and checks that an entry at one of its four user paths is renamed aside, never re-owned,
# and that a root-owned fixture keeps its owner and bytes.
#
# Root-owned fixtures are created and removed with `sudo -n`. If sudo -n is unavailable the test fails;
# it does not simulate the root-owned cases with another account.
#
#   scripts/test-move-aside.sh     exit 0 = all cases pass, 1 = any case failed
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
INSTALLER="$HERE/install-prebuilt.sh"
ME=$(id -u)
T=$(mktemp -d /tmp/oab-moveaside.XXXXXX)
FAIL=0

cleanup() {
  case "$T" in /tmp/oab-moveaside.*) ;; *) echo "cleanup: refusing to remove '$T'" >&2; return ;; esac
  chmod -R u+rwX "$T" 2>/dev/null
  sudo -n /bin/rm -rf "$T" 2>/dev/null || rm -rf "$T"
  if [ -e "$T" ]; then echo "cleanup: $T still exists" >&2; fi
}
trap cleanup EXIT

ok() { echo "ok: $*"; }
fail() { echo "FAIL: $*" >&2; FAIL=1; }

if ! sudo -n true 2>/dev/null; then
  echo "FAIL: sudo -n is unavailable, so the root-owned fixtures cannot be created; no case was run" >&2
  exit 1
fi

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

owner() { /usr/bin/stat -f %u "$1"; }

# root_fixture DEST [MODE]: a root:wheel file with fixed bytes (the content of $T/root-fixture.src). MODE defaults to 600.
printf 'root-owned fixture\n' >"$T/root-fixture.src"
root_fixture() { sudo -n /usr/bin/install -o root -g wheel -m "${2:-600}" "$T/root-fixture.src" "$1"; }

# aside_with_ino DIR NAME INO: prints the moved-aside entry for NAME in DIR whose inode is INO.
aside_with_ino() {
  for f in "$1"/."$2".moved-aside.*; do
    if [ -e "$f" ] || [ -L "$f" ]; then
      if [ "$(/usr/bin/stat -f %i "$f")" = "$3" ]; then echo "$f"; return 0; fi
    fi
  done
  return 1
}

# A minimal bundle the installer accepts with ALLOW_UNSIGNED=1.
APP="$T/src/oab-computer.app"
mkdir -p "$APP/Contents/MacOS"
printf '#!/bin/sh\necho 0.0.0\n' >"$APP/Contents/MacOS/oab-computer"
chmod 755 "$APP/Contents/MacOS/oab-computer"
/usr/bin/plutil -create xml1 "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string dev.openab.computer' "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleShortVersionString string 0.0.0' "$APP/Contents/Info.plist"

# new_home NAME: a fake HOME under $T with the directories a login home has.
new_home() {
  mkdir -p "$T/$1/.local" "$T/$1/.config" "$T/$1/Library/LaunchAgents" "$T/$1/Library/Logs"
  echo "$T/$1"
}

# run_installer HOME LOG: runs the real installer in HOME with no launchctl, Tailscale or signing.
run_installer() {
  ALLOW_UNSIGNED=1 INSTALL_HOME="$1" SKIP_LAUNCH=1 SKIP_TAILSCALE=1 \
    /bin/bash "$INSTALLER" "$APP" --allow-login test@example.invalid >"$2" 2>&1
}

PL=dev.openab.computer.plist

# ---------------------------------------------------------------- case 1: hard link at the plist path
echo "case 1: hard link at the LaunchAgents plist to a root-owned fixture"
H=$(new_home h1)
FIX=$T/fix1
root_fixture "$FIX" || { fail "case 1: cannot create the root-owned fixture"; FIX=""; }
if [ -n "$FIX" ]; then
  PLIST="$H/Library/LaunchAgents/$PL"
  ln "$FIX" "$PLIST" || fail "case 1: could not plant the hard link"
  INO=$(/usr/bin/stat -f %i "$PLIST")
  run_installer "$H" "$T/h1.log"; RC=$?
  [ "$RC" = 0 ] && ok "case 1: installer exit 0" || { cat "$T/h1.log" >&2; fail "case 1: installer exit $RC"; }
  [ "$(owner "$FIX")" = 0 ] && ok "case 1: fixture still root-owned" || fail "case 1: fixture owner is now $(owner "$FIX")"
  sudo -n /usr/bin/cmp -s "$T/root-fixture.src" "$FIX" && ok "case 1: fixture bytes unchanged" || fail "case 1: fixture bytes changed"
  if A=$(aside_with_ino "$H/Library/LaunchAgents" "$PL" "$INO"); then
    ok "case 1: the link was moved aside to $(basename "$A")"
    [ "$(owner "$A")" = 0 ] && ok "case 1: the moved-aside link is still root-owned" || fail "case 1: moved-aside link owner is $(owner "$A")"
  else
    fail "case 1: the link was not moved aside"
  fi
  grep -qF "moved aside $PLIST" "$T/h1.log" && ok "case 1: one line names the moved entry" || fail "case 1: no 'moved aside' line for the plist"
  [ "$(/usr/bin/stat -f %i "$PLIST")" != "$INO" ] && ok "case 1: the installed plist is a new file" || fail "case 1: the planted link is still the plist"
fi

# ---------------------------------------------------------------- case 1b: root-owned token, refused whatever its mode
# The token file is root-owned inside a user-owned config directory. The installer must refuse it before anything
# is written or stopped, with the same outcome for every mode (the check is by owner, not by chmod's result).
for MODE in 600 644 000; do
  echo "case 1b ($MODE): hard link inside the config directory (the token path) to a root-owned fixture"
  H=$(new_home "h1b-$MODE")
  mkdir -p "$H/.config/oab-computer"
  FIX=$T/fix1b-$MODE
  if root_fixture "$FIX" "$MODE"; then
    M0=$(sudo -n /usr/bin/stat -f %Lp "$FIX")
    ln "$FIX" "$H/.config/oab-computer/token" || fail "case 1b ($MODE): could not plant the hard link"
    run_installer "$H" "$T/h1b-$MODE.log"; RC=$?
    [ "$RC" = 73 ] && ok "case 1b ($MODE): installer refused with exit 73" || { cat "$T/h1b-$MODE.log" >&2; fail "case 1b ($MODE): installer exit $RC, want 73"; }
    grep -qF "$H/.config/oab-computer/token" "$T/h1b-$MODE.log" && ok "case 1b ($MODE): the refusal names the token path" || fail "case 1b ($MODE): no refusal message naming the token"
    [ ! -e "$H/Library/LaunchAgents/$PL" ] && ok "case 1b ($MODE): no plist was written" || fail "case 1b ($MODE): a plist was written"
    [ ! -e "$H/.local/oab-computer/oab-computer.app" ] && ok "case 1b ($MODE): no app was installed" || fail "case 1b ($MODE): an app was installed"
    [ "$(owner "$FIX")" = 0 ] && ok "case 1b ($MODE): fixture still root-owned" || fail "case 1b ($MODE): fixture owner is now $(owner "$FIX")"
    [ "$(sudo -n /usr/bin/stat -f %Lp "$FIX")" = "$M0" ] && ok "case 1b ($MODE): fixture mode unchanged" || fail "case 1b ($MODE): fixture mode changed"
    sudo -n /usr/bin/cmp -s "$T/root-fixture.src" "$FIX" && ok "case 1b ($MODE): fixture bytes unchanged" || fail "case 1b ($MODE): fixture bytes changed"
  else
    fail "case 1b ($MODE): cannot create the root-owned fixture"
  fi
done

# ---------------------------------------------------------------- case 1c: root-owned plist AND root-owned token
# The token check runs before the rename loop, so the refusal leaves the root-owned plist where it was and the
# refusal text ("no app was written", nothing stopped) matches what happened: nothing was moved aside.
echo "case 1c: root-owned plist and root-owned token: refused before the plist is moved aside"
H=$(new_home h1c)
mkdir -p "$H/.config/oab-computer"
FIXP=$T/fix1c-plist
FIXT=$T/fix1c-token
if root_fixture "$FIXP" && root_fixture "$FIXT"; then
  ln "$FIXP" "$H/Library/LaunchAgents/$PL" || fail "case 1c: could not plant the plist hard link"
  ln "$FIXT" "$H/.config/oab-computer/token" || fail "case 1c: could not plant the token hard link"
  run_installer "$H" "$T/h1c.log"; RC=$?
  [ "$RC" = 73 ] && ok "case 1c: installer refused with exit 73" || { cat "$T/h1c.log" >&2; fail "case 1c: installer exit $RC, want 73"; }
  [ -e "$H/Library/LaunchAgents/$PL" ] && [ "$(owner "$H/Library/LaunchAgents/$PL")" = 0 ] && ok "case 1c: the root-owned plist is still in place" || fail "case 1c: the plist is not in place"
  ls "$H"/Library/LaunchAgents/.*.moved-aside.* >/dev/null 2>&1 && fail "case 1c: the plist was moved aside" || ok "case 1c: nothing was moved aside"
  grep -qF "moved aside" "$T/h1c.log" && fail "case 1c: the output reports a move although the run refused" || ok "case 1c: the output reports no move"
  grep -qF "no app was written" "$T/h1c.log" && ok "case 1c: the refusal text says nothing was written" || fail "case 1c: no refusal text"
  [ ! -e "$H/.local/oab-computer/oab-computer.app" ] && ok "case 1c: no app was installed" || fail "case 1c: an app was installed"
else
  fail "case 1c: cannot create the root-owned fixtures"
fi

# ---------------------------------------------------------------- case 5: root-owned app bundle inside a user-owned directory
# The reviewer's case: ~/.local/oab-computer is user-owned, oab-computer.app inside it is a root-owned directory.
# The rename works; the later rm of the backup cannot empty a root-owned directory (case 5b covers a deeper one).
echo "case 5: root-owned oab-computer.app inside a user-owned ~/.local/oab-computer"
H=$(new_home h5)
mkdir -p "$H/.local/oab-computer"
APPDIR="$H/.local/oab-computer/oab-computer.app"
if sudo -n /bin/mkdir -m 755 "$APPDIR" && root_fixture "$APPDIR/marker"; then
  INO=$(/usr/bin/stat -f %i "$APPDIR")
  run_installer "$H" "$T/h5.log"; RC=$?
  if [ "$CAN_RENAME_ROOT_DIR" = 1 ]; then
    [ "$RC" = 0 ] && ok "case 5: installer exit 0" || { cat "$T/h5.log" >&2; fail "case 5: installer exit $RC"; }
    [ -x "$APPDIR/Contents/MacOS/oab-computer" ] && ok "case 5: the new app was installed" || fail "case 5: the new app was not installed"
    [ ! -e "$APPDIR/marker" ] && ok "case 5: the new app has no leftover file" || fail "case 5: the leftover is still visible"
    if A=$(aside_with_ino "$H/.local/oab-computer" "oab-computer.app" "$INO"); then
      ok "case 5: the root-owned bundle was moved aside to $(basename "$A")"
      [ "$(owner "$A")" = 0 ] && ok "case 5: the moved-aside bundle is still root-owned" || fail "case 5: moved-aside owner is $(owner "$A")"
    else
      fail "case 5: the root-owned bundle was not moved aside"
    fi
    grep -qF "moved aside $APPDIR" "$T/h5.log" && ok "case 5: one line names the moved bundle" || fail "case 5: no 'moved aside' line for the bundle"
  else
    [ "$RC" = 73 ] && ok "case 5: installer failed closed with exit 73 on EACCES" || { cat "$T/h5.log" >&2; fail "case 5: installer exit $RC, want 73"; }
    grep -qF "cannot move $APPDIR aside" "$T/h5.log" && ok "case 5: error names the unmovable bundle" || fail "case 5: error does not name $APPDIR"
    [ -d "$APPDIR" ] && [ "$(/usr/bin/stat -f %i "$APPDIR")" = "$INO" ] && [ "$(owner "$APPDIR")" = 0 ] && ok "case 5: root-owned bundle left untouched in place" || fail "case 5: root-owned bundle was altered"
    [ -e "$APPDIR/marker" ] && [ "$(owner "$APPDIR/marker")" = 0 ] && ok "case 5: nested marker left untouched" || fail "case 5: nested marker altered"
    if ls "$H/.local/oab-computer"/.oab-computer.app.moved-aside.* >/dev/null 2>&1; then
      fail "case 5: unexpected moved-aside entry"
    else
      ok "case 5: nothing moved aside"
    fi
    [ ! -e "$H/Library/LaunchAgents/$PL" ] && ok "case 5: no plist was written" || fail "case 5: a plist was written"
    [ ! -e "$APPDIR/Contents/MacOS/oab-computer" ] && ok "case 5: no new app was written" || fail "case 5: a new app was written"
  fi
else
  fail "case 5: cannot create the root-owned bundle fixture"
fi

# ---------------------------------------------------------------- case 5b: user-owned bundle with a root-owned directory inside
echo "case 5b: user-owned oab-computer.app containing a root-owned Contents directory"
H=$(new_home h5b)
mkdir -p "$H/.local/oab-computer/oab-computer.app"
APPDIR="$H/.local/oab-computer/oab-computer.app"
if sudo -n /bin/mkdir -m 755 "$APPDIR/Contents" && root_fixture "$APPDIR/Contents/marker"; then
  INO=$(/usr/bin/stat -f %i "$APPDIR")
  run_installer "$H" "$T/h5b.log"; RC=$?
  [ "$RC" = 0 ] && ok "case 5b: installer exit 0" || { cat "$T/h5b.log" >&2; fail "case 5b: installer exit $RC"; }
  [ -x "$APPDIR/Contents/MacOS/oab-computer" ] && ok "case 5b: the new app was installed" || fail "case 5b: the new app was not installed"
  if A=$(aside_with_ino "$H/.local/oab-computer" "oab-computer.app" "$INO"); then
    ok "case 5b: the bundle with the root-owned directory was moved aside"
    [ "$(owner "$A/Contents")" = 0 ] && ok "case 5b: its root-owned Contents is still root-owned" || fail "case 5b: moved-aside Contents owner is $(owner "$A/Contents")"
  else
    fail "case 5b: the bundle with the root-owned directory was not moved aside"
  fi
else
  fail "case 5b: cannot create the nested root-owned fixture"
fi

# ---------------------------------------------------------------- case 2: symlink at the plist path
echo "case 2: symlink at the LaunchAgents plist to a root-owned fixture"
H=$(new_home h2)
FIX=$T/fix2
root_fixture "$FIX" || { fail "case 2: cannot create the root-owned fixture"; FIX=""; }
if [ -n "$FIX" ]; then
  PLIST="$H/Library/LaunchAgents/$PL"
  ln -s "$FIX" "$PLIST" || fail "case 2: could not plant the symlink"
  INO=$(/usr/bin/stat -f %i "$PLIST")
  run_installer "$H" "$T/h2.log"; RC=$?
  [ "$RC" = 0 ] && ok "case 2: installer exit 0" || { cat "$T/h2.log" >&2; fail "case 2: installer exit $RC"; }
  [ "$(owner "$FIX")" = 0 ] && ok "case 2: fixture still root-owned" || fail "case 2: fixture owner is now $(owner "$FIX")"
  sudo -n /usr/bin/cmp -s "$T/root-fixture.src" "$FIX" && ok "case 2: fixture bytes unchanged" || fail "case 2: fixture bytes changed"
  if A=$(aside_with_ino "$H/Library/LaunchAgents" "$PL" "$INO") && [ -L "$A" ] && [ "$(readlink "$A")" = "$FIX" ]; then
    ok "case 2: the symlink was moved aside, still pointing at the fixture"
  else
    fail "case 2: the symlink was not moved aside"
  fi
fi

# ---------------------------------------------------------------- case 3: root-owned leftover directory (v0.6.0)
echo "case 3: root-owned leftover directory at the app directory (v0.6.0 style)"
H=$(new_home h3)
LEFT="$H/.local/oab-computer"
if sudo -n /bin/mkdir -m 755 "$LEFT" && sudo -n /bin/mkdir -m 755 "$LEFT/oab-computer.app" \
   && root_fixture "$LEFT/oab-computer.app/marker"; then
  INO=$(/usr/bin/stat -f %i "$LEFT")
  run_installer "$H" "$T/h3.log"; RC=$?
  if [ "$CAN_RENAME_ROOT_DIR" = 1 ]; then
    [ "$RC" = 0 ] && ok "case 3: installer exit 0" || { cat "$T/h3.log" >&2; fail "case 3: installer exit $RC"; }
    if D=$(aside_with_ino "$H/.local" "oab-computer" "$INO"); then
      ok "case 3: the leftover directory was moved aside to $(basename "$D")"
      [ "$(owner "$D")" = 0 ] && ok "case 3: the moved-aside directory is still root-owned" || fail "case 3: moved-aside owner is $(owner "$D")"
      [ "$(owner "$D/oab-computer.app/marker")" = 0 ] && ok "case 3: its contents are still root-owned" || fail "case 3: moved-aside contents changed owner"
    else
      fail "case 3: the leftover directory was not moved aside"
    fi
    [ "$(owner "$LEFT")" = "$ME" ] && [ -d "$LEFT" ] && ok "case 3: a new user-owned app directory exists" || fail "case 3: app directory is not a new user-owned directory"
    [ -x "$LEFT/oab-computer.app/Contents/MacOS/oab-computer" ] && ok "case 3: the app was installed" || fail "case 3: the app was not installed"
    [ ! -e "$LEFT/oab-computer.app/marker" ] && ok "case 3: the new app directory has no leftover file" || fail "case 3: the leftover file is still visible"
    grep -qF "moved aside $LEFT" "$T/h3.log" && ok "case 3: one line names the moved directory" || fail "case 3: no 'moved aside' line for the directory"
  else
    [ "$RC" = 73 ] && ok "case 3: installer failed closed with exit 73 on EACCES" || { cat "$T/h3.log" >&2; fail "case 3: installer exit $RC, want 73"; }
    grep -qF "cannot move $LEFT aside" "$T/h3.log" && ok "case 3: error names the unmovable directory" || fail "case 3: error does not name $LEFT"
    [ -d "$LEFT" ] && [ "$(/usr/bin/stat -f %i "$LEFT")" = "$INO" ] && [ "$(owner "$LEFT")" = 0 ] && ok "case 3: root-owned app dir left untouched in place" || fail "case 3: root-owned app dir was altered"
    [ -e "$LEFT/oab-computer.app/marker" ] && [ "$(owner "$LEFT/oab-computer.app/marker")" = 0 ] && ok "case 3: nested marker left untouched" || fail "case 3: nested marker altered"
    if ls "$H/.local"/.oab-computer.moved-aside.* >/dev/null 2>&1; then
      fail "case 3: unexpected moved-aside entry"
    else
      ok "case 3: nothing moved aside"
    fi
    [ ! -e "$H/Library/LaunchAgents/$PL" ] && ok "case 3: no plist was written" || fail "case 3: a plist was written"
    [ ! -e "$LEFT/oab-computer.app/Contents/MacOS/oab-computer" ] && ok "case 3: no new app was written" || fail "case 3: a new app was written"
  fi
else
  fail "case 3: cannot create the root-owned leftover fixture"
fi

# ---------------------------------------------------------------- case 4: a refused rename fails closed
echo "case 4: root-owned plist in a directory the user cannot write (rename must be refused)"
H=$(new_home h4)
FIX=$T/fix4
root_fixture "$FIX" || { fail "case 4: cannot create the root-owned fixture"; FIX=""; }
if [ -n "$FIX" ]; then
  PLIST="$H/Library/LaunchAgents/$PL"
  ln "$FIX" "$PLIST" || fail "case 4: could not plant the hard link"
  chmod 555 "$H/Library/LaunchAgents"
  run_installer "$H" "$T/h4.log"; RC=$?
  chmod 755 "$H/Library/LaunchAgents"
  [ "$RC" != 0 ] && ok "case 4: installer exit $RC (non-zero)" || fail "case 4: installer succeeded although the rename was refused"
  grep -qF "$PLIST" "$T/h4.log" && ok "case 4: the error names the path" || { cat "$T/h4.log" >&2; fail "case 4: the error does not name $PLIST"; }
  [ ! -e "$H/.local/oab-computer" ] && ok "case 4: nothing was created before the refusal" || fail "case 4: the app directory was created anyway"
  [ "$(owner "$FIX")" = 0 ] && sudo -n /usr/bin/cmp -s "$T/root-fixture.src" "$FIX" && ok "case 4: fixture unchanged" || fail "case 4: fixture changed"
fi

# ---------------------------------------------------------------- case 6: user-owned symlinked config dir -> user-owned target dir
echo "case 6: user-owned symlinked ~/.config/oab-computer pointing to user-owned target keeps settings"
H=$(new_home h6)
TARGET_CFG="$T/user-cfg-real"
mkdir -p "$TARGET_CFG"
chmod 700 "$TARGET_CFG"
printf 'keep-me-token\n' >"$TARGET_CFG/token"
printf 'https://sb.example.invalid\n' >"$TARGET_CFG/switchboard.url"
printf 'sb-secret-val\n' >"$TARGET_CFG/switchboard.secret"
printf '7d\n' >"$TARGET_CFG/max-lease"
chmod 600 "$TARGET_CFG/token" "$TARGET_CFG/switchboard.url" "$TARGET_CFG/switchboard.secret" "$TARGET_CFG/max-lease"
CFG_LINK="$H/.config/oab-computer"
ln -s "$TARGET_CFG" "$CFG_LINK" || fail "case 6: could not create config symlink"
INO=$(/usr/bin/stat -f %i "$CFG_LINK")
run_installer "$H" "$T/h6.log"; RC=$?
[ "$RC" = 0 ] && ok "case 6: installer exit 0" || { cat "$T/h6.log" >&2; fail "case 6: installer exit $RC"; }
[ -L "$CFG_LINK" ] && [ "$(readlink "$CFG_LINK")" = "$TARGET_CFG" ] && ok "case 6: config symlink stayed untouched" || fail "case 6: config symlink was replaced"
[ "$(/usr/bin/stat -f %i "$CFG_LINK")" = "$INO" ] && ok "case 6: config symlink inode unchanged" || fail "case 6: config symlink inode changed"
ls "$H/.config"/.oab-computer.moved-aside.* >/dev/null 2>&1 && fail "case 6: config symlink was moved aside" || ok "case 6: nothing moved aside"
[ "$(cat "$CFG_LINK/token")" = "keep-me-token" ] && ok "case 6: original token preserved" || fail "case 6: token changed"
PLIST6="$H/Library/LaunchAgents/$PL"
ARGS6=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST6" 2>/dev/null || true)
echo "$ARGS6" | grep -A1 -x ' *--token-file' | grep -qx " *$CFG_LINK/token" && ok "case 6: plist points --token-file at config path" || fail "case 6: plist missing --token-file"
echo "$ARGS6" | grep -A1 -x ' *--switchboard' | grep -qx ' *https://sb.example.invalid' && ok "case 6: plist keeps --switchboard" || fail "case 6: plist lost --switchboard"
echo "$ARGS6" | grep -A1 -x ' *--switchboard-secret-file' | grep -qx " *$CFG_LINK/switchboard.secret" && ok "case 6: plist keeps --switchboard-secret-file" || fail "case 6: plist lost --switchboard-secret-file"
echo "$ARGS6" | grep -A1 -x ' *--max-lease' | grep -qx ' *7d' && ok "case 6: plist keeps --max-lease 7d" || fail "case 6: plist lost --max-lease"

# ---------------------------------------------------------------- case 7: symlinked token inside user-owned symlinked config dir -> exit 73
echo "case 7: token file is a symlink inside a user-owned symlinked config dir (must still exit 73)"
H=$(new_home h7)
TARGET_CFG7="$T/user-cfg-symtok"
mkdir -p "$TARGET_CFG7"
printf 'real-tok\n' >"$T/symtok-target"
ln -s "$T/symtok-target" "$TARGET_CFG7/token" || fail "case 7: could not plant token symlink"
ln -s "$TARGET_CFG7" "$H/.config/oab-computer" || fail "case 7: could not plant config symlink"
run_installer "$H" "$T/h7.log"; RC=$?
[ "$RC" = 73 ] && ok "case 7: refused symlink token inside symlinked config dir (exit 73)" || { cat "$T/h7.log" >&2; fail "case 7: installer exit $RC, want 73"; }
[ ! -e "$H/.local/oab-computer/oab-computer.app" ] && ok "case 7: no app written on exit 73" || fail "case 7: app was written"

# ---------------------------------------------------------------- case 7b: root-owned token inside user-owned symlinked config dir -> exit 73
echo "case 7b: root-owned token inside a user-owned symlinked config dir (must still exit 73)"
H=$(new_home h7b)
TARGET_CFG7B="$T/user-cfg-roottok"
mkdir -p "$TARGET_CFG7B"
if root_fixture "$TARGET_CFG7B/token"; then
  ln -s "$TARGET_CFG7B" "$H/.config/oab-computer" || fail "case 7b: could not plant config symlink"
  run_installer "$H" "$T/h7b.log"; RC=$?
  [ "$RC" = 73 ] && ok "case 7b: refused root-owned token inside symlinked config dir (exit 73)" || { cat "$T/h7b.log" >&2; fail "case 7b: installer exit $RC, want 73"; }
  [ ! -e "$H/.local/oab-computer/oab-computer.app" ] && ok "case 7b: no app written on exit 73" || fail "case 7b: app was written"
else
  fail "case 7b: cannot create root-owned token fixture"
fi

# ---------------------------------------------------------------- case 8: foreign-owned symlink at config dir -> moved aside even if target is user-owned
echo "case 8: root-owned symlink at config dir pointing to user-owned target (must move aside)"
H=$(new_home h8)
TARGET_CFG8="$T/user-cfg-8"
mkdir -p "$TARGET_CFG8"
if sudo -n /bin/ln -s "$TARGET_CFG8" "$H/.config/oab-computer"; then
  INO=$(sudo -n /usr/bin/stat -f %i "$H/.config/oab-computer")
  run_installer "$H" "$T/h8.log"; RC=$?
  [ "$RC" = 0 ] && ok "case 8: installer exit 0" || { cat "$T/h8.log" >&2; fail "case 8: installer exit $RC"; }
  if D=$(aside_with_ino "$H/.config" "oab-computer" "$INO"); then
    ok "case 8: foreign symlink moved aside to $(basename "$D")"
    [ "$(owner "$D")" = 0 ] && ok "case 8: moved-aside symlink still root-owned" || fail "case 8: moved-aside symlink owner changed"
  else
    fail "case 8: foreign symlink was not moved aside"
  fi
  [ ! -L "$H/.config/oab-computer" ] && [ -d "$H/.config/oab-computer" ] && ok "case 8: fresh real config dir created" || fail "case 8: config dir not replaced with real dir"
else
  fail "case 8: cannot create root-owned symlink"
fi

# ---------------------------------------------------------------- case 9: user-owned symlinked config dir -> root-owned target dir -> moved aside
echo "case 9: user-owned symlinked config dir pointing to root-owned target (must move aside)"
H=$(new_home h9)
TARGET_ROOT9="$T/root-cfg-9"
if sudo -n /bin/mkdir -m 755 "$TARGET_ROOT9" && root_fixture "$TARGET_ROOT9/token" 644; then
  ln -s "$TARGET_ROOT9" "$H/.config/oab-computer" || fail "case 9: could not create symlink"
  INO=$(/usr/bin/stat -f %i "$H/.config/oab-computer")
  run_installer "$H" "$T/h9.log"; RC=$?
  [ "$RC" = 0 ] && ok "case 9: installer exit 0" || { cat "$T/h9.log" >&2; fail "case 9: installer exit $RC"; }
  if D=$(aside_with_ino "$H/.config" "oab-computer" "$INO") && [ -L "$D" ]; then
    ok "case 9: user symlink to root target moved aside"
  else
    fail "case 9: user symlink to root target was not moved aside"
  fi
  [ ! -L "$H/.config/oab-computer" ] && [ -d "$H/.config/oab-computer" ] && ok "case 9: fresh real config dir created" || fail "case 9: fresh real config dir missing"
else
  fail "case 9: cannot create root target dir"
fi

# ---------------------------------------------------------------- case 9b: user-owned dangling symlink at config dir -> moved aside
echo "case 9b: user-owned dangling symlink at config dir (must move aside)"
H=$(new_home h9b)
ln -s "$T/does-not-exist-9b" "$H/.config/oab-computer" || fail "case 9b: could not plant dangling symlink"
INO=$(/usr/bin/stat -f %i "$H/.config/oab-computer")
run_installer "$H" "$T/h9b.log"; RC=$?
[ "$RC" = 0 ] && ok "case 9b: installer exit 0" || { cat "$T/h9b.log" >&2; fail "case 9b: installer exit $RC"; }
if D=$(aside_with_ino "$H/.config" "oab-computer" "$INO") && [ -L "$D" ]; then
  ok "case 9b: dangling config symlink moved aside"
else
  fail "case 9b: dangling config symlink was not moved aside"
fi

# ---------------------------------------------------------------- case 10: root-owned SUPPORT_DIR moved aside; safe user symlink kept
echo "case 10: root-owned Application Support dir moved aside"
H=$(new_home h10)
mkdir -p "$H/Library/Application Support"
SUP10="$H/Library/Application Support/oab-computer"
if sudo -n /bin/mkdir -m 755 "$SUP10" && root_fixture "$SUP10/audit.jsonl" 644; then
  INO=$(/usr/bin/stat -f %i "$SUP10")
  run_installer "$H" "$T/h10.log"; RC=$?
  if [ "$CAN_RENAME_ROOT_DIR" = 1 ]; then
    [ "$RC" = 0 ] && ok "case 10: installer exit 0" || { cat "$T/h10.log" >&2; fail "case 10: installer exit $RC"; }
    if D=$(aside_with_ino "$H/Library/Application Support" "oab-computer" "$INO"); then
      ok "case 10: root-owned Application Support dir moved aside to $(basename "$D")"
      [ "$(owner "$D")" = 0 ] && ok "case 10: moved-aside Application Support dir still root-owned" || fail "case 10: moved-aside owner changed"
    else
      fail "case 10: root-owned Application Support dir not moved aside"
    fi
  else
    [ "$RC" = 73 ] && ok "case 10: installer failed closed with exit 73 on EACCES" || { cat "$T/h10.log" >&2; fail "case 10: installer exit $RC, want 73"; }
    grep -qF "cannot move $SUP10 aside" "$T/h10.log" && ok "case 10: error names the unmovable Application Support dir" || fail "case 10: error does not name $SUP10"
    [ -d "$SUP10" ] && [ "$(/usr/bin/stat -f %i "$SUP10")" = "$INO" ] && [ "$(owner "$SUP10")" = 0 ] && ok "case 10: root-owned Application Support dir left untouched" || fail "case 10: root-owned Application Support dir was altered"
    [ -e "$SUP10/audit.jsonl" ] && [ "$(owner "$SUP10/audit.jsonl")" = 0 ] && ok "case 10: audit.jsonl left untouched" || fail "case 10: audit.jsonl altered"
    if ls "$H/Library/Application Support"/.oab-computer.moved-aside.* >/dev/null 2>&1; then
      fail "case 10: unexpected moved-aside entry"
    else
      ok "case 10: nothing moved aside"
    fi
    [ ! -e "$H/Library/LaunchAgents/$PL" ] && ok "case 10: no plist was written" || fail "case 10: a plist was written"
    [ ! -e "$H/.local/oab-computer/oab-computer.app" ] && ok "case 10: no new app was written" || fail "case 10: a new app was written"
  fi
else
  fail "case 10: cannot create root-owned Application Support dir"
fi

# ---------------------------------------------------------------- case 10b: user-owned symlinked SUPPORT_DIR -> user-owned target stays intact
echo "case 10b: user-owned symlinked Application Support dir pointing to user-owned target stays untouched"
H=$(new_home h10b)
mkdir -p "$H/Library/Application Support" "$T/user-sup-10b"
chmod 700 "$T/user-sup-10b"
ln -s "$T/user-sup-10b" "$H/Library/Application Support/oab-computer" || fail "case 10b: could not create symlink"
INO=$(/usr/bin/stat -f %i "$H/Library/Application Support/oab-computer")
run_installer "$H" "$T/h10b.log"; RC=$?
[ "$RC" = 0 ] && ok "case 10b: installer exit 0" || { cat "$T/h10b.log" >&2; fail "case 10b: installer exit $RC"; }
[ -L "$H/Library/Application Support/oab-computer" ] && [ "$(/usr/bin/stat -f %i "$H/Library/Application Support/oab-computer")" = "$INO" ] && ok "case 10b: symlinked Application Support dir stayed untouched" || fail "case 10b: symlinked Application Support dir was moved or replaced"
ls "$H/Library/Application Support"/.oab-computer.moved-aside.* >/dev/null 2>&1 && fail "case 10b: symlinked Application Support dir moved aside" || ok "case 10b: nothing moved aside"

# ---------------------------------------------------------------- case 11: user symlinked $APP whose target contains a root-owned entry -> moved aside via find -H
echo "case 11: user symlinked oab-computer.app with nested root-owned file (must move aside)"
H=$(new_home h11)
mkdir -p "$H/.local/oab-computer" "$T/sym-app-11/Contents"
if root_fixture "$T/sym-app-11/Contents/marker"; then
  ln -s "$T/sym-app-11" "$H/.local/oab-computer/oab-computer.app" || fail "case 11: could not symlink app"
  INO=$(/usr/bin/stat -f %i "$H/.local/oab-computer/oab-computer.app")
  run_installer "$H" "$T/h11.log"; RC=$?
  [ "$RC" = 0 ] && ok "case 11: installer exit 0" || { cat "$T/h11.log" >&2; fail "case 11: installer exit $RC"; }
  if D=$(aside_with_ino "$H/.local/oab-computer" "oab-computer.app" "$INO") && [ -L "$D" ]; then
    ok "case 11: symlinked bundle with nested root-owned file moved aside"
  else
    fail "case 11: symlinked bundle with nested root-owned file was not moved aside"
  fi
  [ -x "$H/.local/oab-computer/oab-computer.app/Contents/MacOS/oab-computer" ] && ok "case 11: new app installed" || fail "case 11: new app missing"
else
  fail "case 11: cannot create nested root-owned fixture"
fi

if [ "$FAIL" = 0 ]; then
  echo "move-aside: all cases passed"
else
  echo "move-aside: FAILED" >&2
fi
exit "$FAIL"
