/* The std `ui` module's file dialogs, the part both backends share; it is
   pasted into limen_ui_gtk.c and limen_ui_mac.m (selfhost/native.lmn).
   limen_ui_ios.m takes it with UI_NO_HELPER: iOS has its own dialogs, in the
   program, so there it is only what was picked that is shared.

   A program inside the sandbox cannot look around the disk, and so cannot
   show the user a dialog that does. So under `--grant ui=files` the program
   starts itself once more before it enters the sandbox, as a helper that
   does nothing but show dialogs: the program sends it what to ask, the user
   picks, and the helper opens that one file and passes the descriptor back
   (SCM_RIGHTS). What comes back is all the program gets. The helper goes
   when the program does.

   A request is a length, then the kind of dialog ('o' to read a file, 'e'
   to read and write one, 's' to save), the title, the name to suggest and
   the endings to show, one to a line, each ended by a 0. An answer is a
   length, then 'f' and the file's name, with the descriptor, 'n' for none
   or 'e' and what went wrong.

   'd' asks for a folder. There a descriptor would not do: the program goes
   through all that is in it, and the sandbox refuses that whatever it holds
   open. The answer is 'd' and three texts with a \x1f between: what widens the
   program's sandbox by that folder (the runtime's `picked`), the name of the
   file in it that was pointed at, or nothing, and where the folder is. On
   Linux nothing widens a sandbox, so there the helper goes on to do what the
   program asks of that folder's files (limen_sandbox.h).

   'g' has the paths of files that the user gave a window, dropped or pasted,
   one to a line in the name's place. The helper can't know that they did: a
   program can put any path on the clipboard and say so. So it opens them and
   asks the user, by where they really are, before the first is handed over;
   'h' asks for the next, until there is none.

   'p' prints: the title is the document's, the name's place has how many
   bytes of a PDF follow the request, and the answer is an empty 't', or 'n'
   when the user would not. The dialog and the printer are out of the
   sandbox's reach too.

   Under `--grant ui=recent` the helper is called UI_RECENT_NAME and writes
   down the folders the user picks, for the next time the program runs: where
   the sandbox keeps the program from, by where the program itself is. 'r'
   asks which they are, the last one first: 't' and their paths, one to a
   line. 'a' has one of them in the name's place, and is answered as 'd' is,
   without a dialog: that the user picked it once is what allows it, so any
   other path is an error. 'x' has it forget them all, and is answered with
   an empty 't'. */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <limits.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#ifndef UI_NO_HELPER
extern char *sandbox_extension_issue_file(const char *kind, const char *path, uint32_t flags);
#endif
#endif
extern char **environ;
#define UI_FILES_NAME "limen-ui-files"   /* the helper's argv[0] */
#define UI_FILES_MAX (1 << 20)           /* a request or an answer, in bytes */
#define UI_RECENT_NAME "limen-ui-recent"
#define UI_PRINT_MAX (1 << 29)           /* what is printed */
static pthread_mutex_t uf_mu = PTHREAD_MUTEX_INITIALIZER;

#ifndef UI_NO_HELPER
static int ui_files_put(int fd, const void *p, size_t n) {
  for (const char *c = p; n > 0;) {
    ssize_t r = write(fd, c, n);
    if (r < 0 && errno == EINTR) continue;
    if (r <= 0) return -1;
    c += r;
    n -= (size_t)r;
  }
  return 0;
}
/* n bytes, and the descriptor that comes with them, if one does */
static int ui_files_get(int fd, void *p, size_t n, int *file) {
  for (char *c = p; n > 0;) {
    union { struct cmsghdr h; char room[CMSG_SPACE(sizeof(int))]; } u;
    struct iovec v = { c, n };
    struct msghdr m = { .msg_iov = &v, .msg_iovlen = 1, .msg_control = u.room, .msg_controllen = sizeof u.room };
    ssize_t r = recvmsg(fd, &m, 0);
    if (r < 0 && errno == EINTR) continue;
    if (r <= 0) return -1;
    struct cmsghdr *h = CMSG_FIRSTHDR(&m);
    if (h && h->cmsg_level == SOL_SOCKET && h->cmsg_type == SCM_RIGHTS && h->cmsg_len == CMSG_LEN(sizeof(int))) {
      int got;
      memcpy(&got, CMSG_DATA(h), sizeof got);
      fcntl(got, F_SETFD, FD_CLOEXEC);
      if (file && *file < 0) *file = got; else close(got);
    }
    c += r;
    n -= (size_t)r;
  }
  return 0;
}

