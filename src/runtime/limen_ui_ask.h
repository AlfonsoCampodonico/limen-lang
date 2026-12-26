/* What a window asks the program as it is needed, the part the backends share;
   it is pasted into limen_ui_gtk.c, limen_ui_mac.m and limen_ui_ios.m
   (selfhost/sources.lmn).

   The lines of a widget's menu and the buttons beside a row that is drawn aside
   are the program's to say, and the platforms want them at once. So the first
   thread asks with event -18, the widget's number, the row and "what 1f nth 1f
   title", and stands still until the program's task has answered with
   limen_ui_answer, or for UI_ASK_MS: a program that is busy then has none.
   What is chosen of it goes as event -19: the line's number as value, and
   "what 1f row 1f line 1f title". */
enum { UI_ASK_MS = 400 };
static pthread_mutex_t ua_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t ua_cv = PTHREAD_COND_INITIALIZER;
static int64_t ua_nth;   /* under ua_mu, with the rest: the last asking, */
static int ua_waits;     /* whether it still waits, */
static char *ua_said;    /* and what came of it, one text after the other */
static int ua_n;

/* fields: how many, then each one's length and bytes, as in a batch */
void limen_ui_answer(int64_t nth, const char *fields, int64_t len) {
  char *all = malloc((size_t)len + 1), *to = all, *p;
  if (!all) abort();
  int n = (int)strtol(fields, &p, 10);
  p++;
  for (int i = 0; i < n; i++) {
    size_t k = strtoul(p, &p, 10);
    p++;
    /* a 0 inside would end it early, and shift the rest */
    for (size_t j = 0; j < k; j++) *to++ = p[j] ? p[j] : ' ';
    *to++ = 0;
    p += k;
  }
  pthread_mutex_lock(&ua_mu);
  if (ua_waits && nth == ua_nth) {
    ua_said = all;
    ua_n = n;
    ua_waits = 0;
    all = NULL;
    pthread_cond_signal(&ua_cv);
  }
  pthread_mutex_unlock(&ua_mu);
  free(all);
}
/* The fields, to give to ui_asked_free, or NULL when there are none. */
static char **ui_ask(int64_t id, int64_t row, const char *what, const char *title, int *n) {
  *n = 0;
  size_t room = strlen(title) + 40;
  char *text = malloc(room);
  if (!text) abort();
  pthread_mutex_lock(&ua_mu);
  int64_t nth = ++ua_nth;
  ua_waits = 1;
  pthread_mutex_unlock(&ua_mu);
  snprintf(text, room, "%s\x1f%lld\x1f%s", what, (long long)nth, title);
  ui_event(-18, id, row, text);
  free(text);
  struct timespec until;
  clock_gettime(CLOCK_REALTIME, &until);
  until.tv_nsec += UI_ASK_MS % 1000 * 1000000L;
  until.tv_sec += UI_ASK_MS / 1000 + until.tv_nsec / 1000000000L;
  until.tv_nsec %= 1000000000L;
  pthread_mutex_lock(&ua_mu);
  while (ua_waits && pthread_cond_timedwait(&ua_cv, &ua_mu, &until) == 0) {}
  ua_waits = 0;
  char *said = ua_said;
  int count = said ? ua_n : 0;
  ua_said = NULL;
  pthread_mutex_unlock(&ua_mu);
  if (!count) { free(said); return NULL; }
  char **f = malloc((size_t)(count + 1) * sizeof *f), *p = said;
  if (!f) abort();
  for (int i = 0; i < count; i++) { f[i] = p; p += strlen(p) + 1; }
  f[count] = NULL;
  *n = count;
  return f;
}
static void ui_asked_free(char **f) { if (f) { free(f[0]); free(f); } }
static void ui_took(int64_t id, const char *what, int64_t row, const char *title, int line, const char *says) {
  size_t room = strlen(title) + strlen(says) + 40;
  char *text = malloc(room);
  if (!text) abort();
  snprintf(text, room, "%s\x1f%lld\x1f%s\x1f%s", what, (long long)row, says, title);
  ui_event(-19, id, line, text);
  free(text);
}
