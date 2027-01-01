/* The operating-system sandbox: at startup, the whole process (and every
   program it starts) is restricted to what was granted, so code that is
   outside Limen's own checks (C called through `foreign`, or a bug in the
   runtime) cannot reach past the grants either. Shared by the native runtime
   (compiled into every program, see w_init) and the interpreter (ffi_stubs.c).

   What the kernel enforces, from the grants:
   - files: writing only under the Fs directory (unless it is read-only), and
     with Exec, the temporary directory (Exec keeps a child's stderr there);
     reading file contents only under the Fs directory, the temporary
     directory with Exec, and system locations (libraries, /etc,
     certificates, devices, and the time zone database a Clock reads:
     /usr/share/zoneinfo, which on macOS is /private/var/db/timezone);
   - network: none at all unless Net or Listen is granted, and that includes
     Unix sockets, which reach other programs (Linux allows socketpair);
     TCP and UDP only by the ports the entries name, those of Net to reach
     and those of Listen to bind, and not by host: an entry without a port
     opens them all, as a `/udp` one of Listen does for sending (it answers
     any port), and as Exec does for TCP, since a program it starts reaches
     hosts of its own. Linux checks TCP from 6.7 on and UDP from 7.2 on, and
     then any program with Net or Listen may also reach port 53, since the C
     library looks names up itself;
   - signals: only to this process, and with Exec to the programs it starts;
   - /proc (Linux): only this process's own entries, unless Exec is granted;
   - programs: starting another program only if Exec is granted, and then
     (unless it is granted `*`) only the granted programs' files and programs
     in system locations, never one the program could have written under the
     Fs or temporary directory, even when that directory is inside a system
     location (on Linux that whole system location then stops starting
     programs) or holds one (`fs=/`): there only the OS's own program
     directories still start programs, when this process cannot act as root
     and no one but root can change them, the directories above them or
     anything inside them (see w_sb_sealed). A program started through Exec
     inherits the same restrictions; it may also list (not read) the
     directories above the current one, as shells do.
   macOS also refuses Apple events and LaunchServices opens, so the process
   cannot have another application act for it. It still reaches the system's
   Mach services, as every process does; seccomp on Linux refuses x32 system
   calls and io_uring without Net/Listen.
   What stays in Limen, not the kernel: which hosts Net and
   Listen allow, which of the programs in system locations Exec allows and with
   which arguments, which environment variables Env shows,
   Fs's refusal of `..` and absolute paths (the kernel only sees the result).

   iOS shuts in every app itself, and the runtime adds nothing there.
   macOS: a sandbox profile (sandbox_init). Linux: Landlock for files (kernel
   5.13 or later) and seccomp for network, exec and signals; the Linux
   code is tested in a container (dev/linux/run.sh). Elsewhere, or on a Linux kernel without Landlock, files are not
   restricted by the kernel.

   w_sandbox_enter returns 0 when restrictions are in place, 1 when this
   system has no sandbox, -1 with a message in err when it failed. Must be
   called while the process has a single thread. w_sandbox_gaps then says what
   the kernel is too old to refuse. */
/* first in every program (the runtime follows it), so before any header */
#if (defined(LIMEN_WASM) || defined(LIMEN_BOARD)) && !defined(LIMEN_ONE)   /* before limen_rt.h, which says what it means */
#define LIMEN_ONE
#endif
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif
/* an app on a phone or in its simulator, not iOS's frameworks on a Mac */
#if defined(__APPLE__) && TARGET_OS_IOS && !TARGET_OS_MACCATALYST
#define LIMEN_IOS 1
#else
#define LIMEN_IOS 0
#endif
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <fcntl.h>
#include <dirent.h>
#include <limits.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <pthread.h>
#if defined(__linux__)
#include <sys/syscall.h>
#endif

/* Out of memory: the runtime's message (w_oom), for code that runs before
   it or in the interpreter. */
__attribute__((noreturn)) static void w_sb_oom(void) { fputs("panic: out of memory\n", stderr); exit(1); }
static void *w_sb_alloc(size_t n) { void *p = malloc(n ? n : 1); if (!p) w_sb_oom(); return p; }
static char *w_sb_strndup(const char *s, size_t n) { char *p = strndup(s, n); if (!p) w_sb_oom(); return p; }

/* A directory granted by a name of its own: `dir` is its real path. */
typedef struct { char *name, *dir; int ro; } WFolder;
/* TCP or UDP ports the grants name: all of them when `any`. */
typedef struct { int any; int n; const int *ports; } WPorts;
typedef struct {
  const char *fs_root; /* realpath of the Fs grant, or NULL */
  int fs_ro;
  int net;             /* Net or Listen granted */
  int exec;            /* Exec granted */
  const char *exec_progs; /* the programs it names, one per line (`*` for any), or NULL */
  WPorts tcp_out;      /* with net: the ports TCP may connect to */
  WPorts tcp_in;       /* with net: the ports TCP may be bound to */
  WPorts udp_out;      /* with net: the ports UDP may be sent to */
  WPorts udp_in;       /* with net: the ports UDP may be bound to */
  int ui;              /* the program shows windows (the ui module) */
  const WFolder *folders; /* more directories */
  int nfolders;
  int picks;           /* the user may add folders while it runs (w_sandbox_widen); never with exec */
  const char *becomes; /* without exec: the one program that may take this process's place, or NULL */
} WSandboxSpec;

/* The programs Exec may start, as files: each granted name resolved as
   Exec resolves it (a name without `/` through PATH) to its real path.
   NULL when `*` is granted: any program. Free with w_sb_free_progs. */
static char **w_sb_progs(const WSandboxSpec *s, int *any) {
  *any = 0;
  if (!s->exec_progs) { *any = 1; return NULL; }
  size_t n = 1;
  for (const char *c = s->exec_progs; *c; c++) if (*c == '\n') n++;
  char **out = (char **)calloc(n + 1, sizeof(char *));
  if (!out) w_sb_oom();
  size_t k = 0;
  const char *p = s->exec_progs;
  while (*p || p == s->exec_progs) {
    const char *nl = strchr(p, '\n');
    size_t len = nl ? (size_t)(nl - p) : strlen(p);
    char *name = w_sb_strndup(p, len);
    if (strcmp(name, "*") == 0) { *any = 1; free(name); for (size_t i = 0; i < k; i++) free(out[i]); free(out); return NULL; }
    char *real = NULL;
    if (strchr(name, '/')) real = realpath(name, NULL);
    else if (name[0]) {
      const char *path = getenv("PATH");
      if (!path || !path[0]) path = "/usr/bin:/bin";
      for (const char *d = path; !real;) {
        const char *colon = strchr(d, ':');
        size_t dn = colon ? (size_t)(colon - d) : strlen(d);
        char buf[4096];
        if (snprintf(buf, sizeof buf, "%.*s/%s", (int)dn, dn ? d : ".", name) < (int)sizeof buf && access(buf, X_OK) == 0) real = realpath(buf, NULL);
        if (!colon) break;
        d = colon + 1;
      }
    }
    free(name);
    if (real) out[k++] = real;
    if (!nl) break;
    p = nl + 1;
  }
  return out;
}
static void w_sb_free_progs(char **ps) { if (ps) { for (char **p = ps; *p; p++) free(*p); free(ps); } }

/* a directory's real path, or NULL; free() it */
static char *w_sb_real(const char *p) { return p && p[0] ? realpath(p, NULL) : NULL; }

/* The developer directory the C compiler comes from: DEVELOPER_DIR, else
   where xcode-select points (/var/db/xcode_select_link). Xcode can be
   installed under any name (Xcode_16.4.app, Xcode-beta.app), and xcrun and
   clang read their own libraries from it, so it is read and run from as
   /Applications/Xcode.app is: the app bundle it is in, or itself when it
   is under /Library/Developer (the Command Line Tools). Anywhere else (a
   home directory, say) adds nothing. NULL when there is none. */
#if defined(__APPLE__)
static int w_sb_within(const char *a, const char *dir);
static char *w_sb_devdir(void) {
  const char *d = getenv("DEVELOPER_DIR");
  char link[PATH_MAX];
  if (!d || !d[0]) {
    ssize_t n = readlink("/var/db/xcode_select_link", link, sizeof link - 1);
    if (n <= 0) return NULL;
    link[n] = 0;
    d = link;
  }
  char *r = w_sb_real(d);
  if (!r || strcmp(r, "/") == 0) { free(r); return NULL; }
  char *app = strstr(r, ".app/");
  if (app) { app[4] = 0; return r; }
  if (w_sb_within(r, "/Library/Developer")) return r;
  free(r);
  return NULL;
}
#endif

static char *w_sb_tmpdir(void) {
  const char *t = getenv("TMPDIR");
#if defined(__APPLE__)
  /* without TMPDIR, macOS's tools (xcrun, clang) use the user's own
     temporary directory, not /tmp */
  char user[PATH_MAX];
  if ((!t || !t[0]) && confstr(_CS_DARWIN_USER_TEMP_DIR, user, sizeof user) > 0) t = user;
#endif
  char *r = w_sb_real(t && t[0] ? t : "/tmp");
  if (r) {
    size_t n = strlen(r);
    while (n > 1 && r[n - 1] == '/') r[--n] = 0;
  }
  return r;
}

/* whether the real path a is dir or lies inside it */
static int w_sb_within(const char *a, const char *dir) {
  if (!a || !dir) return 0;
  size_t n = strlen(dir);
  return strncmp(a, dir, n) == 0 && (a[n] == 0 || a[n] == '/' || (n == 1 && dir[0] == '/'));
}

#ifndef LIMEN_ONE /* WebAssembly and a microcontroller have no users, set-user-ID or other programs, and the empty sandbox below */
/* System directories that start programs even inside a writable Fs
   directory (`fs=/`, say), since nothing this process does can change
   them: the OS's own, for a process that is not root and cannot write what
   it does not own.

   A directory is sealed only when no one but root can change what lies at
   its path: it and every directory above it up to `/` (on the path as named,
   where a symbolic link must be root's too, and on its real path) are owned
   by root, writable by neither group nor others, and not writable by this
   process (an ACL could allow that). When a writable directory holds it,
   the program could also write anything inside it that is writable, so then,
   unless its file system is mounted read-only, everything inside it is
   checked the same way (files, directories and links, without following
   links or leaving its file system), up to W_SB_WALK_MAX entries. Whatever
   cannot be checked is not sealed. */
#ifndef W_SB_WALK_MAX
#define W_SB_WALK_MAX 50000
#endif

/* whether this process is root or can act as root on files: write, chmod
   or chown what it does not own. Linux: any root uid, or the capabilities
   that get past file permissions in its permitted set (from which it can
   raise them); unknown counts as privileged */
static int w_sb_privileged(void) {
  if (getuid() == 0 || geteuid() == 0) return 1;
  /* started set-user-ID or set-group-ID, or running with ids that differ:
     a saved id may be root's (macOS has no portable way to read it) */
  if (getuid() != geteuid() || getgid() != getegid()) return 1;
#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
  if (issetugid()) return 1;
#endif
#if defined(__linux__)
  uid_t r, e, sv;
  if (getresuid(&r, &e, &sv) != 0 || sv == 0 || r != e || e != sv) return 1;
  gid_t gr, ge, gs;
  if (getresgid(&gr, &ge, &gs) != 0 || gr != ge || ge != gs) return 1;
  FILE *f = fopen("/proc/self/status", "r");
  if (!f) return 1;
  char line[256];
  int found = 0;
  unsigned long long prm = 0;
  while (fgets(line, sizeof line, f)) {
    if (strncmp(line, "CapPrm:", 7) == 0) {
      char *end;
      errno = 0;
      prm = strtoull(line + 7, &end, 16);
      found = errno == 0 && end != line + 7;
      break;
    }
  }
  fclose(f);
  /* any permitted capability counts: many of them lead to the others
     (CAP_SETUID, CAP_SETPCAP, CAP_SYS_PTRACE, ...) */
  if (!found || prm != 0) return 1;
#endif
  return 0;
}

/* an entry (as lstat saw it) that only root can change: root's, and for
   anything but a symbolic link, writable by neither group nor others nor
   this process */
static int w_sb_root_only(int dfd, const char *name, const struct stat *st) {
  if (st->st_uid != 0) return 0;
  if (S_ISLNK(st->st_mode)) return 1;
  if (st->st_mode & 022) return 0;
  if (faccessat(dfd, name, W_OK, AT_EACCESS) == 0) return 0;
  return errno == EACCES || errno == EROFS || errno == EPERM;
}

/* whether the absolute path p and every directory above it are root-only;
   p must be a directory or a symbolic link */
static int w_sb_chain(const char *p) {
  char buf[PATH_MAX];
  size_t n = p ? strlen(p) : 0;
  if (n == 0 || p[0] != '/' || n >= sizeof buf) return 0;
  memcpy(buf, p, n + 1);
  struct stat st;
  if (lstat("/", &st) != 0 || !w_sb_root_only(AT_FDCWD, "/", &st)) return 0;
  for (size_t i = 1; i <= n; i++) {
    if ((buf[i] != '/' && buf[i] != 0) || buf[i - 1] == '/') continue;
    char c = buf[i];
    buf[i] = 0;
    int ok = lstat(buf, &st) == 0 && (S_ISDIR(st.st_mode) || S_ISLNK(st.st_mode)) && w_sb_root_only(AT_FDCWD, buf, &st);
    buf[i] = c;
    if (!ok) return 0;
  }
  return 1;
}

/* everything inside the open directory dfd (closed here) root-only, on
   device dev; budget counts entries down */