/* ---------- the helper ---------- */

typedef struct { char kind; const char *title, *name, *kinds, *data; size_t size; } UiAsk;
/* The platform's: run the toolkit on this thread for good, and have it show
   one dialog, which ends in ui_files_picked. The second is called on
   another thread, once the first has been. */
static void ui_files_loop(void);
static void ui_files_show(const UiAsk *a);

static pthread_cond_t uf_cv = PTHREAD_COND_INITIALIZER;
static int uf_started, uf_done;   /* under uf_mu */
static char *uf_path, *uf_why;
static void (*uf_allow)(const char *dir);

/* The user picked path, or nothing (NULL), or it could not be asked. */
static void ui_files_picked(const char *path, const char *why) {
  pthread_mutex_lock(&uf_mu);
  uf_path = path ? strdup(path) : NULL;
  uf_why = why ? strdup(why) : NULL;
  uf_done = 1;
  pthread_cond_broadcast(&uf_cv);
  pthread_mutex_unlock(&uf_mu);
}
static void ui_files_answer(int to, char kind, const char *text, int file) {
  uint32_t n = (uint32_t)strlen(text) + 1;
  if (n > UI_FILES_MAX) n = UI_FILES_MAX;
  union { struct cmsghdr h; char room[CMSG_SPACE(sizeof(int))]; } u;
  memset(&u, 0, sizeof u);
  struct iovec v = { &n, sizeof n };
  struct msghdr m = { .msg_iov = &v, .msg_iovlen = 1 };
  if (file >= 0) {
    m.msg_control = u.room;
    m.msg_controllen = CMSG_SPACE(sizeof(int));
    struct cmsghdr *h = CMSG_FIRSTHDR(&m);
    h->cmsg_level = SOL_SOCKET;
    h->cmsg_type = SCM_RIGHTS;
    h->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(h), &file, sizeof file);
  }
  ssize_t r;
  do r = sendmsg(to, &m, 0); while (r < 0 && errno == EINTR);
  if (r != (ssize_t)sizeof n || ui_files_put(to, &kind, 1) != 0 || ui_files_put(to, text, n - 1) != 0) _exit(0);
}
static void ui_files_open(int to, char kind, const char *path) {
  const char *slash = strrchr(path, '/'), *name = slash ? slash + 1 : path;
  int flags = kind == 'o' ? O_RDONLY : kind == 'e' ? O_RDWR : O_RDWR | O_CREAT;
  /* a pipe with no writer must not stop it */
  int fd = open(path, flags | O_CLOEXEC | O_NONBLOCK | O_NOCTTY, 0666);
  struct stat st;
  char why[1200];
  if (fd < 0) snprintf(why, sizeof why, "%s: %s", name, strerror(errno));
  else if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) snprintf(why, sizeof why, "%s: not a file", name);
  else {
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK);
    ui_files_answer(to, 'f', name, fd);
    close(fd);
    return;
  }
  if (fd >= 0) close(fd);
  ui_files_answer(to, 'e', why, -1);
}
static void ui_recent_put(const char *dir, int in);
static void ui_files_folder(int to, const char *path) {
  struct stat st;
  char *dir = realpath(path, NULL), why[1200];
  const char *file = "", *slash;
  if (dir && stat(dir, &st) == 0 && !S_ISDIR(st.st_mode)) {   /* the folder this file is in */
    free(dir);
    slash = strrchr(path, '/');
    file = slash ? slash + 1 : path;
    char *over = strndup(path, slash && slash > path ? (size_t)(slash - path) : 1);
    dir = over ? realpath(over, NULL) : NULL;
    free(over);
  }
  char *token = NULL;
  if (!dir) snprintf(why, sizeof why, "%s: %s", path, strerror(errno));
  else if (strchr(file, '\x1f')) snprintf(why, sizeof why, "%s: not a name to open", file);
  else {
#ifdef __APPLE__
    token = sandbox_extension_issue_file("com.apple.app-sandbox.read-write", dir, 0);
#else
    if (uf_allow) uf_allow(dir);
    token = strdup("");
#endif
    if (!token) snprintf(why, sizeof why, "%s: the system does not give it away", dir);
  }
  if (token) {
    size_t n = strlen(token) + strlen(file) + strlen(dir) + 3;
    char *all = malloc(n);
    if (!all) abort();
    snprintf(all, n, "%s\x1f%s\x1f%s", token, file, dir);
    ui_recent_put(dir, 1);
    ui_files_answer(to, 'd', all, -1);
    free(all);
  } else ui_files_answer(to, 'e', why, -1);
  free(token);
  free(dir);
}
/* ---------- the folders that were picked before ---------- */

