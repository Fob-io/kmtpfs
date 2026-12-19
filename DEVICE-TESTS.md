# Device tests for 0.2.2 (need a Kindle)

Run after installing `pkg/Kindle-Mount-0.2.2.pkg`. Kindle in MTP mode (USB mode "File transfer"), screen awake.

1. **Overwrite with shorter content.** `./test.sh --write` must pass, including "long file overwritten by shorter".
   By hand: `python3 -c "open('$HOME/Kindle/documents/x.txt','w').write('A'*2300); open('$HOME/Kindle/documents/x.txt','w').write('B'*370)"`; `wc -c` must say 370. Delete `x.txt` afterwards.
2. **Unplug and replug.** Unplug the cable while mounted, wait 15 s, plug it back in. Within about 30 s `ls ~/Kindle` works again (watcher log: "removing volume", then "mounting"). A very quick replug (under 10 s) must not leave a stale mount: `kindle-mount status` shows no "stale".
3. **RNDIS then MTP.** Switch the Kindle to USBNetwork: `~/Kindle` goes away and `kindle-mount start` prints "network gadget (USBNetwork)". Switch it back to MTP: the watcher mounts it again without a manual command; `ls ~/Kindle/koreader/plugins` works.
4. **Stale manual mount.** Mount by hand (`kindle-mount start`), unplug, replug: `kindle-mount start` says "stale mount ... removing it" and mounts again.
5. **Watcher after reboot.** Reboot, log in with the Kindle plugged in: `launchctl list | grep kmtpfs` shows the agent, and the volume mounts without any command. Check `~/Library/Logs/kmtpfs.log`.
6. **Eject.** Eject from Finder: it stays unmounted until the Kindle is unplugged and plugged in again.
