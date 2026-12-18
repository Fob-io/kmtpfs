#!/bin/bash
# kmtpfs test kit: install the pkg like a user would, then test the Kindle and collect every log in one zip.
# Run in Terminal from this folder:   bash run-test.sh
# It asks you to do 4 things by hand: open the installer, plug in the Kindle, (maybe) unlock it, unplug/replug.
# Result: kmtpfs-report-<date>.zip on the Desktop. Send that file back.
set -u
KIT="$(cd "$(dirname "$0")" && pwd)"
PKG=$(ls "$KIT"/Kindle-Mount-*.pkg 2>/dev/null | head -1)
STAMP=$(date +%Y%m%d-%H%M%S)
R="$HOME/Desktop/kmtpfs-report-$STAMP"
MNT="$HOME/Kindle"
APP="/Library/Application Support/kmtpfs"
mkdir -p "$R"
LOG="$R/00-steps.txt"
T0=$(date '+%Y-%m-%d %H:%M:%S')

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; echo "[$(date +%T)] == $*" >>"$LOG"; }
note() { echo "   $*"; echo "[$(date +%T)]    $*" >>"$LOG"; }
pass() { echo "   PASS $*"; echo "[$(date +%T)] PASS $*" >>"$LOG"; }
fail() { echo "   FAIL $*"; echo "[$(date +%T)] FAIL $*" >>"$LOG"; }
ask()  { printf '\n\033[1;33m>> %s\033[0m\n   Press Enter when done... ' "$*"; read -r _; echo "[$(date +%T)] asked: $*" >>"$LOG"; }
run()  { local f="$R/$1"; shift; { echo "\$ $*"; "$@"; } >"$f" 2>&1; }
onbus() { ioreg -p IOUSB -l -w0 | grep -c '"idProduct" = 39297'; }
mounted() { mount | grep -F " on $MNT (" >/dev/null; }
wait_for() {   # seconds, test command...
  local s=$1; shift
  for _ in $(seq 1 "$s"); do "$@" && return 0; sleep 1; done; return 1
}
finish() {
  say "Collecting logs"
  run 90-kmtpfs.log cat "$HOME/Library/Logs/kmtpfs.log"
  run 91-fuse-t.log sh -c 'cat "$HOME"/Library/Logs/fuse-t/*.log 2>/dev/null | tail -500'
  run 92-install.log sh -c "grep -E '^[0-9]{4}-' /var/log/install.log 2>/dev/null | awk -v t='$T0' 'substr(\$0,1,19) >= t' | grep -vE 'opendirectoryd|mobileassetd|storagekitd'"
  run 92b-install-kmtpfs.log sh -c "grep -iE 'kmtpfs|Kindle Mount|fuse-t|preinstall|postinstall' /var/log/install.log | tail -300"
  run 93-mount.txt mount
  run 94-launchctl.txt launchctl print "gui/$(id -u)/com.kmtpfs.mount"
  run 95-usb.txt sh -c "ioreg -p IOUSB -l -w0 | grep -E '\"USB Product Name\"|\"idVendor\"|\"idProduct\"|\"bcdDevice\"|^[ |]*\\+-o'"
  run 96-processes.txt sh -c 'ps axo pid,user,comm | grep -iE "kmtpfs|kindle-mount|go-nfsv4|Android File|OpenMTP|icdd|Photos" | grep -v grep'
  run 97-system-logs.txt log show --last 30m --style compact --predicate 'process CONTAINS "kmtpfs" OR process CONTAINS "go-nfsv4" OR process == "installer" OR (process == "launchd" AND eventMessage CONTAINS "kmtpfs")'
  cp "$0" "$R/run-test.sh.copy" 2>/dev/null
  (cd "$(dirname "$R")" && zip -qr "$(basename "$R").zip" "$(basename "$R")")
  say "Done. Send this file back:  $R.zip"
  grep -E "^\[.*\] (PASS|FAIL)" "$LOG" | sed 's/^\[[^]]*\] /   /'
}
trap finish EXIT