static int w_sb_walk(int dfd, dev_t dev, long *budget, int depth) {
  DIR *d = fdopendir(dfd);
  if (!d) { close(dfd); return 0; }
  int ok = 1;
  for (;;) {
    errno = 0;
    struct dirent *e = readdir(d);
    if (!e) { if (errno) ok = 0; break; }
    if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) continue;
    struct stat st;
    if (--*budget < 0 || fstatat(dirfd(d), e->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0 || st.st_dev != dev ||
        !w_sb_root_only(dirfd(d), e->d_name, &st)) { ok = 0; break; }
    if (S_ISDIR(st.st_mode)) {
      int c = depth < 64 ? openat(dirfd(d), e->d_name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) : -1;
      if (c < 0 || !w_sb_walk(c, dev, budget, depth + 1)) { ok = 0; break; }
    }
  }
  closedir(d);
  return ok;
}

/* whether nothing inside the real directory p can change but by root:
   on macOS, it lies on the read-only sealed system volume, which this
   process cannot remount; otherwise everything inside it is root-only (on
   Linux a read-only mount proves nothing: it can be a bind mount of a
   writable directory, so the tree is always walked) */
static int w_sb_tree(const char *p) {
  int fd = open(p, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
  struct stat st;
  struct statvfs vfs;
  if (fd < 0) return 0;
  if (fstat(fd, &st) != 0 || fstatvfs(fd, &vfs) != 0) { close(fd); return 0; }
#if defined(__APPLE__)
  if (vfs.f_flag & ST_RDONLY) { close(fd); return 1; }
#endif
  long budget = W_SB_WALK_MAX;
  return w_sb_walk(fd, st.st_dev, &budget, 0);
}

/* The real paths of the directories this process can write (free with
   w_sb_free_rw): the Fs directory and the folders that are not read-only, and
   with Exec the temporary directory, which comes first. Any may be NULL. */
static char **w_sb_rw(const WSandboxSpec *s, int *n) {
  char **rw = (char **)calloc((size_t)s->nfolders + 2, sizeof(char *));
  if (!rw) w_sb_oom();
  *n = 0;
  rw[(*n)++] = s->exec ? w_sb_tmpdir() : NULL;
  rw[(*n)++] = s->fs_ro ? NULL : w_sb_real(s->fs_root);
  for (int i = 0; i < s->nfolders; i++) if (!s->folders[i].ro) rw[(*n)++] = w_sb_real(s->folders[i].dir);
  return rw;
}
static void w_sb_free_rw(char **rw, int n) { for (int i = 0; i < n; i++) free(rw[i]); free(rw); }

/* Returns the sealed directory's real path (free it), or NULL. rw: from
   w_sb_rw. */
static char *w_sb_sealed(const char *dir, char *const *rw, int n) {
  if (w_sb_privileged() || !w_sb_chain(dir)) return NULL;
  char *real = w_sb_real(dir);
  struct stat st;
  int bad = !real || !w_sb_chain(real) || lstat(real, &st) != 0 || !S_ISDIR(st.st_mode), inside = 0;
  for (int i = 0; !bad && i < n; i++) {
    bad = w_sb_within(rw[i], real);
    inside |= w_sb_within(real, rw[i]);
  }
  if (bad || (inside && !w_sb_tree(real))) {
    free(real);
    return NULL;
  }
  return real;
}
#endif /* !LIMEN_ONE */

#if defined(__APPLE__) && !LIMEN_IOS

int sandbox_init(const char *profile, uint64_t flags, char **errorbuf);
void sandbox_free_error(char *errorbuf);

/* Compiling a profile takes libsandbox ~5 ms however short the profile is,
   at every start; applying compiled bytecode takes ~0.1 ms. So the bytecode
   is kept, in a cache of this user's (W_SB_CACHE below the user's cache
   directory, not group or world writable, files owned by this user), one
   file per profile: the macOS build, the profile's whole text, then its
   bytecode. A file is used only when the build and the text are the same as
   this start's, so a cached profile is always the one sandbox_init would have
   compiled. Every profile denies writing to the cache and renaming the
   directories above it, so no sandboxed
   program (or program it starts) can change another's restrictions; a
   process of this user outside any sandbox could, as it could change the
   program itself.
   Compiling and applying separately takes libsandbox's private functions
   (the ones Chromium's sandbox uses), looked up at run time: when they are
   missing, or anything about the cache is wrong, the process goes through
   sandbox_init as before. A root or set-user-ID process skips the cache. */
#include <dlfcn.h>
#include <sys/sysctl.h>
#define W_SB_CACHE "limen-sandbox"
#define W_SB_MAGIC "limen sandbox cache 1\n"
#define W_SB_CACHE_MAX 64 /* entries; past that a miss clears the others */
#define W_SB_FILE_MAX (1 << 20)

/* libsandbox's profile is larger than the three fields read here: what
   sandbox_compile_string returns is 48 bytes on macOS 15 and later, and
   sandbox_apply reads past the third field. A profile built here for cached
   bytecode must have that room, zeroed, or macOS 15 refuses it (EFAULT) and
   every start compiles the profile again. */
typedef struct { uint32_t type; const void *data; size_t size; void *reserved[5]; } WSbProfile; /* type 0: bytecode */
typedef WSbProfile *(*WSbCompile)(const char *profile, void *params, char **err);
typedef int (*WSbApply)(WSbProfile *p);
typedef void (*WSbFreeProfile)(WSbProfile *p);

/* the cache directory's real path (free it), created if missing, or NULL
   when it cannot be trusted */
static char *w_sb_cache_dir(void) {
  char base[PATH_MAX];
  if (confstr(_CS_DARWIN_USER_CACHE_DIR, base, sizeof base) == 0) return NULL;
  char *real = realpath(base, NULL);
  if (!real) return NULL;
  size_t n = strlen(real) + sizeof W_SB_CACHE + 2;
  char *dir = (char *)w_sb_alloc(n);
  snprintf(dir, n, "%s%s%s", real, real[strlen(real) - 1] == '/' ? "" : "/", W_SB_CACHE);
  free(real);
  struct stat st;
  if (mkdir(dir, 0700) != 0 && errno != EEXIST) { free(dir); return NULL; }
  if (lstat(dir, &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != geteuid() || (st.st_mode & 077) != 0) {
    free(dir);
    return NULL;
  }
  return dir;
}

/* the cache file's path for this build and profile (free it) */
static char *w_sb_cache_path(const char *dir, const char *build, const char *text) {
  uint64_t h = 0xcbf29ce484222325ULL; /* FNV-1a; the file holds the whole text, which is what is compared */
  for (const char *s = build; *s; s++) h = (h ^ (unsigned char)*s) * 0x100000001b3ULL;
  h = (h ^ 0xff) * 0x100000001b3ULL;
  for (const char *s = text; *s; s++) h = (h ^ (unsigned char)*s) * 0x100000001b3ULL;
  size_t n = strlen(dir) + 24;
  char *p = (char *)w_sb_alloc(n);
  snprintf(p, n, "%s/%016llx", dir, (unsigned long long)h);
  return p;
}

/* the cached bytecode for this build and profile (free it), or NULL */
static char *w_sb_cache_read(const char *path, const char *build, const char *text, size_t *len) {
  int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
  if (fd < 0) return NULL;
  struct stat st;
  char *buf = NULL;
  if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == geteuid() && (st.st_mode & 077) == 0 &&
      st.st_size > 0 && st.st_size <= W_SB_FILE_MAX) {
    size_t n = (size_t)st.st_size, got = 0;
    buf = (char *)w_sb_alloc(n);
    while (got < n) {
      ssize_t r = read(fd, buf + got, n - got);
      if (r <= 0) break;
      got += (size_t)r;
    }
    /* magic, build, NUL, text, NUL, bytecode */
    size_t m = sizeof W_SB_MAGIC - 1, bl = strlen(build) + 1, tl = strlen(text) + 1;
    if (got == n && n > m + bl + tl && memcmp(buf, W_SB_MAGIC, m) == 0 && memcmp(buf + m, build, bl) == 0 &&
        memcmp(buf + m + bl, text, tl) == 0) {
      *len = n - (m + bl + tl);
      memmove(buf, buf + m + bl + tl, *len);
    } else {
      free(buf);
      buf = NULL;
    }
  }
  close(fd);
  return buf;
}

/* stores compiled bytecode, replacing the file whole; past W_SB_CACHE_MAX
   entries the others go first (old macOS builds, old working directories) */
static void w_sb_cache_write(const char *dir, const char *path, const char *build, const char *text, const void *code, size_t len) {
  DIR *d = opendir(dir);
  if (d) {
    int count = 0;
    struct dirent *e;
    while ((e = readdir(d))) count += e->d_name[0] != '.';
    if (count >= W_SB_CACHE_MAX) {
      rewinddir(d);
      while ((e = readdir(d))) if (e->d_name[0] != '.') unlinkat(dirfd(d), e->d_name, 0);
    }
    closedir(d);
  }
  size_t n = strlen(dir) + 16;
  char *tmp = (char *)w_sb_alloc(n);
  snprintf(tmp, n, "%s/.new.XXXXXX", dir);
  int fd = mkstemp(tmp);
  if (fd < 0) { free(tmp); return; }
  int ok = fchmod(fd, 0600) == 0;
  const void *parts[4] = { W_SB_MAGIC, build, text, code };
  size_t lens[4] = { sizeof W_SB_MAGIC - 1, strlen(build) + 1, strlen(text) + 1, len };
  for (int i = 0; i < 4 && ok; i++) {
    for (size_t off = 0; off < lens[i];) {
      ssize_t w = write(fd, (const char *)parts[i] + off, lens[i] - off);
      if (w <= 0) { ok = 0; break; }
      off += (size_t)w;
    }
  }
  if (close(fd) != 0) ok = 0;
  if (!ok || rename(tmp, path) != 0) unlink(tmp);
  free(tmp);
}

/* Applies the profile through the cache: 0 when it is in place, -1 when
   the caller should use sandbox_init (nothing has been applied then). */
static int w_sb_apply_cached(const char *text, const char *dir) {
  if (!dir) return -1;
  /* (sandbox_init is libSystem's; these are only in libsandbox) */
  void *lib = dlopen("/usr/lib/libsandbox.1.dylib", RTLD_LAZY | RTLD_LOCAL);
  if (!lib) return -1;
  WSbCompile compile = (WSbCompile)dlsym(lib, "sandbox_compile_string");
  WSbApply apply = (WSbApply)dlsym(lib, "sandbox_apply");
  WSbFreeProfile free_profile = (WSbFreeProfile)dlsym(lib, "sandbox_free_profile");
  if (!compile || !apply || !free_profile) return -1;
  char build[64];
  size_t bn = sizeof build;
  if (sysctlbyname("kern.osversion", build, &bn, NULL, 0) != 0 || bn == 0 || build[bn - 1] != 0) return -1;
  char *path = w_sb_cache_path(dir, build, text);
  size_t len = 0;
  char *code = w_sb_cache_read(path, build, text, &len);
  if (code) {
    WSbProfile p = { 0, code, len };
    int rc = apply(&p);
    free(code);
    if (rc == 0) { free(path); return 0; }
    unlink(path); /* not this system's bytecode after all: compile it again */
  }
  char *err = NULL;
  WSbProfile *p = compile(text, NULL, &err);
  if (err) sandbox_free_error(err);
  int rc = -1;
  if (p && p->type == 0 && p->data && p->size > 0) {
    /* stored first: once applied, the profile denies writing the cache */
    w_sb_cache_write(dir, path, build, text, p->data, p->size);
    rc = apply(p);
    if (rc != 0) unlink(path);
  }
  if (p) free_profile(p);
  free(path);
  return rc == 0 ? 0 : -1;
}

typedef struct { char *p; size_t len, cap; } WSbBuf;
static void w_sb_put(WSbBuf *b, const char *s) {
  size_t n = strlen(s);
  if (b->len + n + 1 > b->cap) {
    b->cap = (b->len + n + 1) * 2;
    b->p = (char *)realloc(b->p, b->cap);
    if (!b->p) { fputs("panic: out of memory\n", stderr); exit(1); }
  }
  memcpy(b->p + b->len, s, n + 1);
  b->len += n;
}
/* a string literal of the profile language, escaped */
static void w_sb_str(WSbBuf *b, const char *s) {
  w_sb_put(b, "\"");
  for (; *s; s++) {
    char c[3] = { 0, 0, 0 };
    if (*s == '"' || *s == '\\') { c[0] = '\\'; c[1] = *s; } else c[0] = *s;
    w_sb_put(b, c);
  }
  w_sb_put(b, "\"");
}
static void w_sb_subpath(WSbBuf *b, const char *p) { if (p) { w_sb_put(b, " (subpath "); w_sb_str(b, p); w_sb_put(b, ")"); } }

/* rules that allow op on the given ports of proto (tcp or udp), at the end
   (local or remote) the filter names. The profile language has no port 0 (any free port), so
   binding to that takes every port. */
static void w_sb_ports(WSbBuf *b, const char *op, const char *end, const char *proto, const WPorts *p) {
  int any = p->any;
  for (int i = 0; i < p->n; i++) if (p->ports[i] == 0) any = 1;
  char m[96];
  for (int i = 0; i < (any ? 1 : p->n); i++) {
    char port[16] = "";
    if (!any) snprintf(port, sizeof port, " \"*:%d\"", p->ports[i]);
    snprintf(m, sizeof m, "(allow %s (%s %s%s))\n", op, end, proto, port);
    w_sb_put(b, m);
  }
}

/* What the user adds while the program runs: the helper that showed the dialog,
   outside the sandbox, issues a token for the folder (limen_ui_files.h), and
   taking it in here widens the profile's rules by that folder and no other. */
#define W_SB_PICKED " (extension \"com.apple.app-sandbox.read-write\")"
extern int64_t sandbox_extension_consume(const char *token);
static const char *w_sandbox_widen(const char *token) {
  return sandbox_extension_consume(token) >= 0 ? NULL : "the system did not let the program into the folder";
}

static int w_sandbox_enter(const WSandboxSpec *s, char *err, size_t en) {
  char *tmp = s->exec ? w_sb_tmpdir() : NULL;
  /* OpenSSL's trust store may be named by the environment */
  char *cert_file = w_sb_real(getenv("SSL_CERT_FILE"));
  char *cert_dir = w_sb_real(getenv("SSL_CERT_DIR"));
  char *dev = w_sb_devdir();
  /* the user's own temporary directory, where macOS's tools (xcrun, clang)
     keep their files whatever TMPDIR says: written and read as the
     temporary directory is, with Exec, and never started from */
  char *utmp = NULL;
  if (s->exec) {
    char user[PATH_MAX];
    if (confstr(_CS_DARWIN_USER_TEMP_DIR, user, sizeof user) > 0) utmp = w_sb_real(user);
    if (utmp && tmp && strcmp(utmp, tmp) == 0) { free(utmp); utmp = NULL; }
  }
  WSbBuf b = { NULL, 0, 0 };
  w_sb_put(&b, "(version 1)\n(allow default)\n");
  /* writing: the Fs directory (unless read-only), the temp directory with Exec, and devices */
  w_sb_put(&b, "(deny file-write* (require-not (require-any (literal \"/dev/null\") (literal \"/dev/tty\") (literal \"/dev/dtracehelper\") (regex #\"^/dev/fd/\")");
  if (!s->fs_ro) w_sb_subpath(&b, s->fs_root);
  for (int i = 0; i < s->nfolders; i++) if (!s->folders[i].ro) w_sb_subpath(&b, s->folders[i].dir);
  w_sb_subpath(&b, tmp);
  w_sb_subpath(&b, utmp);
  if (s->picks) w_sb_put(&b, W_SB_PICKED);
  w_sb_put(&b, ")))\n");
  /* only the helper outside says what more there is, not the program itself */
  if (s->picks) w_sb_put(&b, "(deny file-issue-extension)\n");
  /* reading contents: system locations, the Fs directory, the temp directory with Exec */
  w_sb_put(&b, "(deny file-read-data (require-not (require-any (literal \"/\")");
  const char *sys[] = { "/usr", "/System", "/Library", "/bin", "/sbin", "/private/etc", "/private/var/db", "/private/var/select",
                        "/dev", "/opt/homebrew", "/opt/local", "/Applications/Xcode.app", NULL };
  for (int i = 0; sys[i]; i++) w_sb_subpath(&b, sys[i]);
  w_sb_subpath(&b, dev);
  w_sb_subpath(&b, s->fs_root);
  for (int i = 0; i < s->nfolders; i++) w_sb_subpath(&b, s->folders[i].dir);
  w_sb_subpath(&b, tmp);
  w_sb_subpath(&b, utmp);
  if (s->picks) w_sb_put(&b, W_SB_PICKED);
  w_sb_subpath(&b, cert_dir);
  if (cert_file) { w_sb_put(&b, " (literal "); w_sb_str(&b, cert_file); w_sb_put(&b, ")"); }
#ifdef LIMEN_TOOL
  /* getcwd, and with it a relative path, reads the working directory itself
     (the names in it, not what they hold) */
  char *here = getcwd(NULL, 0), *at = w_sb_real(here);
  if (at) { w_sb_put(&b, " (literal "); w_sb_str(&b, at); w_sb_put(&b, ")"); }
  free(here); free(at);
#endif
  if (s->exec) {
    /* a started program runs in our directory, and a shell lists the
       directories above it to learn its path: those directories themselves
       (not what is in them) */
    char *cwd = getcwd(NULL, 0);
    char *real = w_sb_real(cwd);
    free(cwd);
    if (real) {
      for (char *q = real + 1;; q++) {
        if (*q == '/' || *q == 0) {
          char c = *q;
          *q = 0;
          w_sb_put(&b, " (literal "); w_sb_str(&b, real); w_sb_put(&b, ")");
          *q = c;
          if (!c) break;
        }
      }
      free(real);
    }
  }
  if (s->becomes) { char *p = w_sb_real(s->becomes); w_sb_subpath(&b, p); free(p); }
  w_sb_put(&b, ")))\n");
  /* no reaching other applications, which have their own authority */
  w_sb_put(&b, "(deny appleevent-send)\n(deny lsopen)\n");
  /* signals: this process, and with Exec the programs it started */
  w_sb_put(&b, "(deny signal)\n(allow signal (target self))\n");
  if (s->exec) w_sb_put(&b, "(allow signal (target children))\n");
  if (!s->net) w_sb_put(&b, "(deny network*)\n");
  else {
    /* by the granted ports; name lookups go through a system service */
    w_sb_put(&b, "(deny network* (local udp) (remote udp))\n");
    w_sb_ports(&b, "network-outbound", "remote", "udp", &s->udp_out);
    w_sb_ports(&b, "network-bind", "local", "udp", &s->udp_in);
    w_sb_ports(&b, "network-inbound", "local", "udp", &s->udp_in);
    w_sb_put(&b, "(deny network-outbound (remote tcp))\n(deny network-bind network-inbound (local tcp))\n");
    w_sb_ports(&b, "network-outbound", "remote", "tcp", &s->tcp_out);
    w_sb_ports(&b, "network-bind", "local", "tcp", &s->tcp_in);
    w_sb_ports(&b, "network-inbound", "local", "tcp", &s->tcp_in);
  }
  if (!s->exec) {
    w_sb_put(&b, "(deny process-exec*)\n(deny process-fork)\n");
    char *p = w_sb_real(s->becomes);
    if (p) { w_sb_put(&b, "(allow process-exec* (literal "); w_sb_str(&b, p); w_sb_put(&b, "))\n"); }
    free(p);
  } else {
    /* starting programs: the granted ones, and those in system locations
       (which the granted ones start in turn); nothing the program could
       have written, unless it is granted by name */
    int any;
    char **progs = w_sb_progs(s, &any);
    if (!any) {
      w_sb_put(&b, "(deny process-exec* (require-not (require-any");
      const char *bins[] = { "/usr", "/bin", "/sbin", "/System", "/Library", "/opt/homebrew", "/opt/local", "/Applications/Xcode.app", NULL };
      for (int i = 0; bins[i]; i++) w_sb_subpath(&b, bins[i]);
      w_sb_subpath(&b, dev);
      for (char **p = progs; *p; p++) { w_sb_put(&b, " (literal "); w_sb_str(&b, *p); w_sb_put(&b, ")"); }
      w_sb_put(&b, ")))\n");
      /* the system locations include ones a user can write to (Homebrew's
         prefix, /usr/local), which may hold the Fs or temporary directory:
         nothing under a directory this process can write is started, the
         last matching rule winning, except a granted program by name */
      int nrw, some = utmp != NULL;
      char **rw = w_sb_rw(s, &nrw);
      for (int i = 0; i < nrw; i++) some |= rw[i] != NULL;
      /* (a deny without a path would refuse everything) */
      if (some) {
        w_sb_put(&b, "(deny process-exec* (require-any");
        for (int i = 0; i < nrw; i++) w_sb_subpath(&b, rw[i]);
        w_sb_subpath(&b, utmp);
        w_sb_put(&b, "))\n");
        /* the system volume's program directories (SIP keeps them even
           from root) and the compilers of the Command Line Tools; not all of
           /System, nor Xcode in /Applications, which admins can rename */
        const char *sealed[] = { "/bin", "/sbin", "/usr/bin", "/usr/sbin", "/usr/lib", "/usr/libexec",
                                 "/Library/Developer/CommandLineTools/usr/bin", "/Library/Developer/CommandLineTools/usr/libexec", NULL };
        for (int i = 0; sealed[i]; i++) {
          char *real = w_sb_sealed(sealed[i], rw, nrw);
          if (real) { w_sb_put(&b, "(allow process-exec* (subpath "); w_sb_str(&b, real); w_sb_put(&b, "))\n"); }
          free(real);
        }
      }
      w_sb_free_rw(rw, nrw);
      for (char **p = progs; *p; p++) { w_sb_put(&b, "(allow process-exec* (literal "); w_sb_str(&b, *p); w_sb_put(&b, "))\n"); }
    }
    w_sb_free_progs(progs);
  }
  /* the compiled profiles' cache, which no sandboxed process may change */
  char *cache = w_sb_privileged() ? NULL : w_sb_cache_dir();
  if (cache) {
    /* and the directories above it themselves (not what else is in them):
       renaming one would let a program with an Fs grant there put another
       cache in its place */
    w_sb_put(&b, "(deny file-write* (subpath "); w_sb_str(&b, cache); w_sb_put(&b, ")");
    for (char *q = cache + 1; *q; q++) {
      if (*q == '/') {
        *q = 0;
        w_sb_put(&b, " (literal "); w_sb_str(&b, cache); w_sb_put(&b, ")");
        *q = '/';
      }
    }
    w_sb_put(&b, ")\n");
  }
  free(tmp); free(utmp); free(cert_file); free(cert_dir); free(dev);
  int cached = w_sb_apply_cached(b.p, cache);
  free(cache);
  if (cached == 0) { free(b.p); return 0; }
  char *e = NULL;
  int rc = sandbox_init(b.p, 0, &e);
  free(b.p);
  if (rc != 0) {
    snprintf(err, en, "cannot enter the sandbox: %s", e ? e : "unknown error");
    if (e) sandbox_free_error(e);
    return -1;
  }
  return 0;
}

#elif defined(__linux__) && !defined(LIMEN_ONE) && !defined(LIMEN_VM)

/* Landlock restricts files (and, from ABI 6, abstract Unix sockets and
   signals); a seccomp filter refuses sockets without Net/Listen, execve
   without Exec, and signals to other processes without Exec. */
#include <fcntl.h>
#include <stddef.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <sys/socket.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <linux/audit.h>
#ifndef O_PATH
#define O_PATH 010000000 /* glibc hides it without _GNU_SOURCE */
#endif

#ifndef __NR_landlock_create_ruleset
#define __NR_landlock_create_ruleset 444
#endif
#ifndef __NR_landlock_add_rule
#define __NR_landlock_add_rule 445
#endif
#ifndef __NR_landlock_restrict_self
#define __NR_landlock_restrict_self 446
#endif
#define W_LL_EXECUTE (1ULL << 0)
#define W_LL_WRITE_FILE (1ULL << 1)
#define W_LL_READ_FILE (1ULL << 2)
#define W_LL_READ_DIR (1ULL << 3)
#define W_LL_ABI1_ALL ((1ULL << 13) - 1)
#define W_LL_REFER (1ULL << 13)
#define W_LL_TRUNCATE (1ULL << 14)
#define W_LL_FILE_ONLY (W_LL_EXECUTE | W_LL_WRITE_FILE | W_LL_READ_FILE | W_LL_TRUNCATE)

struct w_ll_ruleset_attr { uint64_t handled_access_fs; uint64_t handled_access_net; uint64_t scoped; };
#define W_LL_NET_BIND_TCP (1ULL << 0)
#define W_LL_NET_CONNECT_TCP (1ULL << 1)
#define W_LL_NET_BIND_UDP (1ULL << 2)
#define W_LL_NET_SEND_UDP (1ULL << 3)
#define W_LL_SCOPE_ABSTRACT_UNIX (1ULL << 0)
#define W_LL_SCOPE_SIGNAL (1ULL << 1)
struct w_ll_path_beneath { uint64_t allowed_access; int32_t parent_fd; } __attribute__((packed));

static int w_ll_allow(int ruleset, const char *path, uint64_t access, uint64_t handled) {
  if (!path) return 0;
  int fd = open(path, O_PATH | O_CLOEXEC);
  if (fd < 0) return 0; /* a missing system directory is fine */
  struct stat st;
  if (fstat(fd, &st) == 0 && !S_ISDIR(st.st_mode)) access &= W_LL_FILE_ONLY;
  struct w_ll_path_beneath pb = { access & handled, fd };
  long rc = syscall(__NR_landlock_add_rule, ruleset, 1 /* LANDLOCK_RULE_PATH_BENEATH */, &pb, 0);
  close(fd);
  return rc == 0 ? 0 : -1;
}

/* allow access (one right) on a port, if the ruleset handles that right */
static int w_ll_port(int ruleset, int port, uint64_t access, uint64_t handled) {
  if (!(access & handled)) return 0;
  struct { uint64_t allowed_access, port; } np = { access, (uint64_t)port };
  return syscall(__NR_landlock_add_rule, ruleset, 2 /* LANDLOCK_RULE_NET_PORT */, &np, 0) == 0 ? 0 : -1;
}

/* whether a is b, or one lies inside the other (real paths) */
static int w_sb_overlap(const char *a, const char *b) { return w_sb_within(a, b) || w_sb_within(b, a); }

/* what this kernel's Landlock knows; below 1 without it */
static long w_ll_abi(void) { return syscall(__NR_landlock_create_ruleset, NULL, 0, 1 /* LANDLOCK_CREATE_RULESET_VERSION */); }

/* What C code can do past the grants because this kernel cannot refuse it,
   as the end of a sentence in out: 0 when there is nothing. */
static int w_sandbox_gaps(const WSandboxSpec *s, char *out, size_t n) {
  long abi = w_ll_abi();
  const char *files = "", *tcp = "";
  if (abi < 1) files = "read and write any file this user can (Linux 5.13 or later with Landlock refuses that)";
  else if (abi < 3 && s->exec) files = "empty any file this user can write (Linux 6.2 or later refuses that)";
  if (s->net && abi < 4 && !(s->tcp_out.any && s->tcp_in.any)) tcp = "use any TCP port (Linux 6.7 or later refuses that)";
  /* (UDP ports wait for Linux 7.2: a warning nearly every machine gives says
     nothing. SPEC 9 does.) */
  snprintf(out, n, "%s%s%s", files, *files && *tcp ? "; " : "", tcp);
  return *out != 0;
}

static int w_landlock(const WSandboxSpec *s, char *err, size_t en) {
  long abi = w_ll_abi();
  if (abi < 1) return 1; /* no Landlock in this kernel */
  uint64_t handled = W_LL_ABI1_ALL | (abi >= 2 ? W_LL_REFER : 0) | (abi >= 3 ? W_LL_TRUNCATE : 0);
  /* ABI 4 and later also handle TCP: with Net or Listen, by port, unless an
     entry covers them all, and without them no bind and no connect.
     ABI 6 and later scope abstract Unix sockets and signals: only processes
     in this sandbox (this one, and with Exec what it starts) can be reached.
     Pathname Unix sockets are refused by seccomp below, without Net/Listen.
     ABI 10 and later handle UDP too, the same way. */
  uint64_t net = 0;
  if (abi >= 4 && !(s->net && s->tcp_in.any)) net |= W_LL_NET_BIND_TCP;
  if (abi >= 4 && !(s->net && s->tcp_out.any)) net |= W_LL_NET_CONNECT_TCP;
  if (abi >= 10 && !(s->net && s->udp_in.any)) net |= W_LL_NET_BIND_UDP;
  if (abi >= 10 && !(s->net && s->udp_out.any)) net |= W_LL_NET_SEND_UDP;
  struct w_ll_ruleset_attr attr = {
    handled,
    net,
    abi >= 6 ? (W_LL_SCOPE_SIGNAL | (s->net ? 0 : W_LL_SCOPE_ABSTRACT_UNIX)) : 0,
  };
  size_t attr_size = abi >= 6 ? sizeof attr : abi >= 4 ? 2 * sizeof(uint64_t) : sizeof attr.handled_access_fs;
  int rs = (int)syscall(__NR_landlock_create_ruleset, &attr, attr_size, 0);
  if (rs < 0) { snprintf(err, en, "cannot create a Landlock ruleset: %s", strerror(errno)); return -1; }
  int bad = 0;
  if (s->net) {
    /* the C library's own lookups: DNS, and the connect to port 0 by which
       it finds the route to each address. Sending from a socket that is not
       bound takes a free port, which is a bind to port 0 */
    bad |= w_ll_port(rs, 53, W_LL_NET_SEND_UDP, net);
    bad |= w_ll_port(rs, 53, W_LL_NET_CONNECT_TCP, net);   /* a long answer */
    bad |= w_ll_port(rs, 0, W_LL_NET_SEND_UDP, net);
    bad |= w_ll_port(rs, 0, W_LL_NET_BIND_UDP, net);
    for (int i = 0; i < s->tcp_out.n; i++) bad |= w_ll_port(rs, s->tcp_out.ports[i], W_LL_NET_CONNECT_TCP, net);
    for (int i = 0; i < s->tcp_in.n; i++) bad |= w_ll_port(rs, s->tcp_in.ports[i], W_LL_NET_BIND_TCP, net);
    for (int i = 0; i < s->udp_out.n; i++) bad |= w_ll_port(rs, s->udp_out.ports[i], W_LL_NET_SEND_UDP, net);
    for (int i = 0; i < s->udp_in.n; i++) bad |= w_ll_port(rs, s->udp_in.ports[i], W_LL_NET_BIND_UDP, net);
  }
  /* (starting a program is starting the dynamic linker too) */
  uint64_t rd = W_LL_READ_FILE | W_LL_READ_DIR | (s->exec || s->becomes ? W_LL_EXECUTE : 0);
  /* starting programs: from system locations and the granted programs'
     files, not from what the program could have written, unless Exec is
     granted `*` */
  int exec_any = 0;
  char **progs = s->exec ? w_sb_progs(s, &exec_any) : NULL;
  uint64_t no_exec = exec_any ? 0 : W_LL_EXECUTE;
  /* what can be started is only to be worked out with Exec: without it rd
     has no execute, and seccomp refuses execve besides */
  int sorts = s->exec && no_exec;
  /* the directories this process can write: never executable. Landlock
     only adds rights down a path, so a system location that holds one of
     them (or lies inside one) loses execute as a whole: only the granted
     programs' files can then be started from it */
  int nrw;
  char **rw = w_sb_rw(s, &nrw);
  const char *sys[] = { "/usr", "/lib", "/lib64", "/lib32", "/bin", "/sbin", "/etc", "/sys", "/opt", NULL };
  for (int i = 0; sys[i]; i++) {
    uint64_t acc = rd;
    char *real = sorts ? w_sb_real(sys[i]) : NULL;
    for (int j = 0; real && j < nrw; j++) if (w_sb_overlap(real, rw[j])) acc &= ~no_exec;
    free(real);
    bad |= w_ll_allow(rs, sys[i], acc, handled);
  }
  /* but the OS's own program directories stay executable when no grant
     can make them writable */
  if (sorts) {
    const char *sealed[] = { "/usr/bin", "/usr/sbin", "/usr/lib", "/usr/libexec", "/usr/lib64", "/usr/lib32",
                             "/bin", "/sbin", "/lib", "/lib64", "/lib32", NULL };
    for (int i = 0; sealed[i]; i++) {
      char *real = w_sb_sealed(sealed[i], rw, nrw);
      bad |= w_ll_allow(rs, real, rd, handled);
      free(real);
    }
  }
  /* /proc: only this process's own entries, so other processes' command
     lines and state stay hidden. /proc/self resolves to this process's
     directory now; a program started through Exec has its own, so with Exec
     all of /proc stays readable (Landlock still keeps ptrace-guarded entries
     such as another process's environ and memory out of reach). */
  bad |= w_ll_allow(rs, s->exec ? "/proc" : "/proc/self", rd, handled);
#ifdef LIMEN_INSPECT
  /* its own program, whose function names std's inspect reads */
  bad |= w_ll_allow(rs, "/proc/self/exe", W_LL_READ_FILE, handled);
#endif
  bad |= w_ll_allow(rs, "/dev", W_LL_READ_FILE | W_LL_READ_DIR, handled);
  bad |= w_ll_allow(rs, "/dev/null", W_LL_READ_FILE | W_LL_WRITE_FILE | W_LL_TRUNCATE, handled);
  bad |= w_ll_allow(rs, "/dev/tty", W_LL_READ_FILE | W_LL_WRITE_FILE, handled);
  /* the graphics card, which windows are drawn with */
  if (s->ui) bad |= w_ll_allow(rs, "/dev/dri", W_LL_READ_FILE | W_LL_READ_DIR | W_LL_WRITE_FILE, handled);
  uint64_t ro = W_LL_READ_FILE | W_LL_READ_DIR | (exec_any ? W_LL_EXECUTE : 0);
  if (s->fs_root) bad |= w_ll_allow(rs, s->fs_root, s->fs_ro ? ro : (handled & ~no_exec), handled);
  for (int i = 0; i < s->nfolders; i++) bad |= w_ll_allow(rs, s->folders[i].dir, s->folders[i].ro ? ro : (handled & ~no_exec), handled);
  if (s->becomes) bad |= w_ll_allow(rs, s->becomes, W_LL_READ_FILE | W_LL_EXECUTE, handled);
  if (progs) for (char **p = progs; *p; p++) bad |= w_ll_allow(rs, *p, W_LL_READ_FILE | W_LL_EXECUTE, handled);
  w_sb_free_progs(progs);
  /* OpenSSL's trust store may be named by the environment: for a program
     that connects, or starts others */
  if (s->net || s->exec) {
    char *cf = w_sb_real(getenv("SSL_CERT_FILE")), *cd = w_sb_real(getenv("SSL_CERT_DIR"));
    bad |= w_ll_allow(rs, cf, W_LL_READ_FILE, handled);
    bad |= w_ll_allow(rs, cd, W_LL_READ_FILE | W_LL_READ_DIR, handled);
    free(cf); free(cd);
  }
  bad |= w_ll_allow(rs, rw[0], handled & ~no_exec, handled);
  w_sb_free_rw(rw, nrw);
  if (bad) { close(rs); snprintf(err, en, "cannot add a Landlock rule: %s", strerror(errno)); return -1; }
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 || syscall(__NR_landlock_restrict_self, rs, 0) != 0) {
    close(rs);
    snprintf(err, en, "cannot enforce the Landlock ruleset: %s", strerror(errno));
    return -1;
  }
  close(rs);
  return 0;
}