enum { UI_RECENT_MOST = 10 };
static int uf_recent;   /* whether they are kept; what follows is the serving thread's */
/* Makes the directories that a file is in. */
static void ui_recent_room(char *path) {
  for (char *p = path + 1; (p = strchr(p, '/')); p++) {
    *p = 0;
    mkdir(path, 0700);
    *p = '/';
  }
}
/* Where this program's are kept, and in `self` where the program is. */
static int ui_recent_at(char *at, size_t room, char *self) {
#ifdef __APPLE__
  char raw[PATH_MAX];
  uint32_t n = sizeof raw;
  if (_NSGetExecutablePath(raw, &n) != 0 || !realpath(raw, self)) return -1;
#else
  ssize_t n = readlink("/proc/self/exe", self, PATH_MAX - 1);
  if (n <= 0) return -1;
  self[n] = 0;
#endif
  uint64_t h = 14695981039346656037u;
  for (const char *c = self; *c; c++) h = (h ^ (unsigned char)*c) * 1099511628211u;
  const char *home = getenv("HOME");
#ifndef __APPLE__
  const char *state = getenv("XDG_STATE_HOME");
  int k = state && *state == '/' ? snprintf(at, room, "%s/limen/recent/%016llx", state, (unsigned long long)h)
        : home && *home == '/' ? snprintf(at, room, "%s/.local/state/limen/recent/%016llx", home, (unsigned long long)h) : -1;
#else
  int k = home && *home == '/' ? snprintf(at, room, "%s/Library/Application Support/Limen/recent/%016llx", home, (unsigned long long)h) : -1;
#endif
  return k > 0 && (size_t)k < room ? 0 : -1;
}
/* The file: where the program is, and then the folders, one to a line. Gives
   those, "" without any. */
