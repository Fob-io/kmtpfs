#!/bin/sh
# Repeatable checks. Default: READ-ONLY (safe). `--write` also runs write tests, confined to documents/kmtpfs-test/.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
MNT="${KINDLE_MNT:-$HOME/Kindle}"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1"; fail=1; }
bus() { ioreg -p IOUSB -w0 | grep -ci kindle; }

[ "$(bus)" -ge 1 ] || { echo "Kindle not on USB bus"; exit 2; }
if mount | grep -F " on $MNT (" >/dev/null; then echo "already mounted on $MNT: run ./kindle-mount.sh stop first (tests use their own mount)"; exit 2; fi
"$DIR/kindle-mount.sh" start --ro >/dev/null || { echo "cannot mount"; exit 2; }
trap '"$DIR/kindle-mount.sh" stop >/dev/null 2>&1' EXIT

[ -d "$MNT/documents" ] && ok "documents/ listed" || bad "documents/ listed"
df "$MNT" >/dev/null 2>&1 && ok "df" || bad "df"
f=$(find "$MNT/documents" -maxdepth 1 -type f -size +1k | head -1)
if [ -n "$f" ]; then
  a=$(shasum "$f" | cut -c1-40); b=$(shasum "$f" | cut -c1-40)
  [ "$a" = "$b" ] && ok "read twice, same checksum" || bad "read checksum"
fi
if find "$MNT/documents" -maxdepth 1 -name '._*' | grep -q .; then bad "no ._ files on device"; else ok "no ._ files on device"; fi
[ "$(bus)" -ge 1 ] && ok "Kindle still on bus after reads" || bad "Kindle left the bus"

if [ "${1:-}" = "--write" ]; then
  "$DIR/kindle-mount.sh" stop >/dev/null; sleep 2; "$DIR/kindle-mount.sh" start >/dev/null || exit 2
  T="$MNT/documents/kmtpfs-test"; W=$(mktemp -d)
  [ -d "$T" ] || mkdir "$T"   # reused, never removed: the Kindle keeps ghost entries for deleted files and refuses rmdir
  head -c 5000000 /dev/urandom > "$W/big.bin"
  dd if="$W/big.bin" of="$T/big.bin" bs=1m 2>/dev/null
  [ "$(shasum "$W/big.bin" | cut -c1-40)" = "$(shasum "$T/big.bin" | cut -c1-40)" ] && ok "5 MB write + readback" || bad "5 MB write + readback"
  echo one > "$T/a.txt"; echo two > "$T/a.txt"
  [ "$(cat "$T/a.txt")" = "two" ] && ok "overwrite shrinks cleanly" || bad "overwrite"
  python3 -c "open('$T/s.txt','w').write('A'*2300); open('$T/s.txt','w').write('B'*370)"
  [ "$(wc -c < "$T/s.txt" | tr -d ' ')" = 370 ] && [ "$(tr -d B < "$T/s.txt" | wc -c | tr -d ' ')" = 0 ] && ok "long file overwritten by shorter: no old tail" || bad "long file overwritten by shorter"
  rm -f "$T/s.txt"
  mv "$T/a.txt" "$T/b.txt" && [ -f "$T/b.txt" ] && ok "rename" || bad "rename"
  rm "$T/big.bin" "$T/b.txt" && ok "delete files" || bad "delete files"
  echo "note: documents/kmtpfs-test/ is left on the device (empty); remove it after a Kindle restart"
  rm -rf "$W"
  [ "$(bus)" -ge 1 ] && ok "Kindle still on bus after writes" || bad "Kindle left the bus"
fi
exit $fail
