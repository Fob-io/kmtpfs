# kmtpfs — specification

## Goal
Make a Kindle (MTP-only on macOS: it never mounts as a disk) usable as a normal volume — Finder, shell, scripts — without kernel extensions and without replugging between operations.

## Architecture
```
Finder / shell ──► macOS NFS client ──► FUSE-T (userspace NFSv4 server, no kext) ──► kmtpfs ──► libmtp ──► libusb ──► Kindle
```
- `kmtpfs.c` implements the FUSE 2 high-level API (path based) and always runs single-threaded (`-s`) in the foreground (`-f`).
- One MTP session (one `LIBMTP_mtpdevice_t`) lives for the whole mount; it is released only at unmount (or when the USB link dies).
- A global mutex `big` serialises every FUSE operation and the watchdog thread, so libmtp (not thread safe) is never entered twice.
- Device selection: USB vendor/product `1949:9981` only (`KMTPFS_VID` / `KMTPFS_PID`, hex, to override), so a phone plugged in at the same time is never touched.

## MTP model and Kindle quirks
- MTP has object ids, not paths. kmtpfs resolves a path by walking `LIBMTP_Get_Files_And_Folders` one level at a time.
- **Path-mapped objects.** The Kindle backs MTP objects by real files: a new object with the name of an existing file *is* that file. Deleting the old object after sending the new one deletes the new data.
- **Ghosts.** After a delete the path keeps a nameless 0-byte object (libmtp shows it as `<none>`). It cannot be removed over MTP. Consequences: a folder that ever held a deleted file cannot be removed (`Object Write Protected`) until the Kindle is restarted/replugged; renaming onto the freed name can fail. kmtpfs hides `<none>` entries and returns `EBUSY` for such an `rmdir`.
- **Renames may not change the extension** (`Invalid Device Prop Value`). Temporary names therefore keep the original extension.
- Size of files just sent can read 0 for a moment; listing caches are flushed after every write.
- `LIBMTP_Open_Raw_Device_Uncached` is used (no object cache): the Kindle changes its own storage behind the session.

## Reads
`open` for reading keeps only the object id; `read` calls `LIBMTP_GetPartialObject(off, size)`. The returned length is clamped to the requested size. If the session was replaced since `open` (generation counter), the id is looked up again by path.

## Writes
- `open` for writing / `create`: a private temp file (`$TMPDIR`, mode 0600 via `mkstemp`) holds the working copy (existing content is downloaded first unless `O_TRUNC`). `create` also stores an empty file immediately because the NFS layer stats the file right after creating it. `create` on an existing file behaves like open + truncate (that is what `echo > file` does through NFS).
- `flush` (close) stores the temp file: delete the old object if the path exists, then `LIBMTP_Send_File_From_File_Descriptor` under the final name. On failure the data is copied to `~/kmtpfs-recovered/` and `EIO` is returned. FUSE-T may not report a `close()` error to the caller: check the log, and run `kindle-mount.sh stop` before unplugging.
- `truncate`/`ftruncate`: same path (download, resize, store).
- `rename` within a folder: `LIBMTP_Set_File_Name`. File over file: park the source under `kmtpfs-tmp-<name>`, delete the target, rename; undone on failure. Between folders: `EXDEV` (`mv` falls back to copy+delete). POSIX type checks (`EISDIR`, `ENOTDIR`, `ENOTEMPTY`), and nothing is deleted before the operation is known to be possible.
- `rmdir` requires an empty directory (`ENOTEMPTY`); `unlink` on a directory gives `EISDIR`.
- Replacing a file is not atomic: if the send fails after the old object was deleted, the old content is gone; the new data is in `~/kmtpfs-recovered/`.

## macOS junk
`._*`, `.DS_Store`, `.metadata_never_index`, `.hidden` live in RAM only (≤ 1 MiB each, no count limit) and never reach the Kindle. macOS keeps xattrs (notably `com.apple.quarantine`, copied onto every copy of a downloaded file) in those `._` files, so the mount must not use FUSE-T's `noappledouble`, and never `namedattr` (a quarantined copy then panicked macOS 27.2).

Names are matched Unicode-normalization-insensitively (NFC and NFD forms of a name find the same object: macOS uses both, e.g. readdir returns NFD); names on the Kindle are stored as given. `.Trashes`, `.fseventsd`, `.Spotlight-V100`, `.TemporaryItems` cannot be created (`EPERM`). Extended attributes, chmod, chown, utimens are accepted and ignored.

## Cache
Per-folder listings, 10 s TTL, one node per folder (refilled in place), all marked stale after any write or session change. A listing error is never cached as an empty folder.

## Keep-alive and reconnection
- A watchdog thread wakes every 5 s. If the session has been idle ≥ 20 s it issues `LIBMTP_Get_Storage` (cheap) so the Kindle never sees an idle session.
- A USB-layer/connecting error drops the handle (`LIBMTP_Release_Device`, so the dead interface is not held), invalidates the cache, and the watchdog reopens the device as soon as it is back on the bus (new session generation). While the device is absent, operations return `EIO` quickly; the mount stays up.
- This was **not** exercised against a real unplug in the current test run (see README, Known limits).

## Unmount / eject
- Finder eject (or `umount`, `diskutil unmount`) makes FUSE-T end `fuse_main`; kmtpfs then calls `LIBMTP_Release_Device` (MTP CloseSession) and exits, logging `kmtpfs: unmounted, MTP session closed`.
- FUSE-T closes its socket on unmount. Earlier builds died there of SIGPIPE (exit status 141) *before* the release ran, so the session was never closed. kmtpfs now installs a no-op SIGPIPE handler (not `SIG_IGN`: libfuse's signal teardown resets `SIG_IGN` to the default action).
- Names: `-o volname=Kindle,location=Kindle`. `location` is the server name Finder lists under Locations (FUSE-T default `fuse-t`). Finder names the volume after the mount point folder, hence the default `~/Kindle`. The volume is still an NFS network mount to FUSE-T, not a local disk.
- `kindle-mount.sh watch` gives USB-stick behaviour: mount when the Kindle appears on the bus; after an eject, no remount until the Kindle leaves the bus; if it is absent ≥ 10 s while mounted (unplugged without eject), force-unmount the dead volume.

## Why the Kindle leaves the USB bus
libmtp's device table lists 1949:9981 with `DEVICE_FLAG_FORCE_RESET_ON_CLOSE` (flags `0x18008106`). With it, `LIBMTP_Release_Device` resets the USB device and the Kindle drops off the bus until replugged: seen on 2026-12-18 on the first clean unmount (absent for ≥ 20 s after release). Earlier "close does not detach" tests were invalid: kmtpfs was killed by SIGPIPE at unmount, so the close never ran. This likely also explains the disconnect after `kindle_mtp_fill` (it closes the session at the end). kmtpfs clears the flag on the raw device entry before opening (libmtp PR #473 removes it upstream). Still unexplained: one drop mid-session during a read-only scan (`PTP I/O Error`); keep-alive and automatic reopen cover that case.
Other software that can steal the USB interface: Android File Transfer (+ its Agent), OpenMTP, browsers with WebUSB, Image Capture (`icdd`), Photos. Quit them before mounting.

## Out of scope
Multiple storages, hard links/symlinks, permissions, extended attributes, DRM/purchased-content handling, other devices (untested).