static char *ui_recent_read(void) {
  char at[PATH_MAX + 64], self[PATH_MAX];
  char *all = calloc(1, 1);
  if (!all) abort();
  if (!uf_recent || ui_recent_at(at, sizeof at, self) != 0) return all;
  int fd = open(at, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
  if (fd < 0) return all;
  size_t n = 0;
  char b[4096];
  for (ssize_t r; n < UI_FILES_MAX / 2 && (r = read(fd, b, sizeof b)) > 0;) {
    all = realloc(all, n + (size_t)r + 1);
    if (!all) abort();
    memcpy(all + n, b, (size_t)r);
    all[n += (size_t)r] = 0;
  }
  close(fd);
  size_t own = strlen(self);
  /* another program's, whose name gives the same number */
  if (strncmp(all, self, own) != 0 || all[own] != '\n') { all[0] = 0; return all; }
  memmove(all, all + own + 1, n - own);
  n = strlen(all);
  if (n && all[n - 1] == '\n') all[n - 1] = 0;
  return all;
}
static int ui_recent_has(const char *dir) {
  char *all = ui_recent_read(), *rest = all;
  int has = 0;
  for (char *p; (p = strsep(&rest, "\n"));) if (*p && strcmp(p, dir) == 0) has = 1;
  free(all);
  return has;
}
/* Puts a folder before the others, or takes it out. */
static void ui_recent_put(const char *dir, int in) {
  char at[PATH_MAX + 64], to[PATH_MAX + 80], self[PATH_MAX];
  if (!uf_recent || strchr(dir, '\n') || ui_recent_at(at, sizeof at, self) != 0 || strchr(self, '\n')) return;
  char *all = ui_recent_read(), *rest = all;
  ui_recent_room(at);
  snprintf(to, sizeof to, "%s.%ld", at, (long)getpid());
  int fd = open(to, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0600);
  FILE *f = fd >= 0 ? fdopen(fd, "w") : NULL;
  if (f) {
    int n = 0;
    fprintf(f, "%s\n", self);
    if (in) n = fprintf(f, "%s\n", dir) > 0;
    for (char *p; (p = strsep(&rest, "\n"));) if (*p && strcmp(p, dir) != 0 && n < UI_RECENT_MOST) { fprintf(f, "%s\n", p); n++; }
    if (fclose(f) != 0 || rename(to, at) != 0) unlink(to);
  } else if (fd >= 0) close(fd);
  free(all);
}
static void ui_recent_clear(void) {
  char at[PATH_MAX + 64], self[PATH_MAX];
  if (uf_recent && ui_recent_at(at, sizeof at, self) == 0) unlink(at);
}
/* One of them again. It has to be the folder it was: a link that has come to
   be there leads to one that nobody picked. */
static void ui_recent_open(int to, const char *path) {
  char *dir = NULL, why[1200];
  struct stat st;
  if (!ui_recent_has(path)) snprintf(why, sizeof why, "%s: not a folder that was picked here before", path);
  else if (!(dir = realpath(path, NULL)) || stat(dir, &st) != 0) {
    int e = errno;
    snprintf(why, sizeof why, "%s: %s", path, strerror(e));
    if (e == ENOENT || e == ENOTDIR) ui_recent_put(path, 0);
  } else if (strcmp(dir, path) != 0 || !S_ISDIR(st.st_mode)) {
    snprintf(why, sizeof why, "%s: not the folder it was", path);
    ui_recent_put(path, 0);
  } else {
    ui_files_folder(to, dir);
    free(dir);
    return;
  }
  free(dir);
  ui_files_answer(to, 'e', why, -1);
}
enum { UI_GIVEN_MOST = 8 };   /* no more than the question can name */
static int uf_given[UI_GIVEN_MOST], uf_givens, uf_gave;   /* the serving thread's own */
/* where the open file is, or -1; a path has less than n */
static int ui_files_where(int fd, char *at, size_t n) {
#ifdef __APPLE__
  (void)n;
  return fcntl(fd, F_GETPATH, at) == 0 ? 0 : -1;
#else
  char link[40];
  snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
  ssize_t k = readlink(link, at, n - 1);
  if (k <= 0 || (size_t)k == n - 1) return -1;
  at[k] = 0;
  return 0;
#endif
}
/* Opens those that are files, and says where they are, one to a line. */
static char *ui_files_hold(const char *paths) {
  while (uf_gave < uf_givens) close(uf_given[uf_gave++]);
  uf_givens = uf_gave = 0;
  size_t n = 0;
  char *shown = calloc(1, 1), *all = strdup(paths), *rest = all;
  if (!shown || !all) abort();
  for (char *p; (p = strsep(&rest, "\n")) && uf_givens < UI_GIVEN_MOST;) {
    char at[4096];   /* PATH_MAX is less */
    struct stat st;
    int fd = *p == '/' ? open(p, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY) : -1;
    if (fd < 0) continue;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || ui_files_where(fd, at, sizeof at) != 0 || strchr(at, '\n')) { close(fd); continue; }
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK);
    uf_given[uf_givens++] = fd;
    size_t k = strlen(at);
    shown = realloc(shown, n + k + 2);
    if (!shown) abort();
    if (n) shown[n++] = '\n';
    memcpy(shown + n, at, k + 1);
    n += k;
  }
  free(all);
  return shown;
}
/* the next of them, or none */
static void ui_files_next(int to) {
  if (uf_gave == uf_givens) { ui_files_answer(to, 'n', "", -1); return; }
  int fd = uf_given[uf_gave++];
  char at[4096] = "";
  if (ui_files_where(fd, at, sizeof at) != 0) at[0] = 0;
  const char *slash = strrchr(at, '/');
  ui_files_answer(to, 'f', slash ? slash + 1 : "file", fd);
  close(fd);
}
static void *ui_files_serve(void *arg) {
  (void)arg;
  uint32_t n;
  while (ui_files_get(3, &n, sizeof n, NULL) == 0) {
    char *b = n >= 4 && n <= UI_FILES_MAX ? malloc(n + 1) : NULL;
    if (!b || ui_files_get(3, b, n, NULL) != 0) break;
    b[n] = 0;
    UiAsk a = { b[0], b + 1, "", "", NULL, 0 };
    a.name = a.title + strlen(a.title) + 1;
    if (a.name >= b + n) break;
    a.kinds = a.name + strlen(a.name) + 1;
    if (a.kinds >= b + n) break;
    char *data = NULL;
    if (a.kind == 'p') {
      long long size = atoll(a.name);
      if (size < 1 || size > UI_PRINT_MAX || !(data = malloc((size_t)size)) || ui_files_get(3, data, (size_t)size, NULL) != 0) break;
      a.data = data;
      a.size = (size_t)size;
    }
    if (a.kind == 'x') { ui_recent_clear(); a.kind = 'r'; }
    if (a.kind == 'r') { char *all = ui_recent_read(); ui_files_answer(3, 't', all, -1); free(all); free(b); continue; }
    if (a.kind == 'a') { ui_recent_open(3, a.name); free(b); continue; }
    char *shown = NULL;
    if (a.kind == 'h') { ui_files_next(3); free(b); continue; }
    if (a.kind == 'g') {
      a.name = shown = ui_files_hold(a.name);
      if (!uf_givens) { ui_files_answer(3, 'n', "", -1); free(shown); free(b); continue; }
    }
    pthread_mutex_lock(&uf_mu);
    uf_done = 0;
    uf_started = 1;
    pthread_cond_broadcast(&uf_cv);
    pthread_mutex_unlock(&uf_mu);
    ui_files_show(&a);
    pthread_mutex_lock(&uf_mu);
    while (!uf_done) pthread_cond_wait(&uf_cv, &uf_mu);
    char *path = uf_path, *why = uf_why;
    pthread_mutex_unlock(&uf_mu);
    if (a.kind == 'g') {
      if (!path) free(ui_files_hold(""));
      ui_files_next(3);
    } else if (why) ui_files_answer(3, 'e', why, -1);
    else if (path && a.kind == 'p') ui_files_answer(3, 't', "", -1);
    else if (path && a.kind == 'd') ui_files_folder(3, path);
    else if (path) ui_files_open(3, a.kind, path);
    else ui_files_answer(3, 'n', "", -1);
    free(path);
    free(why);
    free(data);
    free(shown);
    free(b);
  }
  _exit(0);
}
/* the program holds the other end of 4 as long as it lives */
static void *ui_files_leave(void *arg) {
  (void)arg;
  char c;
  while (read(4, &c, 1) < 0 && errno == EINTR) {}
  _exit(0);
}
static void ui_files_help(const char *name, void (*allow)(const char *dir)) {
  uf_recent = strcmp(name, UI_RECENT_NAME) == 0;
  uf_allow = allow;
  pthread_t t;
  signal(SIGPIPE, SIG_IGN);
  if (pthread_create(&t, NULL, ui_files_leave, NULL) != 0 || pthread_create(&t, NULL, ui_files_serve, NULL) != 0) _exit(1);
  /* no toolkit until there is something to ask */
  pthread_mutex_lock(&uf_mu);
  while (!uf_started) pthread_cond_wait(&uf_cv, &uf_mu);
  pthread_mutex_unlock(&uf_mu);
  ui_files_loop();
  _exit(0);
}

