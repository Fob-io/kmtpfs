#!/bin/sh
# Usage: kindle-mount.sh start [--ro] | stop | status | watch [--ro]      (mount point: ${KINDLE_MNT:-~/Kindle})
#   watch: USB-stick behaviour, meant for the LaunchAgent. Mounts when the Kindle is plugged in; after an eject
#          from Finder it stays unmounted until the Kindle is unplugged and plugged in again; if the Kindle is
#          unplugged without eject, the dead volume is removed.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
MNT="${KINDLE_MNT:-$HOME/Kindle}"
LOGDIR="$HOME/Library/Logs"; mkdir -p "$LOGDIR"; LOG="$LOGDIR/kmtpfs.log"
VID=$(printf %d "0x${KMTPFS_VID:-1949}"); PID_USB=$(printf %d "0x${KMTPFS_PID:-9981}")
mounted() { mount | grep -F " on $MNT (" >/dev/null; }
# Kindle on the USB bus: one ioreg device block with both ids (decimal in ioreg).
present() {
  ioreg -p IOUSB -l -w0 | awk -v v="$VID" -v p="$PID_USB" '
    /\+-o / { if (hv && hp) f = 1; hv = hp = 0 }
    $0 ~ "\"idVendor\" = " v "$"  { hv = 1 }
    $0 ~ "\"idProduct\" = " p "$" { hp = 1 }
    END { if (hv && hp) f = 1; exit !f }'
}
# Mounted but dead (Kindle replugged or switched to another USB mode): listing fails or hangs.
healthy() { perl -e 'alarm 5; exec @ARGV' ls "$MNT" >/dev/null 2>&1; }
drop() {   # remove a mount whose device is gone, and the kmtpfs process behind it
  diskutil unmount force "$MNT" >/dev/null 2>&1 || umount -f "$MNT" 2>/dev/null
  pkill -f "kmtpfs $MNT -f" 2>/dev/null; sleep 1
}
why_absent() {   # say what the Kindle is doing instead of MTP
  if ioreg -p IOUSB -w0 | grep -qi rndis; then
    echo "Kindle is on USB as a network gadget (USBNetwork), not MTP. Turn USBNetwork off (Jobman/KUAL or KOReader) or replug it."
  else echo "Kindle is not on the USB bus as MTP ($(printf %04x "$VID"):$(printf %04x "$PID_USB")). Plug it in and wake the screen."; fi
}
log() { echo "$(date '+%F %T') kindle-mount: $*" >>"$LOG"; }
OPT=""; [ "${2:-}" = "--ro" ] && OPT="-o ro"
case "${1:-status}" in
  start)
    mkdir -p "$MNT"
    if mounted; then
      healthy && { echo "already mounted on $MNT"; exit 0; }
      echo "stale mount on $MNT, removing it"; drop
    fi
    present || { echo "$(why_absent)"; exit 1; }
    [ -x "$DIR/kmtpfs" ] || { echo "kmtpfs not built: run ./install.sh"; exit 1; }
    # shellcheck disable=SC2086
    nohup "$DIR/kmtpfs" "$MNT" -f $OPT >>"$LOG" 2>&1 &
    PID=$!
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
      mounted && { echo "mounted on $MNT"; exit 0; }
      kill -0 "$PID" 2>/dev/null || break
      sleep 1
    done
    kill "$PID" 2>/dev/null
    echo "mount failed; last log lines:"; tail -5 "$LOG"; exit 1 ;;
  stop)   mounted || { echo "not mounted"; exit 0; }
          umount "$MNT" 2>/dev/null || diskutil unmount "$MNT" >/dev/null 2>&1 || { healthy || drop; } ;;
  status) if mounted; then
            healthy && mount | grep -F " on $MNT (" || { echo "stale mount on $MNT. $(present || why_absent)"; exit 1; }
          else echo "not mounted. $(present && echo 'Kindle is on the bus.' || why_absent)"; fi ;;
  watch)
    [ -x "$DIR/kmtpfs" ] || { echo "kmtpfs not built: run ./install.sh"; exit 1; }
    mkdir -p "$MNT"
    KPID=""
    trap '[ -n "$KPID" ] && kill "$KPID" 2>/dev/null; wait; exit 0' TERM INT
    log "watching for USB $(printf %04x "$VID"):$(printf %04x "$PID_USB")"
    while :; do
      until present; do sleep 2; done
      if mounted && ! healthy; then log "stale mount (Kindle replugged or mode changed), removing it"; drop; fi
      if mounted; then   # mounted by hand: leave it alone until it goes away
        while mounted; do sleep 3; done
      else
        log "Kindle plugged in, mounting on $MNT"
        # shellcheck disable=SC2086
        "$DIR/kmtpfs" "$MNT" -f $OPT >>"$LOG" 2>&1 &
        KPID=$!; was_mounted=0; gone=0
        while kill -0 "$KPID" 2>/dev/null; do
          sleep 2
          mounted && was_mounted=1
          if present; then gone=0; else
            gone=$((gone + 2))
            # short drops are bridged by kmtpfs's own reopen; a longer absence means it was unplugged
            if [ "$gone" -ge 10 ] && mounted; then log "Kindle unplugged without eject, removing volume"; diskutil unmount force "$MNT" >/dev/null 2>&1 || umount -f "$MNT"; fi
          fi
        done
        wait "$KPID" 2>/dev/null; KPID=""
        if [ "$was_mounted" = 0 ]; then   # never mounted (Kindle locked, MTP held by another app): retry
          log "mount failed, retrying in 10 s"; sleep 10; continue
        fi
        log "volume ejected"
      fi
      # after an eject: do not remount until the Kindle has left the bus (unplugged)
      while present; do sleep 2; done
      log "Kindle unplugged"
    done ;;
  *) echo "usage: $0 start [--ro] | stop | status | watch [--ro]"; exit 2 ;;
esac
