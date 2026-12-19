// kmtpfs: mount a Kindle (MTP) as a volume on macOS via FUSE-T + libmtp. See SPEC.md.
//
// Design: ONE MTP session for the whole mount. FUSE runs single-threaded (-s) and every operation also
// takes `big`, so a keep-alive/reconnect thread can share the libmtp handle without ever re-entering it.
// Writes are buffered in a private temp file and stored on flush(); a failed store keeps the data in
// ~/kmtpfs-recovered/. Build: make. Run: ./kmtpfs <mountpoint> [-f] [-o ro]
#define FUSE_USE_VERSION 26
#include <fuse.h>
#include <libmtp.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <CoreFoundation/CoreFoundation.h>

#define ROOT LIBMTP_FILES_AND_FOLDERS_ROOT
#define TTL 10              // seconds a directory listing stays cached
#define PING_IDLE 20        // keep-alive after this many idle seconds
#define MAX_AD (1 << 20)    // max size of an in-RAM sidecar file
#define FORCE_RESET_ON_CLOSE 0x10000000   // DEVICE_FLAG_FORCE_RESET_ON_CLOSE, libmtp src/device-flags.h (not installed)

static LIBMTP_mtpdevice_t *dev;           // NULL while disconnected
static uint32_t sid;
static unsigned gen = 1;                  // bumped on every new session: object ids of older sessions are stale
static int readonly, trace;
static pthread_mutex_t big = PTHREAD_MUTEX_INITIALIZER;
static time_t last_op;
static int vid = 0x1949, pid = 0x9981;    // Kindle; override with KMTPFS_VID / KMTPFS_PID (hex)

#define T(...) do { if (trace) { fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); } } while (0)

// ---------------------------------------------------------------- device session

typedef struct { uint32_t id; char *name; int dir; uint64_t size; time_t mtime; char *key; } ent_t;   // key: name in NFC, for lookups
typedef struct dircache { uint32_t parent; time_t at; ent_t *e; int n; struct dircache *next; } dircache_t;
static dircache_t *cache;

static void dir_clear(dircache_t *c) { for (int i = 0; i < c->n; i++) { free(c->e[i].name); free(c->e[i].key); } free(c->e); c->e = NULL; c->n = 0; }

// A name in Unicode NFC (malloc'd). macOS hands the same accented name to us sometimes composed (NFC), sometimes
// decomposed (NFD, e.g. names from readdir), so lookups compare NFC forms. Names on the Kindle stay as they are.
static char *nfc(const char *s) {
    const unsigned char *q = (const unsigned char *)s;
    while (*q && *q < 128) q++;
    if (!*q) return strdup(s);   // ASCII: already NFC
    char *o = NULL;
    CFMutableStringRef m = CFStringCreateMutable(NULL, 0);
    if (m) {
        CFStringAppendCString(m, s, kCFStringEncodingUTF8);
        if (CFStringGetLength(m)) {   // 0 = not valid UTF-8: compare raw
            CFStringNormalize(m, kCFStringNormalizationFormC);
            CFIndex n = CFStringGetMaximumSizeForEncoding(CFStringGetLength(m), kCFStringEncodingUTF8) + 1;
            if ((o = malloc(n)) && !CFStringGetCString(m, o, n, kCFStringEncodingUTF8)) { free(o); o = NULL; }
        }
        CFRelease(m);
    }
    return o ? o : strdup(s);
}
// Folders report this as their change time: it moves whenever a name is added or removed anywhere, so the
// NFS client drops a folder listing it cached. MTP folder dates never change, and a stale listing makes the
// kernel fail to reuse the ._ file it just made (quarantined copies then end as 0-byte files).
static struct timespec names_changed;
static void cache_flush(void) {   // keep nodes, mark stale
    for (dircache_t *c = cache; c; c = c->next) c->at = 0;
    clock_gettime(CLOCK_REALTIME, &names_changed);
}

static int open_device(void) {
    LIBMTP_raw_device_t *raw = NULL; int count = 0;
    if (LIBMTP_Detect_Raw_Devices(&raw, &count) != LIBMTP_ERROR_NONE || count < 1) return 0;
    LIBMTP_mtpdevice_t *d = NULL;
    for (int i = 0; i < count; i++)
        if (raw[i].device_entry.vendor_id == vid && raw[i].device_entry.product_id == pid) {
            // libmtp lists 1949:9981 with FORCE_RESET_ON_CLOSE: the USB reset at close knocks the Kindle off the bus
            // until it is replugged. Without it, eject closes the session and the Kindle stays connected.
            raw[i].device_entry.device_flags &= ~FORCE_RESET_ON_CLOSE;
            d = LIBMTP_Open_Raw_Device_Uncached(&raw[i]);
            break;
        }
    free(raw);
    if (!d) return 0;
    if (LIBMTP_Get_Storage(d, LIBMTP_STORAGE_SORTBY_NOTSORTED) < 0 || !d->storage) { LIBMTP_Release_Device(d); return 0; }
    dev = d; sid = d->storage->id; gen++;
    cache_flush();
    return 1;
}