#if defined(__x86_64__)
#define W_SB_ARCH AUDIT_ARCH_X86_64
#elif defined(__aarch64__)
#define W_SB_ARCH AUDIT_ARCH_AARCH64
#endif

static int w_seccomp(const WSandboxSpec *s, char *err, size_t en) {
#ifndef W_SB_ARCH
  (void)s; (void)err; (void)en;
  return 1;
#else
  if (s->net && s->exec) return 0;
  struct sock_filter f[96];
  pid_t self = getpid();
  int n = 0;
#define W_SB(code, k, jt, jf) (f[n++] = (struct sock_filter){ (unsigned short)(code), (unsigned char)(jt), (unsigned char)(jf), (unsigned int)(k) })
  /* another architecture's system calls: refuse them all */
  W_SB(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch), 0, 0);
  W_SB(BPF_JMP | BPF_JEQ | BPF_K, W_SB_ARCH, 1, 0);
  W_SB(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
  W_SB(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr), 0, 0);
#if defined(__x86_64__)
  /* x32 system calls (numbers with bit 30 set) would get past the checks below */
  W_SB(BPF_JMP | BPF_JGE | BPF_K, 0x40000000, 0, 1);
  W_SB(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
#endif
  if (!s->exec) {
    if (!s->becomes) {
      W_SB(BPF_JMP | BPF_JEQ | BPF_K, __NR_execve, 0, 1);
      W_SB(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
    }
#ifdef __NR_execveat
    W_SB(BPF_JMP | BPF_JEQ | BPF_K, __NR_execveat, 0, 1);
    W_SB(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
#endif
  }
  if (!s->exec) {
    /* signals only to this process (a kernel with Landlock ABI 6 also scopes
       them; this covers older ones): kill and the queueing calls name the
       target process first, tkill and pidfd signals are refused */
    const long to_pid[] = { __NR_kill, __NR_tgkill, __NR_rt_sigqueueinfo, __NR_rt_tgsigqueueinfo, -1 };
    for (int i = 0; to_pid[i] >= 0; i++) {
      W_SB(BPF_JMP | BPF_JEQ | BPF_K, to_pid[i], 0, 4);
      W_SB(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[0]), 0, 0);
      W_SB(BPF_JMP | BPF_JEQ | BPF_K, (unsigned int)self, 1, 0);
      W_SB(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
      W_SB(BPF_RET | BPF_K, SECCOMP_RET_ALLOW, 0, 0);
    }
    W_SB(BPF_JMP | BPF_JEQ | BPF_K, __NR_tkill, 0, 1);
    W_SB(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
#ifdef __NR_pidfd_send_signal
    W_SB(BPF_JMP | BPF_JEQ | BPF_K, __NR_pidfd_send_signal, 0, 1);
    W_SB(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
#endif
  }
  /* Before ABI 3 (Linux 6.2) Landlock does not know what empties a file.
     truncate() asks it nothing. O_TRUNC is asked as the open it comes with:
     reading, or nothing at all with the access mode 3. openat2 has its flags
     in memory, where a filter cannot look, and with ENOSYS the runtime walks
     paths name by name (w_fs_open_plain). The runtime and SQLite use
     ftruncate, on files open for writing; programs that Exec starts may need
     all of these, and keep them */
  if (!s->exec && w_ll_abi() < 3) {
    W_SB(BPF_JMP | BPF_JEQ | BPF_K, __NR_truncate, 0, 1);
    W_SB(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EACCES, 0, 0);
    const struct { long nr; int flags; } opens[] = {
#ifdef __NR_open
      { __NR_open, 1 },
#endif
      { __NR_openat, 2 }, { __NR_open_by_handle_at, 2 }, { -1, 0 } };
    for (int i = 0; opens[i].nr >= 0; i++) {
      W_SB(BPF_JMP | BPF_JEQ | BPF_K, opens[i].nr, 0, 6);
      W_SB(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args) + 8 * (size_t)opens[i].flags, 0, 0);
      W_SB(BPF_ALU | BPF_AND | BPF_K, O_TRUNC | 3, 0, 0);
      W_SB(BPF_JMP | BPF_JEQ | BPF_K, O_TRUNC | O_RDONLY, 1, 0);
      W_SB(BPF_JMP | BPF_JEQ | BPF_K, O_TRUNC | 3, 0, 1);
      W_SB(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EACCES, 0, 0);
      W_SB(BPF_RET | BPF_K, SECCOMP_RET_ALLOW, 0, 0);
    }
    W_SB(BPF_JMP | BPF_JEQ | BPF_K, 437 /* openat2 */, 0, 1);
    W_SB(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ENOSYS, 0, 0);
#ifdef __NR_io_uring_setup   /* it opens files without a system call for each */
    W_SB(BPF_JMP | BPF_JEQ | BPF_K, __NR_io_uring_setup, 0, 1);
    W_SB(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
#endif
  }
  if (!s->net) {
    /* io_uring can open sockets without the socket system call */
#ifdef __NR_io_uring_setup
    W_SB(BPF_JMP | BPF_JEQ | BPF_K, __NR_io_uring_setup, 0, 1);
    W_SB(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
#endif
    /* no socket() at all: a Unix socket could connect to another program
       (a Docker daemon, an ssh-agent) and act with its authority. A
       socketpair connects only to itself, so Unix ones stay allowed. */
    W_SB(BPF_JMP | BPF_JEQ | BPF_K, __NR_socket, 0, 1);
    W_SB(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EACCES, 0, 0);
    W_SB(BPF_JMP | BPF_JEQ | BPF_K, __NR_socketpair, 0, 4);
    W_SB(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[0]), 0, 0);
    W_SB(BPF_JMP | BPF_JEQ | BPF_K, AF_UNIX, 1, 0);
    W_SB(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EACCES, 0, 0);
    W_SB(BPF_RET | BPF_K, SECCOMP_RET_ALLOW, 0, 0);
  } else if (!s->tcp_out.any || !s->tcp_in.any) {
    /* Landlock's rules for TCP do not hold for Multipath TCP, which speaks
       it to any server: no such sockets, nor io_uring, which opens them
       without the socket system call */
#ifdef __NR_io_uring_setup
    W_SB(BPF_JMP | BPF_JEQ | BPF_K, __NR_io_uring_setup, 0, 1);
    W_SB(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
#endif
    W_SB(BPF_JMP | BPF_JEQ | BPF_K, __NR_socket, 0, 3);
    W_SB(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[2]), 0, 0);
    W_SB(BPF_JMP | BPF_JEQ | BPF_K, 262 /* IPPROTO_MPTCP */, 0, 1);
    W_SB(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPROTONOSUPPORT, 0, 0);
  }
  W_SB(BPF_RET | BPF_K, SECCOMP_RET_ALLOW, 0, 0);
#undef W_SB
  struct sock_fprog prog = { (unsigned short)n, f };
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) {
    snprintf(err, en, "cannot set no_new_privs: %s", strerror(errno));
    return -1;
  }
  if (prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog) != 0) {
    if (errno == EINVAL) return 1; /* no seccomp filters here (an emulator, say) */
    snprintf(err, en, "cannot install the seccomp filter: %s", strerror(errno));
    return -1;
  }
  return 0;
#endif
}

static int w_sandbox_enter(const WSandboxSpec *s, char *err, size_t en) {
  int a = w_landlock(s, err, en);
  if (a < 0) return -1;
  int b = w_seccomp(s, err, en);
  if (b < 0) return -1;
  return (a == 0 && b == 0) ? 0 : 1;
}
static int w_fs_far_fd = -1;
static const char *w_sandbox_widen(const char *token) {
  (void)token;   /* nothing widens it: see the folders of others, below */
  return w_fs_far_fd >= 0 ? NULL : "the program's helper that reaches it is not running";
}

#else

static const char *w_sandbox_widen(const char *token) { (void)token; return "there are no more folders here"; }

static int w_sandbox_enter(const WSandboxSpec *s, char *err, size_t en) {
  (void)s; (void)err; (void)en;
  return 1;
}

#endif

/* ---------- Fs paths ----------
   Every Fs operation, in both backends (the interpreter calls these through
   ffi_stubs.c), reaches its file through directory descriptors, never by
   handing the kernel a path that could change between a check and its use.
   The capability's root is opened first: the granted directory (`top`) by
   its path, then each directory below it that `under` chose, never through a
   symbolic link. From there the path is walked one name at a time with
   openat(..., O_NOFOLLOW): a symbolic link is never followed by the kernel
   but read here (readlinkat) and its target walked the same way, from the
   directory that holds it (or from the root, for an absolute target inside
   it), and `..` goes back to the directory it came from. A link that leads
   out of the root is refused, whatever happens to the directories while the
   walk goes on: swapping a directory for a link between two steps only
   changes which file inside the root is reached.

   The result is the directory that holds the entry (a descriptor and its
   real path) and the entry's name in it, "." for the directory itself. With
   W_FS_FOLLOW a final link is followed too (read, write, list, info); without
   it the operation acts on the link itself (remove, rename, make_dir).
   Errors: the kind is a W_IO_ below, with the message in e->msg. */

/* The variants of IoError (selfhost/prelude.lmn), in its order, from 1: 0 is
   no error. */
enum { W_IO_DENIED = 1, W_IO_FAILED, W_IO_NOT_FOUND, W_IO_EXISTS, W_IO_TIMED_OUT, W_IO_REFUSED, W_IO_CLOSED };
/* The variant for an error of the system. Denied is only what the program
   was not granted, so what the system itself refuses is Failed. */
static inline int w_io_kind(int err) {
  switch (err) {
    case ENOENT: return W_IO_NOT_FOUND;
    case EEXIST: return W_IO_EXISTS;
    case ETIMEDOUT: return W_IO_TIMED_OUT;
    case ECONNREFUSED: return W_IO_REFUSED;
    case ECONNRESET: case ECONNABORTED: case EPIPE: return W_IO_CLOSED;
    default: return W_IO_FAILED;
  }
}
/* The same on a connection that was made: one the system gave up on, since
   the other side no longer answers, is gone. TimedOut there is only the
   program's own deadline, after which the connection is still good. */
static inline int w_io_kind_conn(int err) { return err == ETIMEDOUT ? W_IO_CLOSED : w_io_kind(err); }

enum { W_FS_FOLLOW = 1, W_FS_CREATE = 2, W_FS_EXIST = 4 };
#define W_FS_MAX_LINKS 40
typedef struct { int kind; char msg[1200]; } WFsErr;
typedef struct {
  int dfd;      /* the directory holding the entry */
  char *name;   /* the entry's name there; "." for that directory itself */
  char *dir;    /* the directory's real path */
  char *shown;  /* root/path, for messages */
  int is_root;  /* the path names the root itself, before following links */
  int own;      /* dfd is to be closed (not the kept granted directory) */
} WFsAt;

static void w_fs_at_free(WFsAt *at) {
  if (at->dfd >= 0 && at->own) close(at->dfd);
  free(at->name); free(at->dir); free(at->shown);
  at->dfd = -1; at->name = at->dir = at->shown = NULL;
}

#if defined(__linux__)
#define W_FS_DIRFLAGS (O_PATH | O_DIRECTORY | O_CLOEXEC)   /* search permission is enough */
#elif defined(__APPLE__) && defined(O_SEARCH)
#define W_FS_DIRFLAGS (O_SEARCH | O_DIRECTORY | O_CLOEXEC) /* the same: the sandbox refuses to read the directories above a grant */
#else
#define W_FS_DIRFLAGS (O_RDONLY | O_DIRECTORY | O_CLOEXEC)
#endif

static int w_fs_inside(const char *root, const char *p) {
  size_t n = strlen(root);
  if (strcmp(root, "/") == 0) return p[0] == '/';
  return strncmp(root, p, n) == 0 && (p[n] == 0 || p[n] == '/');
}

/* `rel` as names separated by single slashes ("" for the root), with `.`
   dropped and `..` taken back; NULL with e set when it is absolute, climbs
   out or holds a NUL byte. */
static char *w_fs_norm(const char *rel, size_t len, WFsErr *e) {
  if (memchr(rel, 0, len)) { e->kind = 2; snprintf(e->msg, sizeof e->msg, "fs: the path contains a NUL byte"); return NULL; }
  if (len > 0 && rel[0] == '/') { e->kind = 1; snprintf(e->msg, sizeof e->msg, "fs: absolute paths are not allowed; paths are relative to the granted directory"); return NULL; }
  char *out = (char *)w_sb_alloc(len + 1);
  size_t o = 0, i = 0;
  while (i < len) {
    while (i < len && rel[i] == '/') i++;
    size_t j = i;
    while (j < len && rel[j] != '/') j++;
    size_t n = j - i;
    if (n == 0 || (n == 1 && rel[i] == '.')) { i = j; continue; }
    if (n == 2 && rel[i] == '.' && rel[i + 1] == '.') {
      if (o == 0) { free(out); e->kind = 1; snprintf(e->msg, sizeof e->msg, "fs: path escapes the granted directory"); return NULL; }
      while (o > 0 && out[o - 1] != '/') o--;
      if (o > 0) o--;
      i = j; continue;
    }
    if (o > 0) out[o++] = '/';
    memcpy(out + o, rel + i, n); o += n;
    i = j;
  }
  out[o] = 0;
  return out;
}

/* The granted directory, opened once and kept: the grant is that
   directory. A different `top` (the interpreter's tests each have their
   own; it runs them one at a time) replaces it. Never closed by callers. */
static pthread_mutex_t w_fs_top_mu = PTHREAD_MUTEX_INITIALIZER;
static char *w_fs_top_path;
static int w_fs_top_cached = -1;
/* those of the other granted directories, each opened once */
typedef struct WFsTop { struct WFsTop *next; char *path; int fd; } WFsTop;
static WFsTop *w_fs_tops;   /* only ever added to, one at a time */
static void w_fs_top_more(const char *dir) {
  WFsTop *t = (WFsTop *)w_sb_alloc(sizeof *t);
  t->path = w_sb_strndup(dir, strlen(dir));
  t->fd = open(dir, W_FS_DIRFLAGS);
  t->next = w_fs_tops;
  __atomic_store_n(&w_fs_tops, t, __ATOMIC_RELEASE);
}
static int w_fs_top_shared(const char *top) {
  for (WFsTop *t = __atomic_load_n(&w_fs_tops, __ATOMIC_ACQUIRE); t; t = t->next) if (t->fd >= 0 && strcmp(t->path, top) == 0) return t->fd;
  pthread_mutex_lock(&w_fs_top_mu);
  if (!w_fs_top_path || strcmp(w_fs_top_path, top) != 0) {
    int fd = open(top, W_FS_DIRFLAGS);
    if (fd < 0) { int err = errno; pthread_mutex_unlock(&w_fs_top_mu); errno = err; return -1; }
    if (w_fs_top_cached >= 0) close(w_fs_top_cached);
    free(w_fs_top_path);
    w_fs_top_path = w_sb_strndup(top, strlen(top));
    w_fs_top_cached = fd;
  }
  int fd = w_fs_top_cached;
  pthread_mutex_unlock(&w_fs_top_mu);
  return fd;
}
#ifdef LIMEN_ONE
static int w_fs_top_fd(const char *top) { return w_fs_top_shared(top); }
#else
/* Each worker opens the directories it uses for itself: with many threads
   reading files, the lock above and the kernel's count of who uses the one
   descriptor are what all of them wait for. Opened through the shared one,
   so it is the same directory whatever has its name by now, and never
   closed: past W_FS_OWN of them (tests that each have their own) the
   shared one does. */
#define W_FS_OWN 8
static int w_is_worker(void);
static __thread struct { char *path; int fd; } w_fs_own[W_FS_OWN];
__attribute__((noinline)) static int w_fs_top_fd(const char *top) {
  int i = 0;
  for (; i < W_FS_OWN && w_fs_own[i].path; i++) if (strcmp(w_fs_own[i].path, top) == 0) return w_fs_own[i].fd;
  int fd = w_fs_top_shared(top);
  if (fd < 0 || i == W_FS_OWN || !w_is_worker()) return fd;   /* a thread that is no worker may end */
  int own = openat(fd, ".", W_FS_DIRFLAGS);
  if (own < 0) return fd;
  w_fs_own[i].path = w_sb_strndup(top, strlen(top));
  w_fs_own[i].fd = own;
  return own;
}
#endif

/* ---------- the folders of others ----------
   A folder that the user picks in a dialog while the program runs is outside
   its sandbox. macOS's takes it in (w_sandbox_widen). Linux's, Landlock, takes
   in nothing more, and refuses what is opened below a directory from outside
   too, however the program came by it. A file that is open already it lets
   through. So on Linux the helper that showed the dialog, the same program
   outside the sandbox (limen_ui_files.h), does what a program asks of such a
   folder with the functions below, and hands over what they opened. It does so
   for the folders its user picked and for no other, whatever it is asked, and
   the paths are walked there as they are here.

   What only looks (stat, readlink, a directory opened as a place to start
   from) Landlock leaves alone, so that goes on here. A question is one packet:
   WFsFar, then the folder, the root, the path and the other path or link's
   text. The answer is one: WFsErr, with kind 0 for none, and the descriptor. */
enum { W_FAR_OPEN = 1, W_FAR_LIST, W_FAR_REMOVE, W_FAR_MKDIR, W_FAR_NEW, W_FAR_LINK, W_FAR_RENAME, W_FAR_COPY, W_FAR_ENTRY };
#if defined(__linux__) && !defined(LIMEN_ONE) && !defined(LIMEN_VM)
#include <sys/socket.h>
#include <sys/uio.h>
typedef struct { int op, mode; size_t len[4]; } WFsFar;
#define W_FAR_MOST (64 << 10)
static WFsTop *w_fs_fars;   /* the picked ones, only ever added to */
static pthread_mutex_t w_fs_far_mu = PTHREAD_MUTEX_INITIALIZER;
/* Before the sandbox: the helper's end, or -1. */
static int w_fs_far_open(void) {
  int s[2];
  if (socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, s) != 0) return -1;
  int room = W_FAR_MOST * 2;
  setsockopt(s[0], SOL_SOCKET, SO_SNDBUF, &room, sizeof room);
  w_fs_far_fd = s[0];
  /* clear of the numbers the helper has them by */
  int up = fcntl(s[1], F_DUPFD_CLOEXEC, 10);
  close(s[1]);
  return up;
}
static void w_fs_far_more(const char *dir) {
  WFsTop *t = (WFsTop *)w_sb_alloc(sizeof *t);
  t->path = w_sb_strndup(dir, strlen(dir));
  t->fd = -1;
  t->next = w_fs_fars;
  __atomic_store_n(&w_fs_fars, t, __ATOMIC_RELEASE);
}
static ssize_t w_fs_far_put(int fd, struct iovec *v, int n, int file) {
  union { struct cmsghdr h; char room[CMSG_SPACE(sizeof(int))]; } u;
  memset(&u, 0, sizeof u);
  struct msghdr m;
  memset(&m, 0, sizeof m);
  m.msg_iov = v; m.msg_iovlen = (size_t)n;
  if (file >= 0) {
    m.msg_control = u.room; m.msg_controllen = CMSG_SPACE(sizeof(int));
    struct cmsghdr *h = CMSG_FIRSTHDR(&m);
    h->cmsg_level = SOL_SOCKET; h->cmsg_type = SCM_RIGHTS; h->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(h), &file, sizeof file);
  }
  ssize_t r;
  do r = sendmsg(fd, &m, MSG_NOSIGNAL); while (r < 0 && errno == EINTR);
  return r;
}
/* Whether `root` is in such a folder: then *got is what the helper's w_fs_
   function gave, a descriptor or 0, or -1 with e set. */
