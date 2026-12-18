# kmtpfs (Kindle MTP filesystem)

Shows a Kindle in Finder like a USB stick, on macOS, **without kernel extensions**.

MTP (Media Transfer Protocol) is the only way newer Kindles talk over USB. Unlike a USB stick, an MTP device is not a disk, so macOS does not mount it and Finder shows nothing. kmtpfs is a filesystem that translates Finder's file operations into MTP commands.
Under the hood it is a small FUSE filesystem (C) on top of [FUSE-T](https://www.fuse-t.org/) and [libmtp](https://libmtp.sourceforge.net/): one MTP session stays open, so Finder, `ls`, `cp`, scripts work without replugging between operations.
How it works: [SPEC.md](SPEC.md).

## Which Kindles

Kindles released from **October 2024** on connect over **MTP** only, so a Mac doesn't show them in Finder. kmtpfs is for these models:

- Kindle Paperwhite Signature Edition (12th gen, 2024): **tested**
- Kindle Paperwhite Signature Edition (2026, aluminum back): **tested**
- Kindle Paperwhite (12th gen, 2024)
- Kindle (11th gen, 2024)
- Kindle Colorsoft and Colorsoft Signature Edition (2024)
- Kindle Scribe (2024), Kindle Scribe (3rd gen, 2025), Kindle Scribe Colorsoft (2025)
- 2026 models: Kindle, Kindle Paperwhite, Kindle Colorsoft

Only the two marked as tested have been tried. kmtpfs opens USB id `1949:9981` by default: if your Kindle uses another id, see "Other models" under [Manual install / development](#manual-install--development) and please open an issue.

## Install (recommended)

1. Download `Kindle-Mount-<version>.pkg` from [Releases](https://github.com/Fob-io/kmtpfs/releases).
2. Open it and follow the installer. It is **unsigned**: if macOS blocks it, go to System Settings → Privacy & Security → **Open Anyway**.
3. Plug in the Kindle and unlock it. It appears in Finder as **Kindle**.
4. Before unplugging, eject it in Finder, as with a USB stick.

That's all. Nothing else to install: if [FUSE-T](https://www.fuse-t.org/) is missing, the installer runs its official, notarized installer first. It may ask you to approve FUSE-T's helper the first time.
Requirements: macOS 15 or later, Apple silicon or Intel.

How it behaves:
- Plug in → mounts by itself. Eject → stays unmounted until you unplug and plug in again. Unplugged without eject → the volume disappears after ~10 s.
- Finder lists the Kindle under Locations as a network server named "Kindle", because FUSE-T serves it over NFS.
- Unlock the Kindle and keep its screen on while copying. Delete in Finder with Cmd+Opt+Backspace (the Trash cannot live on the Kindle).
- Log: `~/Library/Logs/kmtpfs.log`.

Uninstall: `sudo "/Library/Application Support/kmtpfs/uninstall.sh"` (FUSE-T is left in place; it has its own `uninstall.sh` in `/Library/Application Support/fuse-t`).

The installer puts everything in `/Library/Application Support/kmtpfs` (kmtpfs, the watcher, bundled libusb 1.0.30 and libmtp 1.1.23) and a LaunchAgent for every user in `/Library/LaunchAgents/com.kmtpfs.mount.plist`.

## Manual install / development

For testing or building from source.

Dependencies:
1. Xcode Command Line Tools (`xcode-select --install`) — `cc`, `make`.
2. [Homebrew](https://brew.sh).
3. libmtp and pkg-config: `brew install libmtp pkg-config`.
4. FUSE-T (userspace, no kext): `brew install --cask macos-fuse-t/homebrew-cask/fuse-t`. It may ask for approval of its helper on first use.

```sh
./install.sh                 # checks dependencies, builds ./kmtpfs
./install.sh --install-deps  # same, and runs the brew commands above for what is missing
```
Nothing is installed system-wide this way. `make clean` removes the binary.

```sh
./kindle-mount.sh start --ro   # read-only (safe)
./kindle-mount.sh start        # read/write
./kindle-mount.sh status
./kindle-mount.sh stop         # same as Eject in Finder; do it before unplugging
./kindle-mount.sh watch        # like a USB stick: mount on plug-in, stay ejected until replug
open ~/Kindle                  # shows in Finder as "Kindle"
```
Mount point `~/Kindle` (override with `KINDLE_MNT`; Finder names the volume after this folder), log `~/Library/Logs/kmtpfs.log`, `KMTPFS_TRACE=1` for per-operation tracing. Copy with Finder, `cp`, or `rsync -rt --no-perms src/ ~/Kindle/documents/dest/` (extended attributes, such as the quarantine flag of downloaded files, are kept in RAM and never reach the Kindle).

Other models: kmtpfs opens only the USB device whose vendor and product id match, by default `1949:9981` (Amazon, Paperwhite Signature Edition 2024). If your Kindle uses MTP with another id, override both ids, in hex, without `0x`:
```sh
ioreg -p IOUSB -l -w0 | grep -E '"USB Product Name"|"idVendor"|"idProduct"'   # ids are shown in decimal: 6473 = 0x1949
KMTPFS_VID=1949 KMTPFS_PID=abcd ./kindle-mount.sh start --ro                     # try read-only first
```
`kindle-mount.sh` (including `watch`) and `kmtpfs` both read these variables. If it works, please open an issue with the model and id so it can be added.

Automatic mount without the pkg: `com.kmtpfs.mount.plist.example` is a per-user LaunchAgent that runs `kindle-mount.sh watch` from login (install steps inside the file). It runs a copy in `~/Library/Application Support/kmtpfs`, because launchd may not read `~/Downloads`; copy again after a rebuild. Remove: `launchctl bootout gui/$(id -u)/com.kmtpfs.mount`, then delete the plist.

Building the installer: `pkg/build-pkg.sh` makes `pkg/Kindle-Mount-<version>.pkg` (universal, macOS 15+). It builds libusb and libmtp from their release tarballs (checksums pinned) and ships the official FUSE-T pkg unchanged (signature checked before it runs). Signing and notarization need an Apple Developer ID.

## Tests

```sh
./test.sh          # read-only, safe
./test.sh --write  # also writes/renames/deletes files inside documents/kmtpfs-test/ on the device
```
The write test never removes `documents/kmtpfs-test/` (see ghosts below); remove it after a Kindle restart.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `no Kindle (USB 1949:9981) found` | Plug in, unlock the Kindle, check `ioreg -p IOUSB -w0 \| grep -i kindle`. |
| `libusb_claim_interface() = -3` / cannot open | Another app holds the MTP interface: quit Android File Transfer (and its Agent), OpenMTP, browsers with WebUSB, Photos/Image Capture; replug. |
| Mount shows but listings return I/O errors | The Kindle left the bus. Replug; kmtpfs reopens the session by itself within ~5 s of the Kindle returning, otherwise `stop` then `start`. |
| `rmdir` on a folder fails (`Resource busy` / `Object Write Protected`) | The Kindle keeps ghost entries for deleted files. Restart the Kindle or replug, retry. |
| Write failed, data "saved to ~/kmtpfs-recovered" | The upload did not complete; the file is in that folder. Copy it again after remount. |

## Known limits

- **The Kindle used to drop off USB when the MTP session closed**: libmtp resets this device on close (`FORCE_RESET_ON_CLOSE`). kmtpfs turns that off (see SPEC). One drop mid-session during a read-only scan is still unexplained. Automatic reopen is implemented but has not been tested against a real unplug.
- Replacing/overwriting a file deletes the old object before sending the new one (the Kindle maps objects to paths). A failed send keeps the *new* data in `~/kmtpfs-recovered` but the old content is gone.
- `close()` may return before the upload ends on FUSE-T and the error may not reach the caller: check the log, `stop` before unplugging.
- Ghost objects: a folder that held deleted files cannot be removed until the Kindle restarts. Ghost entries are hidden.
- No rename between folders (`mv` copies then deletes). Finder drag & drop not tested. One storage only. Not for other devices.

## License

MIT (see [LICENSE](LICENSE)). The installer bundles unmodified libusb and libmtp (LGPL-2.1+) as separate dynamic libraries, and the unmodified official FUSE-T installer (free for non-commercial use, own terms). All licences are installed in `/Library/Application Support/kmtpfs/licenses`.