say "1/8 System before install"
run 01-system.txt sh -c 'sw_vers; uname -m; sysctl -n machdep.cpu.brand_string; echo; id; echo; csrutil status; spctl --status'
run 02-before.txt sh -c 'ls -la /usr/local/lib/libfuse-t* 2>&1; ls -la "/Library/Application Support/fuse-t" "/Library/Application Support/kmtpfs" 2>&1; pkgutil --pkgs | grep -iE "fuse|kmtpfs"; ls -la /Library/LaunchAgents/com.kmtpfs.mount.plist ~/Library/LaunchAgents/com.kmtpfs.mount.plist 2>&1'
note "macOS $(sw_vers -productVersion) on $(uname -m)"
[ -e /usr/local/lib/libfuse-t.dylib ] && note "FUSE-T already installed (the bundled one will be skipped)" || note "FUSE-T not installed (the pkg should install it)"
[ -n "$PKG" ] || { fail "no Kindle-Mount-*.pkg next to this script"; exit 1; }
run 03-pkg.txt sh -c "shasum -a 256 '$PKG'; pkgutil --check-signature '$PKG'; xattr -l '$PKG'"
if [ "$(onbus)" -ge 1 ]; then ask "Unplug the Kindle for now (we plug it in after the install)."; fi

say "2/8 Install, like a user"
note "The installer opens now. Go through it as a normal user would."
note "If macOS blocks it: System Settings > Privacy & Security > Open Anyway. Note anything that looked odd."
open "$PKG"
ask "Finish the installer (or cancel it if it failed), then come back here."
printf '   Did the installer say it succeeded? [y/n] '; read -r ok; echo "[$(date +%T)] user says install ok: $ok" >>"$LOG"
printf '   Anything odd (warnings, extra prompts)? Type it, or just Enter: '; read -r odd; echo "[$(date +%T)] user notes: $odd" >>"$LOG"

say "3/8 Check the install"
run 10-after.txt sh -c 'ls -laR "/Library/Application Support/kmtpfs"; ls -la /usr/local/lib/libfuse-t* "/Library/Application Support/fuse-t"; pkgutil --pkgs | grep -iE "fuse|kmtpfs"; pkgutil --pkg-info com.kmtpfs.pkg; ls -la /Library/LaunchAgents/com.kmtpfs.mount.plist'
[ -x "$APP/kmtpfs" ] && pass "kmtpfs installed" || fail "kmtpfs not installed"
[ -e /usr/local/lib/libfuse-t.dylib ] && pass "FUSE-T present" || fail "FUSE-T missing after install"
if find "$APP" -name '._*' | grep -q .; then fail "._ files in $APP"; else pass "no ._ files in $APP"; fi
run 11-otool.txt sh -c "otool -L '$APP/kmtpfs' '$APP'/lib/*.dylib; codesign -dv '$APP/kmtpfs'"
if wait_for 15 launchctl print "gui/$(id -u)/com.kmtpfs.mount"; then pass "LaunchAgent loaded"; else
  fail "LaunchAgent not loaded after install"
  note "starting it by hand so the remaining tests can run"
  launchctl bootstrap "gui/$(id -u)" /Library/LaunchAgents/com.kmtpfs.mount.plist >>"$LOG" 2>&1
  wait_for 10 launchctl print "gui/$(id -u)/com.kmtpfs.mount" >/dev/null 2>&1 && note "started by hand" || fail "cannot start it by hand either"
fi
run 12-btm.txt sh -c 'sfltool dumpbtm 2>/dev/null | grep -B4 -A10 -i kmtpfs'

say "4/8 Plug in the Kindle"
ask "Plug in the Kindle with the cable and UNLOCK its screen."
wait_for 30 sh -c '[ "$(ioreg -p IOUSB -l -w0 | grep -c "\"idProduct\" = 39297")" -ge 1 ]' && pass "Kindle on USB (1949:9981)" || { fail "Kindle (1949:9981) not seen on USB"; run 13-usb-all.txt ioreg -p IOUSB -l -w0; exit 1; }
if wait_for 60 mounted; then pass "mounted on $MNT"; else fail "not mounted within 60 s"; exit 1; fi
run 14-finder.txt osascript -e 'tell application "Finder" to get name of every disk'
grep -q Kindle "$R/14-finder.txt" && pass "Finder shows a disk named Kindle" || fail "Finder has no disk named Kindle"
mount | grep -F " on $MNT (" | grep -q '^Kindle:' && pass "server name is Kindle (not fuse-t)" || fail "server name is not Kindle"
open "$MNT"