static int w_fs_far(int op, const char *root, const char *rel, size_t len, const char *to, size_t tl, int mode, WFsErr *e, int *got) {
  WFsTop *t = __atomic_load_n(&w_fs_fars, __ATOMIC_ACQUIRE);
  while (t && !w_fs_inside(t->path, root)) t = t->next;
  if (!t) return 0;
  WFsFar q = { op, mode, { strlen(t->path), strlen(root), len, tl } };
  *got = -1;
  e->kind = 2;
  if (sizeof q + q.len[0] + q.len[1] + len + tl > W_FAR_MOST) { snprintf(e->msg, sizeof e->msg, "fs: `%.*s`: %s", (int)(len < 200 ? len : 200), rel, strerror(ENAMETOOLONG)); return 1; }
  struct iovec v[5] = { { &q, sizeof q }, { t->path, q.len[0] }, { (void *)root, q.len[1] }, { (void *)rel, len }, { (void *)to, tl } };
  union { struct cmsghdr h; char room[CMSG_SPACE(sizeof(int))]; } u;
  struct iovec a = { e, sizeof *e };
  struct msghdr m;
  memset(&m, 0, sizeof m);
  m.msg_iov = &a; m.msg_iovlen = 1; m.msg_control = u.room; m.msg_controllen = sizeof u.room;
  ssize_t r = -1;
  pthread_mutex_lock(&w_fs_far_mu);
  if (w_fs_far_put(w_fs_far_fd, v, 5, -1) > 0) do r = recvmsg(w_fs_far_fd, &m, MSG_CMSG_CLOEXEC); while (r < 0 && errno == EINTR);
  pthread_mutex_unlock(&w_fs_far_mu);
  if (r != (ssize_t)sizeof *e) { e->kind = 2; snprintf(e->msg, sizeof e->msg, "fs: the program's helper that reaches the folder is not running"); return 1; }
  struct cmsghdr *h = CMSG_FIRSTHDR(&m);
  if (h && h->cmsg_level == SOL_SOCKET && h->cmsg_type == SCM_RIGHTS && h->cmsg_len == CMSG_LEN(sizeof(int))) memcpy(got, CMSG_DATA(h), sizeof *got);
  else if (e->kind == 0) *got = 0;
  return 1;
}
#else
static int w_fs_far_open(void) { return -1; }
static void w_fs_far_more(const char *dir) { (void)dir; }
#define w_fs_far(op, root, rel, len, to, tl, mode, e, got) ((void)(got), 0)
#endif