static void drop_device(void) {   // after a USB error: release the dead handle so the interface is not held
    if (dev) { LIBMTP_Release_Device(dev); dev = NULL; }
    cache_flush();
}

static int device_lost(void) {
    for (LIBMTP_error_t *e = dev ? LIBMTP_Get_Errorstack(dev) : NULL; e; e = e->next)
        if (e->errornumber == LIBMTP_ERROR_USB_LAYER || e->errornumber == LIBMTP_ERROR_CONNECTING) return 1;
    return 0;
}

// Returns 1 if a usable session exists. One quick attempt to reopen if there is none.
static int have_dev(void) {
    if (dev) return 1;
    if (open_device()) { fprintf(stderr, "kmtpfs: reconnected\n"); return 1; }
    return 0;
}

// Call after a failed libmtp call: logs, drops the session if the USB link died, clears the error stack.
static void note_error(const char *what) {
    if (!dev) return;
    if (device_lost()) { fprintf(stderr, "kmtpfs: %s failed, Kindle disconnected; waiting for it to return\n", what); drop_device(); return; }
    if (trace) LIBMTP_Dump_Errorstack(dev);
    LIBMTP_Clear_Errorstack(dev);
}

// ---------------------------------------------------------------- directory cache / path resolution

static dircache_t *list_dir(uint32_t parent) {
    if (!have_dev()) return NULL;
    time_t now = time(NULL);
    dircache_t *c;
    for (c = cache; c; c = c->next) if (c->parent == parent) break;
    if (c && now - c->at < TTL) return c;
    if (!c) { c = calloc(1, sizeof *c); if (!c) return NULL; c->parent = parent; c->next = cache; cache = c; }
    dir_clear(c);
    LIBMTP_Clear_Errorstack(dev);
    LIBMTP_file_t *f = LIBMTP_Get_Files_And_Folders(dev, sid, parent);
    if (!f && LIBMTP_Get_Errorstack(dev)) { note_error("listing"); c->at = 0; return NULL; }   // error, not "empty"
    int cap = 0;
    while (f) {
        LIBMTP_file_t *nx = f->next;
        if (f->filename && strcmp(f->filename, "<none>")) {   // "<none>": nameless ghost objects the Kindle leaves behind
            if (c->n == cap) {
                cap = cap ? cap * 2 : 64;
                ent_t *ne = realloc(c->e, cap * sizeof *ne);
                if (!ne) { LIBMTP_destroy_file_t(f); f = nx; continue; }
                c->e = ne;
            }
            char *nm = strdup(f->filename), *key = nfc(f->filename);
            if (nm && key) c->e[c->n++] = (ent_t){ f->item_id, nm, f->filetype == LIBMTP_FILETYPE_FOLDER, f->filesize, f->modificationdate, key };
            else { free(nm); free(key); }
        }
        LIBMTP_destroy_file_t(f);
        f = nx;
    }
    c->at = now;
    return c;
}

// Resolve "/a/b/c". The root is a synthetic directory with id ROOT.
static int resolve(const char *path, ent_t *out) {
    uint32_t cur = ROOT;
    ent_t e = { ROOT, NULL, 1, 0, 0, NULL };
    char *dup = strdup(path), *save = NULL;
    if (!dup) return -ENOMEM;
    for (char *t = strtok_r(dup, "/", &save); t; t = strtok_r(NULL, "/", &save)) {
        if (!e.dir) { free(dup); return -ENOTDIR; }
        dircache_t *c = list_dir(cur);
        if (!c) { free(dup); return -EIO; }
        int found = 0;
        char *k = nfc(t);
        if (!k) { free(dup); return -ENOMEM; }
        for (int i = 0; i < c->n; i++)
            if (!strcmp(c->e[i].key, k)) { e = c->e[i]; found = 1; break; }
        free(k);
        if (!found) { free(dup); return -ENOENT; }
        cur = e.id;
    }
    free(dup);
    *out = e;
    return 0;
}

// Splits "/a/b/c" into parent id of "/a/b" and a malloc'ed "c". On error *base is NULL.
static int resolve_parent(const char *path, uint32_t *parent, char **base) {
    *base = NULL;
    char *dup = strdup(path);
    if (!dup) return -ENOMEM;
    char *slash = strrchr(dup, '/');
    if (!slash || !slash[1]) { free(dup); return -EINVAL; }
    char *b = strdup(slash + 1);
    if (slash == dup) slash[1] = 0; else *slash = 0;
    ent_t p;
    int rc = b ? resolve(dup, &p) : -ENOMEM;
    free(dup);
    if (!rc && !p.dir) rc = -ENOTDIR;
    if (rc) { free(b); return rc; }
    *parent = p.id; *base = b;
    return 0;
}

// ---------------------------------------------------------------- macOS junk: kept in RAM, never sent to the Kindle