/* ---------- the program ---------- */

static int uf_to = -1;            /* the helper */
static pthread_mutex_t uf_turn = PTHREAD_MUTEX_INITIALIZER;   /* one dialog at a time */

static const char *(*uf_picked)(const char *token, const char *dir);
/* Start the helper: before the sandbox, and before any thread. */
static void ui_files_start(const char *(*picked)(const char *token, const char *dir), int far, bool recent) {
  uf_picked = picked;
  char self[4096];
#ifdef __APPLE__
  uint32_t n = sizeof self;
  if (_NSGetExecutablePath(self, &n) != 0) return;
#else
  strcpy(self, "/proc/self/exe");
#endif
  int s[2], p[2], up[4];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, s) != 0) return;
  if (pipe(p) != 0) { close(s[0]); close(s[1]); return; }
  /* out of the way of the helper's 3 to 5 */
  int all[4] = { s[0], s[1], p[0], p[1] };
  for (int i = 0; i < 4; i++) up[i] = fcntl(all[i], F_DUPFD_CLOEXEC, 10);
  for (int i = 0; i < 4; i++) close(all[i]);
  posix_spawn_file_actions_t f;
  posix_spawn_file_actions_init(&f);
  posix_spawn_file_actions_adddup2(&f, up[1], 3);
  posix_spawn_file_actions_adddup2(&f, up[2], 4);
  if (far >= 0) posix_spawn_file_actions_adddup2(&f, far, 5);
  /* A pipe that the program writes to ends with the program, not with the
     helper: it can be a moment behind, or wait at a dialog. */
  posix_spawn_file_actions_addopen(&f, 0, "/dev/null", O_RDONLY, 0);
  posix_spawn_file_actions_addopen(&f, 1, "/dev/null", O_WRONLY, 0);
  char *argv[] = { recent ? UI_RECENT_NAME : UI_FILES_NAME, NULL };
  pid_t pid;
  if (posix_spawn(&pid, self, &f, NULL, argv, environ) == 0) uf_to = up[0]; else { close(up[0]); close(up[3]); }
  posix_spawn_file_actions_destroy(&f);
  close(up[1]);
  close(up[2]);
}