/* One step for a path of several names with no symbolic link anywhere in
   it (or -1, and the caller walks it name by name): O_NOFOLLOW_ANY on
   macOS, openat2 with RESOLVE_NO_SYMLINKS on Linux. */
#if defined(__linux__) && !defined(SYS_openat2)
#define SYS_openat2 437
#endif
static int w_fs_open_plain(int dfd, const char *path, int flags) {
#if defined(O_NOFOLLOW_ANY)
  return openat(dfd, path, flags | O_NOFOLLOW_ANY);
#elif defined(__linux__)
  static int none;
  if (__atomic_load_n(&none, __ATOMIC_RELAXED)) { errno = ENOSYS; return -1; }
  struct { uint64_t flags, mode, resolve; } how = { (uint64_t)flags, 0, 0x04 | 0x08 /* RESOLVE_NO_SYMLINKS | RESOLVE_BENEATH */ };
  long fd = syscall(SYS_openat2, dfd, path, &how, sizeof how);
  if (fd < 0 && (errno == ENOSYS || errno == EPERM)) __atomic_store_n(&none, 1, __ATOMIC_RELAXED);
  return fd < 0 ? -1 : (int)fd;
#else
  (void)dfd; (void)path; (void)flags;
  errno = ENOSYS;
  return -1;
#endif
}