say "5/8 Read"
run 20-listing.txt sh -c "ls -la '$MNT' '$MNT/documents'; df -h '$MNT'"
[ -d "$MNT/documents" ] && pass "documents/ listed" || fail "documents/ not listed"
f=$(find "$MNT/documents" -maxdepth 3 -type f -size +100k 2>/dev/null | head -1)
if [ -n "$f" ]; then
  a=$(shasum "$f" | cut -c1-40); b=$(shasum "$f" | cut -c1-40)
  [ "$a" = "$b" ] && pass "read a $(stat -f %z "$f")-byte file twice, same checksum" || fail "checksum differs between two reads"
else note "no file >100 KB to read on the Kindle (skipped)"; fi

say "6/8 Write the test files to documents/kmtpfs-test-kit/"
D="$MNT/documents/kmtpfs-test-kit"
mkdir -p "$D" 2>>"$LOG" || fail "mkdir $D"
for s in "$KIT"/samples/*; do
  n=$(basename "$s")
  t0=$(date +%s)
  if cp -X "$s" "$D/$n" 2>>"$R/21-copy-errors.txt" || [ -f "$D/$n" ]; then
    [ "$(shasum "$s" | cut -c1-40)" = "$(shasum "$D/$n" | cut -c1-40)" ] && pass "copied + read back: $n ($(( $(date +%s) - t0 )) s)" || fail "content differs after copy: $n"
  else fail "copy failed: $n"; fi
done
# A downloaded file carries com.apple.quarantine, which macOS copies onto every copy. Make one here and
# copy it after listing the folder (as Finder does); a failure leaves a 0-byte file.
Q="$R/quarantined.bin"
head -c 300000 /dev/urandom > "$Q" && xattr -w com.apple.quarantine "0083;00000000;Safari;" "$Q"
ls "$D" >/dev/null 2>&1
for i in 1 2 3; do
  if cp "$Q" "$D/quarantined-$i.bin" 2>>"$R/21-copy-errors.txt" && cmp -s "$Q" "$D/quarantined-$i.bin"; then
    pass "copied a quarantined (downloaded) file: $i/3"
  else fail "quarantined file copy failed or differs: $i/3 ($(stat -f %z "$D/quarantined-$i.bin" 2>/dev/null) bytes)"; fi
  rm -f "$D/quarantined-$i.bin"
done
rm -f "$Q"
rm -f "$D/grande-5MB.bin" && pass "deleted the 5 MB file" || fail "delete failed"
run 22-testdir.txt ls -la "$D"
[ "$(onbus)" -ge 1 ] && pass "Kindle still on USB after writes" || fail "Kindle left USB after writes"
note "The 2 test EPUBs and the PDF stay on the Kindle (Library > Documents). Delete them there whenever you like."

say "7/8 Eject from Finder"
osascript -e 'tell application "Finder" to eject disk "Kindle"' >>"$LOG" 2>&1
if wait_for 15 sh -c "! mount | grep -qF ' on $MNT ('"; then pass "ejected"; else fail "still mounted after eject"; fi
sleep 8
[ "$(onbus)" -ge 1 ] && pass "Kindle stayed on USB after eject (no reset)" || fail "Kindle left USB after eject"
mounted && fail "remounted by itself after eject" || pass "stayed ejected"
grep -q "unmounted, MTP session closed" "$HOME/Library/Logs/kmtpfs.log" && pass "MTP session closed cleanly" || fail "no clean-close line in kmtpfs.log"

say "8/8 Unplug and plug in again"
ask "Unplug the Kindle, wait 3 seconds, plug it in again and unlock it."
if wait_for 60 mounted; then pass "remounted after replug"; else fail "not remounted after replug"; fi
ask "Now unplug the Kindle WITHOUT ejecting (to test the dead-volume cleanup)."
if wait_for 30 sh -c "! mount | grep -qF ' on $MNT ('"; then pass "volume removed after unplug without eject"; else fail "dead volume still mounted 30 s after unplug"; fi
