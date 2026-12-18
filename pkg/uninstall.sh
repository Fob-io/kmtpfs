#!/bin/sh
# Removes Kindle Mount. Run: sudo "/Library/Application Support/kmtpfs/uninstall.sh"
# Your Kindle's files are not touched. Logs in ~/Library/Logs/kmtpfs.log are left in place.
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
for uid in $(ps -axo uid=,comm= | awk '/loginwindow/ {print $1}' | sort -u); do
  launchctl bootout "gui/$uid/com.kmtpfs.mount" 2>/dev/null
done
rm -f /Library/LaunchAgents/com.kmtpfs.mount.plist
rm -rf "/Library/Application Support/kmtpfs"
pkgutil --forget com.kmtpfs.pkg >/dev/null 2>&1
echo "Kindle Mount removed. FUSE-T was not touched."