/* The root's directory: the granted directory, then each name of `root`
   below it without following links. -1 with errno set; EXDEV when a link
   (or a root not under top) is in the way. *borrowed: it is the kept
   descriptor of the granted directory, not to be closed. */
static int w_fs_root_fd(const char *top, const char *root, int *borrowed) {
  size_t tn = strlen(top);
  *borrowed = 0;
  if (!w_fs_inside(top, root)) { errno = EXDEV; return -1; }
  int tfd = w_fs_top_fd(top);
  if (tfd < 0) return -1;
  const char *p = root + (strcmp(top, "/") == 0 ? 0 : tn);
  while (*p == '/') p++;
  if (!*p) { *borrowed = 1; return tfd; }
  int fd = w_fs_open_plain(tfd, p, W_FS_DIRFLAGS);
  if (fd >= 0) return fd;
  fd = tfd;
  char name[NAME_MAX + 1];
  while (*p) {
    while (*p == '/') p++;
    if (!*p) break;
    const char *q = p;
    while (*q && *q != '/') q++;
    if ((size_t)(q - p) > NAME_MAX) { if (fd != tfd) close(fd); errno = ENAMETOOLONG; return -1; }
    memcpy(name, p, (size_t)(q - p)); name[q - p] = 0;
    p = q;
    int nfd = openat(fd, name, W_FS_DIRFLAGS | O_NOFOLLOW);
    if (nfd < 0) {
      int err = errno;
      char lb[8];
      if (readlinkat(fd, name, lb, sizeof lb) >= 0) err = EXDEV;
      if (fd != tfd) close(fd);
      errno = err;
      return -1;
    }
    if (fd != tfd) close(fd);
    fd = nfd;
  }
  return fd;
}

static void w_fs_missing(WFsErr *e, int how, const char *rel, size_t len) {
  e->kind = W_IO_NOT_FOUND;
  if (how & W_FS_CREATE) snprintf(e->msg, sizeof e->msg, "fs: directory of `%.*s` does not exist", (int)len, rel);
  else snprintf(e->msg, sizeof e->msg, "fs: `%.*s` does not exist", (int)len, rel);
}
static void w_fs_outside(WFsErr *e) { e->kind = 1; snprintf(e->msg, sizeof e->msg, "fs: path resolves outside the granted directory"); }
/* Whether reading a link failed since it leads out: a WebAssembly host may
   refuse to show an absolute target, which is a path on the host. */
#ifdef LIMEN_WASM
static int w_fs_link_out(void) { return errno == EPERM || errno == ENOTCAPABLE; }
#else
static int w_fs_link_out(void) { return 0; }
#endif

/* Walk `rel` (len bytes) from the root; see above. 0, or -1 with e set. */
static int w_fs_at(const char *top, const char *root, const char *rel, size_t len, int how, WFsAt *at, WFsErr *e) {
  at->dfd = -1; at->name = at->dir = at->shown = NULL; at->is_root = 0; at->own = 0;
  char *norm = w_fs_norm(rel, len, e);
  if (!norm) return -1;
  size_t rn = strlen(root);
  {
    size_t sn = rn + strlen(norm) + 2;
    at->shown = (char *)w_sb_alloc(sn);
    snprintf(at->shown, sn, norm[0] ? "%s%s%s" : "%s", root, strcmp(root, "/") == 0 ? "" : "/", norm);
  }
  at->is_root = norm[0] == 0;
  int borrowed;
  int bottom = w_fs_root_fd(top, root, &borrowed);
  if (bottom < 0) {
    if (errno == EXDEV) w_fs_outside(e); else w_fs_missing(e, how, rel, len);
    free(norm); w_fs_at_free(at);
    return -1;
  }
  /* the directories walked so far, from the root; and the real path of the last */
  int cap = 16, depth = 0;
  int *fds = (int *)w_sb_alloc(sizeof(int) * (size_t)cap);
  size_t *plen = (size_t *)w_sb_alloc(sizeof(size_t) * (size_t)cap);
  fds[0] = bottom; plen[0] = rn;
  size_t pcap = rn + 256;
  char *phys = (char *)w_sb_alloc(pcap);
  memcpy(phys, root, rn + 1);
  /* what is left to walk; a link's target goes in front of it */
  char *rest = norm;
  size_t at_i = 0;
  char *fast = NULL;   /* the directories the step below opened at once, while that level is in use */
  {
    /* the directories on the way in one step, when none is a link */
    char *slash = strrchr(norm, '/');
    if (slash) {
      *slash = 0;
      int fd = w_fs_open_plain(bottom, norm, W_FS_DIRFLAGS);
      if (fd >= 0) {
        size_t dn = (size_t)(slash - norm);
        if (rn + 1 + dn + 1 > pcap) { pcap = rn + dn + 256; phys = (char *)realloc(phys, pcap); if (!phys) w_sb_oom(); }
        size_t cur = rn;
        if (!(cur == 1 && phys[0] == '/')) phys[cur++] = '/';
        memcpy(phys + cur, norm, dn + 1);
        depth = 1; fds[1] = fd; plen[1] = cur + dn;
        at_i = dn + 1;
        fast = w_sb_strndup(norm, dn);
      }
      *slash = '/';
    }
  }
  int links = 0, ok = 0;
  char *link = (char *)w_sb_alloc(PATH_MAX + 1);
  char name[NAME_MAX + 1];
  for (;;) {
    while (rest[at_i] == '/') at_i++;
    if (!rest[at_i]) { at->name = w_sb_strndup(".", 1); ok = 1; break; }
    size_t j = at_i;
    while (rest[j] && rest[j] != '/') j++;
    size_t n = j - at_i;
    if (n > NAME_MAX) { e->kind = 2; snprintf(e->msg, sizeof e->msg, "fs: `%.*s`: %s", (int)len, rel, strerror(ENAMETOOLONG)); break; }
    memcpy(name, rest + at_i, n); name[n] = 0;
    size_t k = j;
    while (rest[k] == '/') k++;
    int last = rest[k] == 0;
    at_i = j;
    if (strcmp(name, ".") == 0) continue;
    if (strcmp(name, "..") == 0) {
      if (depth == 0) { w_fs_outside(e); break; }
      close(fds[depth]);
      depth--;
      phys[plen[depth]] = 0;
      continue;
    }
    ssize_t ln = -1;
    errno = 0;
    if (!last) {
      int nfd = openat(fds[depth], name, W_FS_DIRFLAGS | O_NOFOLLOW);
      if (nfd >= 0) {
        if (depth + 1 >= cap) {
          cap *= 2;
          fds = (int *)realloc(fds, sizeof(int) * (size_t)cap);
          plen = (size_t *)realloc(plen, sizeof(size_t) * (size_t)cap);
          if (!fds || !plen) w_sb_oom();
        }
        size_t cur = plen[depth], need = cur + 1 + n + 1;
        if (need > pcap) { pcap = need * 2; phys = (char *)realloc(phys, pcap); if (!phys) w_sb_oom(); }
        if (!(cur == 1 && phys[0] == '/')) phys[cur++] = '/';
        memcpy(phys + cur, name, n + 1);
        depth++;
        fds[depth] = nfd; plen[depth] = cur + n;
        continue;
      }
      ln = readlinkat(fds[depth], name, link, PATH_MAX);
      if (ln < 0 && w_fs_link_out()) { w_fs_outside(e); break; }
      if (ln < 0) { w_fs_missing(e, how, rel, len); break; }
    } else {
      if (how & W_FS_EXIST) {
        struct stat st;
        if (fstatat(fds[depth], name, &st, AT_SYMLINK_NOFOLLOW) != 0) { w_fs_missing(e, 0, rel, len); break; }
        if (S_ISLNK(st.st_mode) && (how & W_FS_FOLLOW)) {
          ln = readlinkat(fds[depth], name, link, PATH_MAX);
          if (ln < 0 && w_fs_link_out()) { w_fs_outside(e); break; }
          if (ln < 0) {
            /* it stopped being a link just now: look again */
            if (++links > W_FS_MAX_LINKS) { w_fs_missing(e, how, rel, len); break; }
            at_i -= n;
            continue;
          }
        }
      } else if (how & W_FS_FOLLOW) ln = readlinkat(fds[depth], name, link, PATH_MAX);
      if (ln < 0 && w_fs_link_out()) { w_fs_outside(e); break; }
      if (ln < 0) { at->name = w_sb_strndup(name, n); ok = 1; break; }
    }
    /* a link: walk its target, then what was left */
    if (++links > W_FS_MAX_LINKS || ln == 0) { w_fs_missing(e, how, rel, len); break; }
    link[ln] = 0;
    const char *t = link;
    char *real = NULL;
    if (t[0] == '/') {
      if (!w_fs_inside(root, t)) {
        /* a path to the root through other links (/tmp for /private/tmp):
           only to find which name inside the root it means */
        real = realpath(t, NULL);
        if (!real || !w_fs_inside(root, real)) { free(real); w_fs_outside(e); break; }
        t = real;
      }
      t += strcmp(root, "/") == 0 ? 0 : rn;
      while (depth > 0) close(fds[depth--]);
      phys[rn] = 0;
    }
    const char *pre = "";
    if (fast) {
      /* the link is in a level opened as several names at once, where `..`
         could not go back one name: walk those names again one by one */
      if (link[0] != '/') pre = fast;
      if (depth == 1) { close(fds[1]); depth = 0; phys[rn] = 0; }
    }
    size_t pl = strlen(pre), tl = strlen(t), rl = strlen(rest + at_i);
    char *nr = (char *)w_sb_alloc(pl + 1 + tl + 1 + rl + 1);
    memcpy(nr, pre, pl); nr[pl] = '/';
    memcpy(nr + pl + 1, t, tl); nr[pl + 1 + tl] = '/';
    memcpy(nr + pl + 1 + tl + 1, rest + at_i, rl + 1);
    free(fast); fast = NULL;
    free(real);
    free(rest);
    rest = nr; at_i = 0;
  }
  free(link); free(rest); free(fast);
  if (ok) {
    at->dfd = fds[depth];
    at->own = depth > 0 || !borrowed;
    at->dir = w_sb_strndup(phys, strlen(phys));
    depth--;
  }
  for (int i = depth; i >= 0; i--) if (i > 0 || !borrowed) close(fds[i]);
  free(fds); free(plen); free(phys);
  if (!ok) { w_fs_at_free(at); return -1; }
  return 0;
}