#endif /* !UI_NO_HELPER */

/* What was picked, by number. A number is never used again, so a file that
   was closed gives an error and not another file. */
/* `data`, when it is no file but bytes, `size` of them: a picture that was pasted */
typedef struct { char kind; int fd; char *text, *data; int64_t size; } Picked;
static Picked *uf_files;          /* under uf_mu, with uf_n */
static int uf_n;

static int ui_files_keep(char kind, int fd, char *text) {
  pthread_mutex_lock(&uf_mu);
  Picked *more = realloc(uf_files, sizeof *more * (size_t)(uf_n + 1));
  if (!more) abort();
  uf_files = more;
  uf_files[uf_n] = (Picked){ kind, fd, text, NULL, 0 };
  int id = uf_n++;
  pthread_mutex_unlock(&uf_mu);
  return id;
}
#ifndef UI_NO_HELPER
/* Show a dialog and wait for the user; the number of what they picked. */
static int64_t ui_files_ask(const char *kind, const char *title, const char *name, const char *kinds, const char *data, size_t size) {
  size_t a = strlen(title) + 1, b = strlen(name) + 1, c = strlen(kinds) + 1;
  uint32_t n = (uint32_t)(1 + a + b + c);
  if (a + b + c >= UI_FILES_MAX) return ui_files_keep('e', -1, strdup("the dialog's title and names are too long"));
  char *q = malloc(sizeof n + n);
  if (!q) abort();
  memcpy(q, &n, sizeof n);
  q[4] = kind[0];
  memcpy(q + 5, title, a);
  memcpy(q + 5 + a, name, b);
  memcpy(q + 5 + a + b, kinds, c);
  char *text = NULL;
  int fd = -1;
  pthread_mutex_lock(&uf_turn);
  if (uf_to >= 0) {
    if (ui_files_put(uf_to, q, sizeof n + n) == 0 && ui_files_put(uf_to, data, size) == 0 && ui_files_get(uf_to, &n, sizeof n, &fd) == 0 && n >= 1 && n <= UI_FILES_MAX) {
      text = malloc(n + 1);
      if (!text) abort();
      if (ui_files_get(uf_to, text, n, &fd) == 0) text[n] = 0; else { free(text); text = NULL; }
    }
    if (!text) { close(uf_to); uf_to = -1; }
  }
  pthread_mutex_unlock(&uf_turn);
  free(q);
  if (!text) return ui_files_keep('e', -1, strdup("the program's helper that shows them is not running"));
  char k = text[0];
  memmove(text, text + 1, n);
  if (k == 'd') {
    char *file = strchr(text, '\x1f'), *dir = file ? strchr(file + 1, '\x1f') : NULL;
    if (!dir) { free(text); return ui_files_keep('e', -1, strdup("the folder did not arrive")); }
    *file = 0;
    const char *why = uf_picked(text, dir + 1);
    memset(text, 0, (size_t)(file - text));   /* it would open the folder once more */
    char *rest = strdup(why ? why : file + 1);
    if (!rest) abort();
    free(text);
    return ui_files_keep(why ? 'e' : 'd', -1, rest);
  }
  if (k == 'f' && fd < 0) return ui_files_keep('e', -1, strdup("the file did not arrive"));
  return ui_files_keep(k, fd, text);
}
int64_t limen_ui_pick(const char *kind, const char *title, const char *name, const char *kinds) { return ui_files_ask(kind, title, name, kinds, NULL, 0); }
int64_t limen_ui_print(const char *title, const char *data, int64_t n) {
  if (n < 1 || n > UI_PRINT_MAX) return ui_files_keep('e', -1, strdup(n < 1 ? "there is nothing to print" : "this is too large to print"));
  char size[24];
  snprintf(size, sizeof size, "%lld", (long long)n);
  return ui_files_ask("p", title, size, "", data, (size_t)n);
}
#endif /* !UI_NO_HELPER */
/* 'f', 'd', 'n', 't' or 'e' as above; then the file's name, what was pointed at in
   the folder and where that is, the folders picked before, or what went wrong */