typedef struct { char *path; char *data; size_t len; int open, unlinked; struct timespec mt; } mem_t;
static void mem_touch(mem_t *m) { clock_gettime(CLOCK_REALTIME, &m->mt); }   // stable times: NFS treats a moving mtime as a changed file
static mem_t **memf; static int nmem;   // grows: every quarantined copy leaves a ._ sidecar here

static int is_junk_dir(const char *b) { return !strcmp(b, ".Trashes") || !strcmp(b, ".fseventsd") || !strcmp(b, ".Spotlight-V100") || !strcmp(b, ".TemporaryItems"); }
static int is_junk_file(const char *b) { return !strncmp(b, "._", 2) || !strcmp(b, ".DS_Store") || !strcmp(b, ".metadata_never_index") || !strcmp(b, ".hidden"); }
static const char *base_of(const char *p) { const char *b = strrchr(p, '/'); return b ? b + 1 : p; }
static int in_junk_dir(const char *p) {   // any path component is a junk directory
    char *d = strdup(p), *s = NULL; int r = 0;
    for (char *t = d ? strtok_r(d, "/", &s) : NULL; t; t = strtok_r(NULL, "/", &s)) if (is_junk_dir(t)) { r = 1; break; }
    free(d); return r;
}
static int is_mem(const char *p) { return is_junk_file(base_of(p)); }

static mem_t *mem_find(const char *p) {   // paths are kept in NFC
    char *k = nfc(p); mem_t *r = NULL;
    for (int i = 0; k && i < nmem && !r; i++) if (memf[i]->path && !memf[i]->unlinked && !strcmp(memf[i]->path, k)) r = memf[i];
    free(k);
    return r;
}
static mem_t *mem_new(const char *p) {
    mem_t *m = NULL;
    for (int i = 0; i < nmem && !m; i++) if (!memf[i]->path) m = memf[i];
    if (!m) {   // handles point at entries, so entries never move: grow the pointer table only
        mem_t **g = realloc(memf, (nmem + 1) * sizeof *g);
        if (!g) return NULL;
        memf = g;
        if (!(m = calloc(1, sizeof *m))) return NULL;
        memf[nmem++] = m;
    }
    *m = (mem_t){ nfc(p), NULL, 0, 0, 0, { 0, 0 } };
    mem_touch(m);
    return m->path ? m : NULL;
}
static void mem_drop(mem_t *m) {   // freed now unless a handle is still open (then at its release)
    if (m->open) { m->unlinked = 1; return; }
    free(m->path); free(m->data); *m = (mem_t){ 0 };
}

// ---------------------------------------------------------------- file handles and temp files

typedef struct fh { uint32_t id; unsigned gen; mem_t *mem; int tmp; char tmppath[1024]; int dirty; struct fh *next; } fh_t;
static fh_t *tmp_handles;   // open handles that edit a local copy: a path truncate must reach them too

static int make_tmp(char *path, size_t n) {   // private temp file ($TMPDIR, 0600 via mkstemp)
    const char *d = getenv("TMPDIR");
    int w = snprintf(path, n, "%s/kmtpfs.XXXXXX", d && *d ? d : "/tmp");
    if (w < 0 || (size_t)w >= n) return -ENAMETOOLONG;
    int fd = mkstemp(path);
    return fd < 0 ? -errno : fd;
}