static void w_fs_sys(WFsErr *e, const char *rel, size_t len, int err) {
  e->kind = w_io_kind(err);
  snprintf(e->msg, sizeof e->msg, "fs: `%.*s`: %s", (int)len, rel, strerror(err));
}

/* Told of every write to a file, and of every name made (as a block), before
   it happens, when what is written has a limit. */
static void (*w_fs_charge)(int64_t n);
static void w_fs_charge_name(void) { if (w_fs_charge) w_fs_charge(4096); }

/* Open a file for reading (W_FS_READ), writing from the start or appending;
   the descriptor, or -1 with e set. A directory is not read. */
enum { W_FS_READ, W_FS_WRITE, W_FS_APPEND };
static int w_fs_open_st(const char *top, const char *root, const char *rel, size_t len, int mode, struct stat *st, WFsErr *e) {
  int far;
  if (mode != W_FS_READ) w_fs_charge_name();
  if (w_fs_far(W_FAR_OPEN, root, rel, len, NULL, 0, mode, e, &far)) {
    if (far >= 0 && mode == W_FS_READ && fstat(far, st) != 0) st->st_mode = 0;
    return far;
  }
  int how = mode == W_FS_READ ? W_FS_FOLLOW : (W_FS_FOLLOW | W_FS_CREATE);
  int flags = mode == W_FS_READ ? O_RDONLY : mode == W_FS_WRITE ? (O_WRONLY | O_CREAT | O_TRUNC) : (O_WRONLY | O_CREAT | O_APPEND);
  for (int tries = 0;; tries++) {
    WFsAt at;
    if (w_fs_at(top, root, rel, len, how, &at, e) != 0) return -1;
    int fd = openat(at.dfd, at.name, flags | O_NOFOLLOW | O_CLOEXEC | O_NOCTTY, 0666);
    int err = errno;
    if (fd < 0 && err == ELOOP && tries < 8) { w_fs_at_free(&at); continue; } /* became a link: walk again */
    if (fd >= 0 && mode == W_FS_READ) {
      if (fstat(fd, st) != 0) st->st_mode = 0;
      if (S_ISDIR(st->st_mode)) { close(fd); fd = -1; err = EISDIR; }
    }
    if (fd < 0) {
      e->kind = w_io_kind(err);
      if (err == ENOENT && mode == W_FS_READ) w_fs_missing(e, 0, rel, len);
      else snprintf(e->msg, sizeof e->msg, "%s: %s", at.shown, strerror(err));
    }
    w_fs_at_free(&at);
    return fd;
  }
}
static int w_fs_open(const char *top, const char *root, const char *rel, size_t len, int mode, WFsErr *e) {
  struct stat st;
  return w_fs_open_st(top, root, rel, len, mode, &st, e);
}
/* Most paths have no symbolic link in them, so the kernel is asked for the
   whole of one in one step, below the granted directory and through no
   link. The path from there goes to `path` ("" for that directory itself),
   and what is returned is the directory's descriptor, not to be closed; -1
   when there is no such step, -2 with e set when `rel` is refused. Where
   the step fails, for any reason but that nothing is there, w_fs_at says
   what the path is. */
static int w_fs_one_step(const char *top, const char *root, const char *rel, size_t len, char *path, size_t cap, WFsErr *e) {
  size_t tn = strcmp(top, "/") == 0 ? 0 : strlen(top), rn = strlen(root);
  if (!w_fs_inside(top, root) || rn - tn + len + 3 > cap) return -1;
  char *norm = w_fs_norm(rel, len, e);
  if (!norm) return -2;
  const char *below = root + tn;
  while (*below == '/') below++;
  /* the root itself has to be a directory: `b` as `b/.` */
  snprintf(path, cap, "%s%s%s", below, *below ? "/" : "", *norm || !*below ? norm : ".");
  free(norm);
  return w_fs_top_fd(top);
}
/* The same for reading, and what the file is in st. The path of a file
   opened in one step, from the granted directory, goes to `plain` if it
   fits in its `cap` bytes. */
static int w_fs_open_read(const char *top, const char *root, const char *rel, size_t len, struct stat *st, char *plain, size_t cap, WFsErr *e) {
#ifdef W_FAR_MOST
  if (__atomic_load_n(&w_fs_fars, __ATOMIC_ACQUIRE)) return w_fs_open_st(top, root, rel, len, W_FS_READ, st, e);
#endif
  char path[1024];
  int tfd = w_fs_one_step(top, root, rel, len, path, sizeof path, e);
  if (tfd == -2) return -1;
  if (tfd >= 0 && path[0]) {
    int fd = w_fs_open_plain(tfd, path, O_RDONLY | O_CLOEXEC | O_NOCTTY);
    if (fd >= 0) {
      if (fstat(fd, st) == 0 && !S_ISDIR(st->st_mode)) {
        size_t n = strlen(path) + 1;
        if (n <= cap) memcpy(plain, path, n);
        return fd;
      }
      close(fd);
    } else if (errno == ENOENT) { w_fs_missing(e, 0, rel, len); return -1; }
  }
  return w_fs_open_st(top, root, rel, len, W_FS_READ, st, e);
}
/* write all of data; 0, or an errno */
static int w_fs_write_all(int fd, const char *data, size_t n) {
  if (w_fs_charge) w_fs_charge((int64_t)n);
  while (n > 0) {
    ssize_t w = write(fd, data, n);
    if (w < 0 && errno == EINTR) continue;
    if (w <= 0) return w < 0 ? errno : EIO;
    data += w; n -= (size_t)w;
  }
  return 0;
}