const char *limen_ui_file_kind(int64_t id) {
  pthread_mutex_lock(&uf_mu);
  char k = uf_files[id].kind;
  pthread_mutex_unlock(&uf_mu);
  return k == 'f' ? "f" : k == 'd' ? "d" : k == 'n' ? "n" : k == 't' ? "t" : "e";
}
/* the text stays where it is for good */
const char *limen_ui_file_text(int64_t id) {
  pthread_mutex_lock(&uf_mu);
  const char *t = uf_files[id].text;
  pthread_mutex_unlock(&uf_mu);
  return t;
}
/* a descriptor of its own, so that closing the file meanwhile is harmless */
static int ui_files_fd(int64_t id) {
  pthread_mutex_lock(&uf_mu);
  int fd = uf_files[id].fd, own = -1;
  if (fd >= 0) own = fcntl(fd, F_DUPFD_CLOEXEC, 0); else errno = EBADF;
  pthread_mutex_unlock(&uf_mu);
  return own;
}
/* The bytes of one that is no file: how many there are, or -1, with up to n of
   them put at `to`. */
static int64_t ui_files_held(int64_t id, char *to, int64_t n) {
  pthread_mutex_lock(&uf_mu);
  const Picked *p = &uf_files[id];
  int64_t had = p->data ? p->size : -1;
  if (had > 0 && to) memcpy(to, p->data, (size_t)(n < had ? n : had));
  pthread_mutex_unlock(&uf_mu);
  return had;
}
/* These give a count, or an error number below 0. */
int64_t limen_ui_file_size(int64_t id) {
  int64_t held = ui_files_held(id, NULL, 0);
  if (held >= 0) return held;
  int fd = ui_files_fd(id);
  if (fd < 0) return -errno;
  int64_t n = lseek(fd, 0, SEEK_END);
  if (n < 0) n = -errno;
  close(fd);
  return n;
}
int64_t limen_ui_file_read(int64_t id, char *to, int64_t n) {
  int64_t held = ui_files_held(id, to, n);
  if (held >= 0) return n < held ? n : held;
  int fd = ui_files_fd(id);
  if (fd < 0) return -errno;
  int64_t at = 0;
  while (at < n) {
    ssize_t r = pread(fd, to + at, (size_t)(n - at < (1 << 30) ? n - at : (1 << 30)), (off_t)at);
    if (r < 0 && errno == EINTR) continue;
    if (r < 0) at = -errno;
    if (r <= 0) break;
    at += r;
  }
  close(fd);
  return at;
}
int64_t limen_ui_file_write(int64_t id, const char *from, int64_t n) {
  int fd = ui_files_fd(id);
  if (fd < 0) return -errno;
  if ((fcntl(fd, F_GETFL) & O_ACCMODE) == O_RDONLY) { close(fd); return -EBADF; }   /* writing nothing too */
  int64_t at = 0;
  while (at < n) {
    ssize_t r = pwrite(fd, from + at, (size_t)(n - at < (1 << 30) ? n - at : (1 << 30)), (off_t)at);
    if (r < 0 && errno == EINTR) continue;
    if (r <= 0) { at = r < 0 ? -errno : -EIO; break; }
    at += r;
  }
  if (at >= 0 && ftruncate(fd, (off_t)n) != 0) at = -errno;
  close(fd);
  return at;
}
void limen_ui_file_close(int64_t id) {
  pthread_mutex_lock(&uf_mu);
  if (uf_files[id].fd >= 0) close(uf_files[id].fd);
  uf_files[id].fd = -1;
  free(uf_files[id].data);
  uf_files[id].data = NULL;
  pthread_mutex_unlock(&uf_mu);
}
/* what an error number says */
const char *limen_ui_why(int64_t e) {
  static _Thread_local char b[256];
  snprintf(b, sizeof b, "%s", e == EBADF ? "closed, or not opened for that" : strerror((int)e));
  return b;
}
