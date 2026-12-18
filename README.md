# kmtpfs

Mount a Kindle as a normal volume on macOS **without kernel extensions**.
macOS only sees a Kindle as an MTP device (never as a disk), so Finder shows nothing. kmtpfs is a small FUSE filesystem (C) on top of [FUSE-T](https://www.fuse-t.org/) and [libmtp](https://libmtp.sourceforge.net/): one MTP session stays open, so Finder, `ls`, `cp`, scripts work without replugging between operations.
How it works: [SPEC.md](SPEC.md).

Developed on a Kindle Paperwhite Signature Edition (firmware 5.20.x, jailbroken, USB id `1949:9981`), macOS 27, Apple silicon; also checked read-only on a second, newer Paperwhite Signature Edition with the same USB id. Only that vendor/product id is opened (override: `KMTPFS_VID`, `KMTPFS_PID`, hex). Other devices are untested.

## Install

Dependencies:
1. Xcode Command Line Tools (`xcode-select --install`) — `cc`, `make`.
2. [Homebrew](https://brew.sh).
3. libmtp and pkg-config: `brew install libmtp pkg-config`.
4. FUSE-T (userspace, no kext): <https://www.fuse-t.org/> — `brew install --cask macos-fuse-t/homebrew-cask/fuse-t`. It may ask for approval of its helper on first use. (The .pkg installer includes it.)

```sh
./install.sh                 # checks dependencies, builds ./kmtpfs
./install.sh --install-deps  # same, and runs the brew commands above for what is missing
```
Nothing is installed system-wide by this repo. `make clean` removes the binary.

## Installer (.pkg)

`pkg/build-pkg.sh` builds `pkg/Kindle-Mount-<version>.pkg`: universal (Apple silicon + Intel), macOS 15+. It builds libusb 1.0.30 and libmtp 1.1.23 from their release tarballs (checksums pinned) and ships them inside. It installs to `/Library/Application Support/kmtpfs` with a LaunchAgent for every user (`/Library/LaunchAgents/com.kmtpfs.mount.plist`), and starts it for the logged-in user. If FUSE-T is missing, the installer first runs the official, notarized FUSE-T 1.2.9 pkg shipped inside it (unchanged, signature checked). FUSE-T is free for non-commercial use; anyone redistributing commercially needs a licence from its authors.
Uninstall: `sudo "/Library/Application Support/kmtpfs/uninstall.sh"`.
The pkg is **unsigned**. Downloaded, Gatekeeper blocks it: System Settings → Privacy & Security → Open Anyway. Signing and notarization need an Apple Developer ID.

## Use

```sh
./kindle-mount.sh start --ro   # read-only (safe)
./kindle-mount.sh start        # read/write
./kindle-mount.sh status
./kindle-mount.sh stop         # same as Eject in Finder; do it before unplugging
./kindle-mount.sh watch        # like a USB stick: mount on plug-in, stay ejected until replug
open ~/Kindle                  # shows in Finder as "Kindle"
```
Mount point `~/Kindle` (override with `KINDLE_MNT`; Finder names the volume after this folder), log `~/Library/Logs/kmtpfs.log`, `KMTPFS_TRACE=1` for per-operation tracing.
Eject in Finder closes the MTP session cleanly. Finder still lists the Kindle under Locations as a network server (named "Kindle"), because FUSE-T serves it over NFS.

Automatic mount on plug-in: `com.kmtpfs.mount.plist.example` is a LaunchAgent that runs `kindle-mount.sh watch` from login (install steps inside the file). The agent runs a copy of `kmtpfs` and `kindle-mount.sh` in `~/Library/Application Support/kmtpfs`, because launchd may not read `~/Downloads`; copy them again after a rebuild. Remove: `launchctl bootout gui/$(id -u)/com.kmtpfs.mount`, then delete the plist.

Tips: unlock the Kindle and keep its screen on while working. In Finder, delete with Cmd+Opt+Backspace (the Trash cannot live on the Kindle). Copy quietly with `rsync -rt --no-perms --no-xattrs src/ ~/Kindle/documents/dest/` (plain `cp` prints xattr errors but copies the data).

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
- No rename between folders (`mv` copies then deletes). Finder drag & drop not tested. One storage only. Names are compared bytewise (no NFC/NFD normalization). Not for other devices.

## License

MIT (see [LICENSE](LICENSE)). The installer bundles unmodified libusb and libmtp (LGPL-2.1+) as separate dynamic libraries, and the unmodified official FUSE-T installer (free for non-commercial use, own terms). All licences are installed in `/Library/Application Support/kmtpfs/licenses`.