/* A directory, open for listing; NULL with e set. */
static DIR *w_fs_opendir(const char *top, const char *root, const char *rel, size_t len, WFsErr *e) {
  int far;
  if (w_fs_far(W_FAR_LIST, root, rel, len, NULL, 0, 0, e, &far)) {
    DIR *d = far >= 0 ? fdopendir(far) : NULL;
    if (far >= 0 && !d) { close(far); w_fs_sys(e, rel, len, ENOMEM); }
    return d;
  }
  char path[1024];
  int tfd = w_fs_one_step(top, root, rel, len, path, sizeof path, e);
  if (tfd == -2) return NULL;
  if (tfd >= 0) {
    int fd = w_fs_open_plain(tfd, path[0] ? path : ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd >= 0) {
      DIR *d = fdopendir(fd);
      if (d) return d;
      close(fd);
    }
  }
  for (int tries = 0;; tries++) {
    WFsAt at;
    if (w_fs_at(top, root, rel, len, W_FS_FOLLOW | W_FS_EXIST, &at, e) != 0) return NULL;
    int fd = openat(at.dfd, at.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    int err = errno;
    w_fs_at_free(&at);
    if (fd < 0 && err == ELOOP && tries < 8) continue;
    DIR *d = fd >= 0 ? fdopendir(fd) : NULL;
    if (!d) {
      if (fd >= 0) close(fd);
      e->kind = 2;
      snprintf(e->msg, sizeof e->msg, "fs: `%.*s` is not a directory", (int)len, rel);
    }
    return d;
  }
}

/* The same, open only to look at names in it; -1 when there is no such step. */
static int w_fs_dir_plain(const char *top, const char *root, const char *rel, size_t len) {
  WFsErr e;
  char path[1024];
  int tfd = w_fs_one_step(top, root, rel, len, path, sizeof path, &e);
  return tfd < 0 ? -1 : w_fs_open_plain(tfd, path[0] ? path : ".", W_FS_DIRFLAGS);
}

/* What `path` names, in one step from dfd and through no link; or -1. */
static int w_fs_stat_plain(int dfd, const char *path, struct stat *st) {
#ifdef AT_SYMLINK_NOFOLLOW_ANY
  /* refuses a link on the way, but tells of one that is last: see below */
  if (fstatat(dfd, path, st, AT_SYMLINK_NOFOLLOW_ANY) != 0) return -1;
#else
  if (strchr(path, '/')) {
#ifdef O_PATH
    int fd = w_fs_open_plain(dfd, path, O_PATH | O_CLOEXEC);   /* looks, and needs no permission to read */
    if (fd < 0) return -1;
    int rc = fstat(fd, st), err = errno;
    close(fd);
    errno = err;
    return rc;
#else
    errno = ENOSYS;   /* to open it could wait, or do something: the walk looks */
    return -1;
#endif
  }
  /* one name, with no directory on the way that could be a link */
  if (fstatat(dfd, path, st, AT_SYMLINK_NOFOLLOW) != 0) return -1;
#endif
  if (S_ISLNK(st->st_mode)) { errno = ELOOP; return -1; }
  return 0;
}
/* What a path names, following links; -1 with e set when it does not exist. */
static int w_fs_stat(const char *top, const char *root, const char *rel, size_t len, struct stat *st, WFsErr *e) {
  char path[1024];
  int tfd = w_fs_one_step(top, root, rel, len, path, sizeof path, e);
  if (tfd == -2) return -1;
  if (tfd >= 0) {
    if (w_fs_stat_plain(tfd, path[0] ? path : ".", st) == 0) return 0;
    if (errno == ENOENT) { w_fs_missing(e, 0, rel, len); return -1; }
  }
  for (int tries = 0;; tries++) {
    WFsAt at;
    if (w_fs_at(top, root, rel, len, W_FS_FOLLOW | W_FS_EXIST, &at, e) != 0) return -1;
    int rc = fstatat(at.dfd, at.name, st, AT_SYMLINK_NOFOLLOW);
    int err = errno;
    w_fs_at_free(&at);
    if (rc == 0 && S_ISLNK(st->st_mode) && tries < 8) continue;
    if (rc != 0) { w_fs_sys(e, rel, len, err); return -1; }
    return 0;
  }
}

/* The entry a path names, not following a final link, after checking the
   path as the operation always has (a link out of the root is refused even
   though only the link itself is touched). */
static int w_fs_entry(const char *top, const char *root, const char *rel, size_t len, int check, WFsAt *at, WFsErr *e) {
  WFsAt c;
  if (w_fs_at(top, root, rel, len, check, &c, e) != 0) return -1;
  w_fs_at_free(&c);
  return w_fs_at(top, root, rel, len, check & W_FS_CREATE, at, e);
}

/* A file or an empty directory; never the root. A link goes wherever it
   leads: it is an entry of a directory inside, and what it names stays. */
static int w_fs_remove(const char *top, const char *root, const char *rel, size_t len, WFsErr *e) {
  int far;
  if (w_fs_far(W_FAR_REMOVE, root, rel, len, NULL, 0, 0, e, &far)) return far;
  WFsAt at;
  if (w_fs_entry(top, root, rel, len, W_FS_EXIST, &at, e) != 0) return -1;
  if (at.is_root) { w_fs_at_free(&at); e->kind = 1; snprintf(e->msg, sizeof e->msg, "fs: cannot remove the granted directory itself"); return -1; }
  struct stat st;
  int rc = fstatat(at.dfd, at.name, &st, AT_SYMLINK_NOFOLLOW);
  if (rc == 0) rc = unlinkat(at.dfd, at.name, S_ISDIR(st.st_mode) ? AT_REMOVEDIR : 0);
  int err = errno;
  w_fs_at_free(&at);
  if (rc != 0) { w_fs_sys(e, rel, len, err); return -1; }
  return 0;
}

static int w_fs_mkdir(const char *top, const char *root, const char *rel, size_t len, WFsErr *e) {
  int far;
  w_fs_charge_name();
  if (w_fs_far(W_FAR_MKDIR, root, rel, len, NULL, 0, 0, e, &far)) return far;
  WFsAt at;
  if (w_fs_entry(top, root, rel, len, W_FS_FOLLOW | W_FS_CREATE, &at, e) != 0) return -1;
  int rc = mkdirat(at.dfd, at.name, 0755);
  int err = errno;
  w_fs_at_free(&at);
  if (rc != 0) { w_fs_sys(e, rel, len, err); return -1; }
  return 0;
}

/* A file that was not there, with these bytes and on the disk (fsync) before
   this returns; one that is there, a link too, is left alone and an error. */
static int w_fs_open_new(const char *top, const char *root, const char *rel, size_t len, WFsAt *at, WFsErr *e) {
  if (w_fs_entry(top, root, rel, len, W_FS_CREATE, at, e) != 0) return -1;
  int fd = openat(at->dfd, at->name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_NOCTTY, 0666);
  if (fd < 0) { w_fs_sys(e, rel, len, errno); w_fs_at_free(at); }
  return fd;
}
static int w_fs_write_new(const char *top, const char *root, const char *rel, size_t len, const char *data, size_t n, WFsErr *e) {
  WFsAt at = { -1, NULL, NULL, NULL, 0, 0 };
  w_fs_charge_name();
  int fd, there = w_fs_far(W_FAR_NEW, root, rel, len, NULL, 0, 0, e, &fd);
  if (!there) fd = w_fs_open_new(top, root, rel, len, &at, e);
  if (fd < 0) return -1;
  int err = w_fs_write_all(fd, data, n);
  if (!err && fsync(fd) != 0 && errno != EINVAL && errno != ENOTSUP) err = errno;   /* some file systems have none */
  if (close(fd) != 0 && !err) err = errno;
  if (err) {
    WFsErr less;
    if (there) w_fs_remove(top, root, rel, len, &less); else unlinkat(at.dfd, at.name, 0);
  }
  w_fs_at_free(&at);
  if (err) { w_fs_sys(e, rel, len, err); return -1; }
  return 0;
}

/* A symbolic link with this text, where nothing was. */
static int w_fs_make_link(const char *top, const char *root, const char *rel, size_t len, const char *to, WFsErr *e) {
  int far;
  w_fs_charge_name();
  if (w_fs_far(W_FAR_LINK, root, rel, len, to, strlen(to), 0, e, &far)) return far;
  WFsAt at;
  if (w_fs_entry(top, root, rel, len, W_FS_CREATE, &at, e) != 0) return -1;
  int err = symlinkat(to, at.dfd, at.name) != 0 ? errno : 0;
  w_fs_at_free(&at);
  if (err) { w_fs_sys(e, rel, len, err); return -1; }
  return 0;
}

/* Move `from` to `to` in one step, replacing what is at `to`; never the root. */
static int w_fs_rename(const char *top, const char *root, const char *from, size_t fl, const char *to, size_t tl, WFsErr *e) {
  int far;
  if (w_fs_far(W_FAR_RENAME, root, from, fl, to, tl, 0, e, &far)) return far;
  WFsAt a, b;
  if (w_fs_entry(top, root, from, fl, W_FS_FOLLOW | W_FS_EXIST, &a, e) != 0) return -1;
  if (w_fs_entry(top, root, to, tl, W_FS_FOLLOW | W_FS_CREATE, &b, e) != 0) { w_fs_at_free(&a); return -1; }
  int rc = -1, err = 0;
  if (a.is_root || b.is_root) { e->kind = 1; snprintf(e->msg, sizeof e->msg, "fs: cannot rename the granted directory itself"); }
  else {
    rc = renameat(a.dfd, a.name, b.dfd, b.name);
    err = errno;
    if (rc != 0) w_fs_sys(e, from, fl, err);
  }
  w_fs_at_free(&a); w_fs_at_free(&b);
  return rc == 0 ? 0 : -1;
}

/* Copy `from` (following links) to `to`: the bytes, 64 KB at a time, and
   the permission bits, the executable ones with them. The copy is written
   under a temporary name beside `to` and renamed over it, so a copy that
   fails leaves `to` as it was. `to` is walked as rename walks it: a link
   there that leads out of the root is refused, and one inside it is
   replaced, never written through. */
static int w_fs_copy(const char *top, const char *root, const char *from, size_t fl, const char *to, size_t tl, WFsErr *e) {
  int far;
  if (w_fs_far(W_FAR_COPY, root, from, fl, to, tl, 0, e, &far)) return far;
  static unsigned long seq;
  int in = w_fs_open(top, root, from, fl, W_FS_READ, e);
  if (in < 0) return -1;
  struct stat st;
  if (fstat(in, &st) != 0) { int err = errno; close(in); w_fs_sys(e, from, fl, err); return -1; }
  WFsAt b;
  if (w_fs_entry(top, root, to, tl, W_FS_FOLLOW | W_FS_CREATE, &b, e) != 0) { close(in); return -1; }
  if (b.is_root) {
    close(in); w_fs_at_free(&b);
    e->kind = 1; snprintf(e->msg, sizeof e->msg, "fs: cannot copy over the granted directory itself");
    return -1;
  }
  w_fs_charge_name();
  char tmp[64];
  int out = -1, err = 0;
  for (int i = 0; i < 100; i++) {
    snprintf(tmp, sizeof tmp, ".limen-copy-%ld-%lu", (long)getpid(), __atomic_add_fetch(&seq, 1, __ATOMIC_RELAXED));
    out = openat(b.dfd, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_NOCTTY, (mode_t)(st.st_mode & 0777));
    if (out >= 0 || errno != EEXIST) break;
  }
  if (out < 0) { err = errno; close(in); w_fs_at_free(&b); w_fs_sys(e, to, tl, err); return -1; }
  char *buf = (char *)w_sb_alloc(65536);
  for (;;) {
    ssize_t k = read(in, buf, 65536);
    if (k < 0 && errno == EINTR) continue;
    if (k < 0) { err = errno; break; }
    if (k == 0) break;
    if ((err = w_fs_write_all(out, buf, (size_t)k)) != 0) break;
  }
  free(buf);
  close(in);
  if (close(out) != 0 && !err) err = errno;
  if (!err && renameat(b.dfd, tmp, b.dfd, b.name) != 0) err = errno;
  if (err) unlinkat(b.dfd, tmp, 0);
  w_fs_at_free(&b);
  if (err) { w_fs_sys(e, to, tl, err); return -1; }
  return 0;
}

/* The file `rel` names, open for changing its times or mode through the
   descriptor: walked as write walks it, so a final link inside the root is
   followed and one leading out is refused; with `create`, an empty file is
   made when nothing is there. -1 with e set. */
static int w_fs_open_entry(const char *top, const char *root, const char *rel, size_t len, int create, WFsErr *e) {
  int far;
  if (create) w_fs_charge_name();
  if (w_fs_far(W_FAR_ENTRY, root, rel, len, NULL, 0, create, e, &far)) return far;
  for (int tries = 0;; tries++) {
    WFsAt at;
    if (w_fs_at(top, root, rel, len, W_FS_FOLLOW | (create ? W_FS_CREATE : W_FS_EXIST), &at, e) != 0) return -1;
    int base = O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY;
    int fd = openat(at.dfd, at.name, O_RDONLY | base);
    if (fd < 0 && errno == EACCES) fd = openat(at.dfd, at.name, O_WRONLY | base);
    if (fd < 0 && errno == ENOENT && create) fd = openat(at.dfd, at.name, O_WRONLY | O_CREAT | base, 0666);
    int err = errno;
    w_fs_at_free(&at);
    if (fd >= 0) return fd;
    if (err == ELOOP && tries < 8) continue; /* became a link: walk again */
    if (err == ENOENT) w_fs_missing(e, 0, rel, len);
    else w_fs_sys(e, rel, len, err);
    return -1;
  }
}

/* Set the modified (and accessed) time to now, making an empty file when
   nothing is there. */
static int w_fs_touch(const char *top, const char *root, const char *rel, size_t len, WFsErr *e) {
  int fd = w_fs_open_entry(top, root, rel, len, 1, e);
  if (fd < 0) return -1;
  int rc = futimens(fd, NULL), err = errno;
  close(fd);
  if (rc != 0) { w_fs_sys(e, rel, len, err); return -1; }
  return 0;
}

/* Set or clear all three execute bits. */
static int w_fs_set_executable(const char *top, const char *root, const char *rel, size_t len, int on, WFsErr *e) {
  int fd = w_fs_open_entry(top, root, rel, len, 0, e);
  if (fd < 0) return -1;
  struct stat st;
  int rc = fstat(fd, &st);
  if (rc == 0) rc = fchmod(fd, (mode_t)((on ? st.st_mode | 0111 : st.st_mode & ~(mode_t)0111) & 07777));
  int err = errno;
  close(fd);
  if (rc != 0) { w_fs_sys(e, rel, len, err); return -1; }
  return 0;
}

/* The text of the link `rel` names, not following it (links on the way to
   it are walked as always); malloc'd, with its length in *n, or NULL with
   e set. */
static char *w_fs_read_link(const char *top, const char *root, const char *rel, size_t len, size_t *n, WFsErr *e) {
  WFsAt at;
  if (w_fs_at(top, root, rel, len, W_FS_EXIST, &at, e) != 0) return NULL;
  char *buf = (char *)w_sb_alloc(PATH_MAX + 1);
  ssize_t k = readlinkat(at.dfd, at.name, buf, PATH_MAX);
  int err = errno;
  w_fs_at_free(&at);
  if (k < 0) {
    free(buf);
    if (err == EINVAL) { e->kind = 2; snprintf(e->msg, sizeof e->msg, "fs: `%.*s` is not a symbolic link", (int)len, rel); }
    else w_fs_sys(e, rel, len, err);
    return NULL;
  }
  buf[k] = 0;
  *n = (size_t)k;
  return buf;
}

/* The absolute path of `rel`, checked as for writing (its directory must
   exist), for handing to C: the real directory and the last name, so no
   link on the way can be swapped later. malloc'd, or NULL with e set. */
static char *w_fs_full_path(const char *top, const char *root, const char *rel, size_t len, WFsErr *e) {
  WFsAt at;
  if (w_fs_entry(top, root, rel, len, W_FS_FOLLOW | W_FS_CREATE, &at, e) != 0) return NULL;
  char *p;
  if (at.is_root) p = w_sb_strndup(root, strlen(root));
  else {
    size_t n = strlen(at.dir) + strlen(at.name) + 2;
    p = (char *)w_sb_alloc(n);
    snprintf(p, n, "%s%s%s", at.dir, strcmp(at.dir, "/") == 0 ? "" : "/", at.name);
  }
  w_fs_at_free(&at);
  return p;
}

/* The root of `under(rel)`: the real path it names now, or (when it does
   not exist yet) the path itself; NULL when it is not inside the root. */
static char *w_fs_under(const char *top, const char *root, const char *rel, size_t len) {
  WFsErr e;
  WFsAt at;
  if (w_fs_at(top, root, rel, len, W_FS_FOLLOW, &at, &e) != 0) {
    if (e.kind == 1 || memchr(rel, 0, len)) return NULL;
    char *norm = w_fs_norm(rel, len, &e);
    if (!norm) return NULL;
    size_t n = strlen(root) + strlen(norm) + 2;
    char *p = (char *)w_sb_alloc(n);
    snprintf(p, n, norm[0] ? "%s%s%s" : "%s", root, strcmp(root, "/") == 0 ? "" : "/", norm);
    free(norm);
    return p;
  }
  char *p;
  if (strcmp(at.name, ".") == 0) p = w_sb_strndup(at.dir, strlen(at.dir));
  else {
    size_t n = strlen(at.dir) + strlen(at.name) + 2;
    p = (char *)w_sb_alloc(n);
    snprintf(p, n, "%s%s%s", at.dir, strcmp(at.dir, "/") == 0 ? "" : "/", at.name);
  }
  w_fs_at_free(&at);
  return p;
}

#ifdef W_FAR_MOST
/* ---------- in the helper: the folders the user picked ---------- */
static WFsTop *w_fs_allowed;   /* only ever added to, by the one thread that asks the user */
static int w_fs_climbs(const char *p) {
  for (const char *q = p; (q = strstr(q, "/..")); q += 3) if (q[3] == 0 || q[3] == '/') return 1;
  return 0;
}
static void *w_fs_far_serve(void *arg) {
  (void)arg;
  char *b = (char *)w_sb_alloc(W_FAR_MOST + 1);
  for (;;) {
    ssize_t r = recv(5, b, W_FAR_MOST, 0);
    if (r < 0 && errno == EINTR) continue;
    if (r <= 0) return NULL;   /* the program has gone, and this goes too (limen_ui_files.h) */
    WFsFar q;
    WFsErr e;
    memset(&e, 0, sizeof e);   /* all of it goes to the program */
    int fd = -1, bad = 1;
    char *s[4] = { NULL, NULL, NULL, NULL };
    size_t left = (size_t)r, at = sizeof q;
    e.kind = 2;
    snprintf(e.msg, sizeof e.msg, "fs: the helper was asked for something else");
    if (left >= sizeof q) {
      memcpy(&q, b, sizeof q);
      left -= sizeof q;
      int i = 0;
      for (; i < 4 && q.len[i] <= left; i++) { s[i] = w_sb_strndup(b + at, q.len[i]); at += q.len[i]; left -= q.len[i]; }
      WFsTop *t = i == 4 ? __atomic_load_n(&w_fs_allowed, __ATOMIC_ACQUIRE) : NULL;
      while (t && strcmp(t->path, s[0]) != 0) t = t->next;
      /* the program's own roots never have a `..`, which would climb out */
      if (t && !w_fs_climbs(s[1])) {
        const char *top = t->path, *root = s[1], *rel = s[2];
        size_t len = q.len[2];
        WFsAt in;
        DIR *d;
        switch (q.op) {
          case W_FAR_OPEN: if (q.mode >= W_FS_READ && q.mode <= W_FS_APPEND) bad = (fd = w_fs_open(top, root, rel, len, q.mode, &e)) < 0; break;
          case W_FAR_LIST:
            d = w_fs_opendir(top, root, rel, len, &e);
            bad = !d;
            if (d) { fd = fcntl(dirfd(d), F_DUPFD_CLOEXEC, 0); closedir(d); }
            break;
          case W_FAR_REMOVE: bad = w_fs_remove(top, root, rel, len, &e); break;
          case W_FAR_MKDIR: bad = w_fs_mkdir(top, root, rel, len, &e); break;
          case W_FAR_NEW: bad = (fd = w_fs_open_new(top, root, rel, len, &in, &e)) < 0; if (!bad) w_fs_at_free(&in); break;
          case W_FAR_LINK: bad = w_fs_make_link(top, root, rel, len, s[3], &e); break;
          case W_FAR_RENAME: bad = w_fs_rename(top, root, rel, len, s[3], q.len[3], &e); break;
          case W_FAR_COPY: bad = w_fs_copy(top, root, rel, len, s[3], q.len[3], &e); break;
          case W_FAR_ENTRY: bad = (fd = w_fs_open_entry(top, root, rel, len, q.mode != 0, &e)) < 0; break;
        }
      }
    }
    if (!bad) e.kind = 0;
    struct iovec v = { &e, sizeof e };
    w_fs_far_put(5, &v, 1, fd);
    if (fd >= 0) close(fd);
    for (int i = 0; i < 4; i++) free(s[i]);
  }
}
static void w_fs_far_allow(const char *dir) {
  WFsTop *had = w_fs_allowed;
  for (WFsTop *t = had; t; t = t->next) if (strcmp(t->path, dir) == 0) return;
  w_fs_top_more(dir);   /* that directory from now on, whatever has its name later */
  WFsTop *t = (WFsTop *)w_sb_alloc(sizeof *t);
  t->path = w_sb_strndup(dir, strlen(dir));
  t->fd = -1;
  t->next = had;
  __atomic_store_n(&w_fs_allowed, t, __ATOMIC_RELEASE);
  pthread_t th;
  if (!had && pthread_create(&th, NULL, w_fs_far_serve, NULL) == 0) pthread_detach(th);
}
#else
static void w_fs_far_allow(const char *dir) { (void)dir; }
#endif