// Copies an unsent buffer to ~/kmtpfs-recovered so a failed upload never loses data.
static void recover(int fd, const char *name) {
    const char *home = getenv("HOME");
    if (!home) return;
    char dir[1024], dst[1400];
    snprintf(dir, sizeof dir, "%s/kmtpfs-recovered", home);
    mkdir(dir, 0700);
    static int seq;
    snprintf(dst, sizeof dst, "%s/%s.%d.%ld.%d", dir, name, (int)getpid(), (long)time(NULL), ++seq);
    int o = open(dst, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (o < 0) { fprintf(stderr, "kmtpfs: cannot save unsent data (%s)\n", strerror(errno)); return; }
    char buf[65536]; ssize_t n; off_t off = 0;
    while ((n = pread(fd, buf, sizeof buf, off)) > 0) { if (write(o, buf, n) != n) break; off += n; }
    close(o);
    fprintf(stderr, "kmtpfs: UNSENT DATA SAVED to %s\n", dst);
}

// Stores the contents of fd as the file at `path`.
// The Kindle maps MTP objects to paths and leaves a nameless ghost on the path of a deleted file, so a
// "send under a temp name, delete old, rename" scheme fails (the ghost blocks the final name). Replacing
// therefore deletes the old object first and then sends. If the send fails the new data is saved to
// ~/kmtpfs-recovered (the old content is gone in that case; this is a documented limit).
static int store(const char *path, int fd, uint32_t *newid) {
    uint32_t parent; char *name;
    int rc = resolve_parent(path, &parent, &name);
    if (rc) return rc;
    if (!have_dev()) { recover(fd, name); free(name); return -EIO; }
    ent_t old; int has_old = !resolve(path, &old);
    if (has_old && old.dir) { free(name); return -EISDIR; }
    struct stat st;
    if (fstat(fd, &st)) { free(name); return -errno; }
    if (has_old) {
        LIBMTP_Clear_Errorstack(dev);
        if (LIBMTP_Delete_Object(dev, old.id)) {
            LIBMTP_file_t *chk = LIBMTP_Get_Filemetadata(dev, old.id);
            if (chk) {   // old file cannot be deleted: leave everything as it was
                LIBMTP_destroy_file_t(chk); note_error("replace");
                fprintf(stderr, "kmtpfs: cannot replace %s (old file not deletable)\n", name); recover(fd, name); free(name);
                return -EIO;
            }
            LIBMTP_Clear_Errorstack(dev);
        }
    }
    LIBMTP_file_t *f = LIBMTP_new_file_t();
    f->filename = strdup(name); f->filesize = st.st_size; f->filetype = LIBMTP_FILETYPE_UNKNOWN;
    f->parent_id = parent == ROOT ? 0 : parent; f->storage_id = sid;
    lseek(fd, 0, SEEK_SET);
    rc = 0;
    if (LIBMTP_Send_File_From_File_Descriptor(dev, fd, f, NULL, NULL)) {
        fprintf(stderr, "kmtpfs: sending %s failed\n", name); note_error("send"); recover(fd, name); rc = -EIO;
    } else if (newid) *newid = f->item_id;
    T("store %s size=%lld old=%d rc=%d", name, (long long)st.st_size, has_old, rc);
    LIBMTP_destroy_file_t(f);
    free(name);
    cache_flush();
    return rc;
}

// ---------------------------------------------------------------- FUSE operations (x_* run under `big`)

static int x_getattr(const char *path, struct stat *st) {
    memset(st, 0, sizeof *st);
    st->st_uid = getuid(); st->st_gid = getgid();
    if (in_junk_dir(path)) return -ENOENT;
    if (is_mem(path)) {
        mem_t *m = mem_find(path);
        if (!m) return -ENOENT;
        st->st_mode = S_IFREG | 0644; st->st_nlink = 1; st->st_size = m->len;
        st->st_mtimespec = st->st_atimespec = st->st_ctimespec = m->mt;
        return 0;
    }
    ent_t e;
    int rc = resolve(path, &e);
    if (rc) return rc;
    st->st_mtime = st->st_atime = st->st_ctime = e.mtime ? e.mtime : time(NULL);
    if (e.dir) { st->st_mode = S_IFDIR | 0755; st->st_nlink = 2; if (names_changed.tv_sec) st->st_ctimespec = names_changed; }
    else { st->st_mode = S_IFREG | 0644; st->st_nlink = 1; st->st_size = e.size; }
    return 0;
}

static int x_readdir(const char *path, void *buf, fuse_fill_dir_t fill, off_t off, struct fuse_file_info *fi) {
    (void)off; (void)fi;
    ent_t e;
    int rc = resolve(path, &e);
    if (rc) return rc;
    if (!e.dir) return -ENOTDIR;
    dircache_t *c = list_dir(e.id);
    if (!c) return -EIO;
    fill(buf, ".", NULL, 0); fill(buf, "..", NULL, 0);
    for (int i = 0; i < c->n; i++) fill(buf, c->e[i].name, NULL, 0);
    return 0;
}

static fh_t *new_fh(void) { fh_t *h = calloc(1, sizeof *h); if (h) h->tmp = -1; return h; }
static void free_fh(fh_t *h) {
    if (h->mem) { h->mem->open--; if (h->mem->unlinked && !h->mem->open) { h->mem->unlinked = 0; mem_drop(h->mem); } }
    if (h->tmp >= 0) {
        for (fh_t **p = &tmp_handles; *p; p = &(*p)->next) if (*p == h) { *p = h->next; break; }
        close(h->tmp); unlink(h->tmppath);
    }
    free(h);
}

static int x_open(const char *path, struct fuse_file_info *fi) {
    int wr = (fi->flags & O_ACCMODE) != O_RDONLY;
    fh_t *h = new_fh();
    if (!h) return -ENOMEM;
    if (is_mem(path)) {
        mem_t *m = mem_find(path);
        if (!m) { free(h); return -ENOENT; }
        if (fi->flags & O_TRUNC) { free(m->data); m->data = NULL; m->len = 0; mem_touch(m); }
        m->open++; h->mem = m;
        fi->fh = (uint64_t)(uintptr_t)h;
        return 0;
    }
    ent_t e;
    int rc = resolve(path, &e);
    if (!rc && e.dir) rc = -EISDIR;
    if (!rc && wr && readonly) rc = -EROFS;
    if (rc) { free(h); return rc; }
    h->id = e.id; h->gen = gen;
    if (wr) {   // edit a local copy, store on flush
        if ((h->tmp = make_tmp(h->tmppath, sizeof h->tmppath)) < 0) { rc = h->tmp; h->tmp = -1; free(h); return rc; }
        if (fi->flags & O_TRUNC) h->dirty = 1;
        else if (e.size && LIBMTP_Get_File_To_File_Descriptor(dev, e.id, h->tmp, NULL, NULL)) { note_error("download"); free_fh(h); return -EIO; }
        h->next = tmp_handles; tmp_handles = h;
    }
    fi->fh = (uint64_t)(uintptr_t)h;
    return 0;
}

static int x_read(const char *path, char *buf, size_t size, off_t off, struct fuse_file_info *fi) {
    fh_t *h = (fh_t *)(uintptr_t)fi->fh;
    if (h->mem) {
        if ((size_t)off >= h->mem->len) return 0;
        size_t n = h->mem->len - off < size ? h->mem->len - off : size;
        memcpy(buf, h->mem->data + off, n);
        return (int)n;
    }
    if (h->tmp >= 0) { ssize_t n = pread(h->tmp, buf, size, off); return n < 0 ? -errno : (int)n; }
    if (!have_dev()) return -EIO;
    if (h->gen != gen) {   // session changed since open: object ids may differ, look the file up again
        ent_t e; int rc = resolve(path, &e);
        if (rc) return rc;
        h->id = e.id; h->gen = gen;
    }
    unsigned char *data = NULL; uint32_t got = 0;
    if (LIBMTP_GetPartialObject(dev, h->id, off, size, &data, &got)) { note_error("read"); return -EIO; }
    if (got > size) got = size;   // never trust the device with our buffer size
    if (got) memcpy(buf, data, got);
    free(data);
    return (int)got;
}

static int x_write(const char *path, const char *buf, size_t size, off_t off, struct fuse_file_info *fi) {
    (void)path;
    fh_t *h = (fh_t *)(uintptr_t)fi->fh;
    if (h->mem) {
        mem_t *m = h->mem;
        if ((size_t)off + size > MAX_AD) return -EFBIG;
        if ((size_t)off + size > m->len) {
            char *nd = realloc(m->data, off + size);
            if (!nd) return -ENOMEM;
            if ((size_t)off > m->len) memset(nd + m->len, 0, off - m->len);
            m->data = nd; m->len = off + size;
        }
        memcpy(m->data + off, buf, size);
        mem_touch(m);
        return (int)size;
    }
    if (h->tmp < 0) return -EBADF;
    h->dirty = 1;
    ssize_t n = pwrite(h->tmp, buf, size, off);
    return n < 0 ? -errno : (int)n;
}

static int x_flush(const char *path, struct fuse_file_info *fi) {
    fh_t *h = (fh_t *)(uintptr_t)fi->fh;
    if (h->mem || h->tmp < 0 || !h->dirty) return 0;
    uint32_t nid;
    int rc = store(path, h->tmp, &nid);
    if (rc) return rc;   // data is in ~/kmtpfs-recovered; handle stays dirty for a retry at release
    h->id = nid; h->gen = gen; h->dirty = 0;
    return 0;
}

static int x_release(const char *path, struct fuse_file_info *fi) {
    fh_t *h = (fh_t *)(uintptr_t)fi->fh;
    if (h->tmp >= 0 && h->dirty && x_flush(path, fi)) fprintf(stderr, "kmtpfs: %s was NOT stored\n", path);
    free_fh(h);
    return 0;
}

static int x_create(const char *path, mode_t mode, struct fuse_file_info *fi) {
    (void)mode;
    if (in_junk_dir(path)) return -EPERM;
    fh_t *h = new_fh();
    if (!h) return -ENOMEM;
    if (is_mem(path)) {
        mem_t *m = mem_find(path); if (!m && (m = mem_new(path))) cache_flush();
        if (!m) { free(h); return -ENOSPC; }
        free(m->data); m->data = NULL; m->len = 0; m->open++; h->mem = m; mem_touch(m);
        fi->fh = (uint64_t)(uintptr_t)h;
        return 0;
    }
    if (readonly) { free(h); return -EROFS; }
    int rc;
    if ((h->tmp = make_tmp(h->tmppath, sizeof h->tmppath)) < 0) { rc = h->tmp; h->tmp = -1; free(h); return rc; }
    // The NFS layer stats the file right after create: make an empty file exist on the device now.
    ent_t ex;
    if (!resolve(path, &ex)) {   // create on an existing file = open with O_TRUNC (what `echo > file` does over NFS)
        if (ex.dir) { free_fh(h); return -EISDIR; }
        h->id = ex.id; h->dirty = 1;
    } else if ((rc = store(path, h->tmp, &h->id))) { free_fh(h); return rc; }
    h->gen = gen;
    h->next = tmp_handles; tmp_handles = h;
    fi->fh = (uint64_t)(uintptr_t)h;
    return 0;
}

static int truncate_path(const char *path, off_t size) {
    if (is_mem(path)) { mem_t *m = mem_find(path); if (m && (size_t)size < m->len) { m->len = size; mem_touch(m); } return 0; }
    if (readonly) return -EROFS;
    ent_t e; int rc = resolve(path, &e);
    if (rc) return rc;
    if (e.dir) return -EISDIR;
    // NFS clients truncate by path while a writer holds the old content in its local copy (open without O_TRUNC)
    int hit = 0;
    for (fh_t *h = tmp_handles; h; h = h->next)
        if (h->id == e.id && h->gen == gen) { if (ftruncate(h->tmp, size)) return -errno; h->dirty = 1; hit = 1; }
    if (hit) return 0;   // stored when the handle flushes
    if ((uint64_t)size == e.size) return 0;
    char tp[1024]; int fd = make_tmp(tp, sizeof tp);
    if (fd < 0) return fd;
    if (size && e.size && LIBMTP_Get_File_To_File_Descriptor(dev, e.id, fd, NULL, NULL)) { note_error("download"); rc = -EIO; }
    if (!rc && ftruncate(fd, size)) rc = -errno;
    if (!rc) rc = store(path, fd, NULL);
    close(fd); unlink(tp);
    return rc;
}
static int x_truncate(const char *path, off_t size) { return truncate_path(path, size); }
static int x_ftruncate(const char *path, off_t size, struct fuse_file_info *fi) {
    fh_t *h = (fh_t *)(uintptr_t)fi->fh;
    if (h->mem) return truncate_path(path, size);
    if (h->tmp < 0) return -EBADF;
    h->dirty = 1;
    return ftruncate(h->tmp, size) ? -errno : 0;
}

static int x_unlink(const char *path) {
    if (is_mem(path)) { mem_t *m = mem_find(path); if (!m) return -ENOENT; mem_drop(m); cache_flush(); return 0; }
    if (readonly) return -EROFS;
    ent_t e; int rc = resolve(path, &e);
    if (rc) return rc;
    if (e.dir) return -EISDIR;
    rc = LIBMTP_Delete_Object(dev, e.id) ? -EIO : 0;
    if (rc) note_error("delete");
    cache_flush();
    return rc;
}

static int x_rmdir(const char *path) {
    if (readonly) return -EROFS;
    ent_t e; int rc = resolve(path, &e);
    if (rc) return rc;
    if (!e.dir || e.id == ROOT) return e.dir ? -EBUSY : -ENOTDIR;
    dircache_t *c = list_dir(e.id);
    if (!c) return -EIO;
    if (c->n) return -ENOTEMPTY;
    if (LIBMTP_Delete_Object(dev, e.id)) {
        // an "empty" folder may still hold hidden ghost objects; they cannot be removed over MTP: report it plainly
        note_error("rmdir");
        cache_flush();
        return -EBUSY;
    }
    cache_flush();
    return 0;
}

static int x_mkdir(const char *path, mode_t mode) {
    (void)mode;
    if (readonly) return -EROFS;
    if (is_junk_dir(base_of(path)) || is_mem(path)) return -EPERM;   // Finder/Spotlight droppings stay off the Kindle
    ent_t e;
    if (!resolve(path, &e)) return -EEXIST;
    uint32_t parent; char *base;
    int rc = resolve_parent(path, &parent, &base);
    if (rc) return rc;
    uint32_t id = LIBMTP_Create_Folder(dev, base, parent == ROOT ? 0 : parent, sid);
    free(base);
    if (!id) note_error("mkdir");
    cache_flush();
    return id ? 0 : -EIO;
}

static int rename_obj(uint32_t id, const char *name) {
    if (!dev) return -EIO;
    LIBMTP_file_t *f = LIBMTP_Get_Filemetadata(dev, id);
    if (!f) { note_error("rename"); return -EIO; }
    int rc = LIBMTP_Set_File_Name(dev, f, name) ? -EIO : 0;
    if (rc) note_error("rename");
    LIBMTP_destroy_file_t(f);
    return rc;
}

static int x_rename(const char *from, const char *to) {
    if (readonly) return -EROFS;
    if (!strcmp(from, to)) return 0;
    if (is_mem(from)) {   // sidecars: follow the rename in RAM, or drop if the target is a real name
        mem_t *m = mem_find(from);
        if (!m) return -ENOENT;
        cache_flush();
        if (!is_mem(to)) { mem_drop(m); return 0; }
        char *np = nfc(to); mem_t *old = mem_find(to);
        if (!np) return -ENOMEM;
        if (old == m) { free(np); return 0; }   // same sidecar, other Unicode form of its name
        if (old) mem_drop(old);
        free(m->path); m->path = np;
        return 0;
    }
    if (is_mem(to) || in_junk_dir(to)) return -EPERM;
    ent_t e, old;
    int rc = resolve(from, &e);
    if (rc) return rc;
    uint32_t p1, p2; char *b1, *b2;
    if ((rc = resolve_parent(from, &p1, &b1))) return rc;
    if ((rc = resolve_parent(to, &p2, &b2))) { free(b1); return rc; }
    if (p1 != p2) { rc = -EXDEV; goto out; }   // MTP move between folders is not wired up; checked BEFORE touching the target
    int has_old = !resolve(to, &old);
    if (has_old && old.id == e.id) { rc = rename_obj(e.id, b2); goto out; }   // same file, other Unicode form of its name
    if (has_old) {
        if (old.dir || e.dir) { rc = (old.dir && e.dir) ? -ENOTEMPTY : (old.dir ? -EISDIR : -ENOTDIR); goto out; }
        // file over file: park the source under a temp name, delete the target, then finish; undo on failure
        char tmpn[300]; snprintf(tmpn, sizeof tmpn, "kmtpfs-tmp-%s", b1);   // keep the extension: the Kindle rejects renames that change it
        if ((rc = rename_obj(e.id, tmpn))) goto out;
        if (LIBMTP_Delete_Object(dev, old.id)) { note_error("delete"); rename_obj(e.id, b1); rc = -EIO; goto out; }
        if ((rc = rename_obj(e.id, b2))) { fprintf(stderr, "kmtpfs: %s left as %s\n", from, tmpn); goto out; }
    } else if ((rc = rename_obj(e.id, b2))) goto out;
out:
    free(b1); free(b2);
    cache_flush();
    return rc;
}

static int x_statfs(const char *path, struct statvfs *sv) {
    (void)path;
    memset(sv, 0, sizeof *sv);
    static time_t last;
    if (have_dev()) {
        time_t now = time(NULL);
        if (now - last > 5) { LIBMTP_Get_Storage(dev, LIBMTP_STORAGE_SORTBY_NOTSORTED); last = now; }
        LIBMTP_devicestorage_t *s = dev->storage;
        if (s) { sv->f_bsize = sv->f_frsize = 4096; sv->f_blocks = s->MaxCapacity / 4096; sv->f_bfree = sv->f_bavail = s->FreeSpaceInBytes / 4096; }
    }
    return 0;
}

// Locking wrappers
#define W(ret, name, decl, call) \
    static ret k_##name decl { pthread_mutex_lock(&big); last_op = time(NULL); ret r = x_##name call; pthread_mutex_unlock(&big); return r; }
W(int, getattr,  (const char *p, struct stat *st), (p, st))
W(int, readdir,  (const char *p, void *b, fuse_fill_dir_t f, off_t o, struct fuse_file_info *fi), (p, b, f, o, fi))
W(int, open,     (const char *p, struct fuse_file_info *fi), (p, fi))
W(int, read,     (const char *p, char *b, size_t s, off_t o, struct fuse_file_info *fi), (p, b, s, o, fi))
W(int, write,    (const char *p, const char *b, size_t s, off_t o, struct fuse_file_info *fi), (p, b, s, o, fi))
W(int, flush,    (const char *p, struct fuse_file_info *fi), (p, fi))
W(int, release,  (const char *p, struct fuse_file_info *fi), (p, fi))
W(int, create,   (const char *p, mode_t m, struct fuse_file_info *fi), (p, m, fi))
W(int, truncate, (const char *p, off_t s), (p, s))
W(int, ftruncate,(const char *p, off_t s, struct fuse_file_info *fi), (p, s, fi))
W(int, unlink,   (const char *p), (p))
W(int, rmdir,    (const char *p), (p))
W(int, mkdir,    (const char *p, mode_t m), (p, m))
W(int, rename,   (const char *a, const char *b), (a, b))
W(int, statfs,   (const char *p, struct statvfs *sv), (p, sv))

// MTP has no permissions, times or xattrs: accept and drop (macOS tools expect these calls to succeed).
// Without FUSE-T's namedattr option these xattr calls never come: the kernel keeps xattrs in ._ files
// (RAM sidecars above). Never turn namedattr on: copying a quarantined file then panicked macOS 27.2.
static int k_setxattr(const char *p, const char *n, const char *v, size_t sz, int fl, uint32_t pos) { (void)p; (void)n; (void)v; (void)sz; (void)fl; (void)pos; return 0; }
static int k_getxattr(const char *p, const char *n, char *v, size_t sz, uint32_t pos) { (void)p; (void)n; (void)v; (void)sz; (void)pos; return -ENOATTR; }
static int k_listxattr(const char *p, char *l, size_t sz) { (void)p; (void)l; (void)sz; return 0; }
static int k_chown(const char *p, uid_t u, gid_t g) { (void)p; (void)u; (void)g; return 0; }
static int k_utimens(const char *p, const struct timespec ts[2]) { (void)p; (void)ts; return 0; }
static int k_chmod(const char *p, mode_t m) { (void)p; (void)m; return 0; }
// copyfile (cp, Finder) also sets flags and creation/backup times; without these SETATTR fails with ENOSYS
static int k_chflags(const char *p, uint32_t f) { (void)p; (void)f; return 0; }
static int k_settime(const char *p, const struct timespec *tv) { (void)p; (void)tv; return 0; }
static int k_fsync(const char *p, int d, struct fuse_file_info *fi) { (void)p; (void)d; (void)fi; return 0; }   // data is stored at flush

static struct fuse_operations ops = {
    .getattr = k_getattr, .readdir = k_readdir, .open = k_open, .read = k_read, .write = k_write,
    .flush = k_flush, .fsync = k_fsync, .release = k_release, .create = k_create, .truncate = k_truncate, .ftruncate = k_ftruncate,
    .utimens = k_utimens, .chmod = k_chmod, .chown = k_chown,
    .chflags = k_chflags, .setcrtime = k_settime, .setbkuptime = k_settime, .setchgtime = k_settime,
    .setxattr = k_setxattr, .getxattr = k_getxattr, .listxattr = k_listxattr,
    .unlink = k_unlink, .rmdir = k_rmdir, .mkdir = k_mkdir, .rename = k_rename, .statfs = k_statfs,
};

// ---------------------------------------------------------------- keep-alive / reconnect thread

static volatile int stopping;

static void *watchdog(void *arg) {
    (void)arg;
    while (!stopping) {
        sleep(5);
        pthread_mutex_lock(&big);
        if (!dev) { if (open_device()) fprintf(stderr, "kmtpfs: Kindle is back, session reopened\n"); }
        else if (time(NULL) - last_op >= PING_IDLE) {   // light request so the Kindle never sees an idle session
            LIBMTP_Clear_Errorstack(dev);
            if (LIBMTP_Get_Storage(dev, LIBMTP_STORAGE_SORTBY_NOTSORTED) < 0) note_error("keep-alive");
            last_op = time(NULL);
        }
        pthread_mutex_unlock(&big);
    }
    return NULL;
}

static int has_ro(int argc, char **argv) {   // "-o ro" / "-oro" / "-o x,ro": only inside -o lists, never a mountpoint called "ro"
    for (int i = 1; i < argc; i++) {
        const char *l = NULL;
        if (!strcmp(argv[i], "-o") && i + 1 < argc) l = argv[i + 1];
        else if (!strncmp(argv[i], "-o", 2)) l = argv[i] + 2;
        if (!l) continue;
        char *d = strdup(l), *s = NULL;
        for (char *t = d ? strtok_r(d, ",", &s) : NULL; t; t = strtok_r(NULL, ",", &s)) if (!strcmp(t, "ro")) { free(d); return 1; }
        free(d);
    }
    return 0;
}

static void on_sigpipe(int s) { (void)s; }   // writes to a closed socket then just fail with EPIPE

int main(int argc, char **argv) {
    const char *v;
    if ((v = getenv("KMTPFS_VID"))) vid = (int)strtol(v, NULL, 16);
    if ((v = getenv("KMTPFS_PID"))) pid = (int)strtol(v, NULL, 16);
    trace = getenv("KMTPFS_TRACE") != NULL;
    readonly = has_ro(argc, argv);
    LIBMTP_Init();
    if (!open_device()) {
        fprintf(stderr, "kmtpfs: no Kindle (USB %04x:%04x) found or it could not be opened.\n"
                        "        Plug it in, unlock it, and quit apps that grab MTP (Android File Transfer, OpenMTP, browsers).\n", vid, pid);
        return 1;
    }
    char *nargv[64]; int n = 0;
    for (int i = 0; i < argc && n < 58; i++) nargv[n++] = argv[i];
    // -s: single thread. volname = volume name, location = server name Finder shows (FUSE-T default "fuse-t").
    // No noappledouble: the kernel stores xattrs (com.apple.quarantine on every copy of a downloaded file) in ._
    // files, kept in RAM here. If it cannot, the copy aborts with EPERM and leaves a 0-byte file.
    nargv[n++] = "-f"; nargv[n++] = "-s"; nargv[n++] = "-o"; nargv[n++] = "volname=Kindle,location=Kindle";
    // On unmount (Finder eject) FUSE-T closes its socket; without this the next write kills us with SIGPIPE
    // before the MTP session is closed below. A no-op handler, not SIG_IGN: libfuse's signal teardown resets
    // SIG_IGN to the default action but leaves a handler it did not install alone.
    struct sigaction sa = { 0 };
    sa.sa_handler = on_sigpipe;
    sigaction(SIGPIPE, &sa, NULL);
    pthread_t wd;
    pthread_create(&wd, NULL, watchdog, NULL);
    int rc = fuse_main(n, nargv, &ops, NULL);
    stopping = 1;
    pthread_mutex_lock(&big);
    if (dev) LIBMTP_Release_Device(dev);   // only here, on unmount
    dev = NULL;
    pthread_mutex_unlock(&big);
    fprintf(stderr, "kmtpfs: unmounted, MTP session closed\n");
    return rc;
}
