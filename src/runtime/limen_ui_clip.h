/* The std `ui` module's clipboard, the part both backends share; it is
   pasted into limen_ui_gtk.c and limen_ui_mac.m (selfhost/sources.lmn).

   limen_ui_copy and limen_ui_paste are the platform's. A task that pastes
   gets a number for the text, or one below 0: UI_CLIP_NONE when what is
   there is not text, UI_CLIP_SHUT without a window, UI_CLIP_LATE when the
   program that has the text did not hand it over. It asks how long the text
   is, and then takes it, once. */
enum { UI_CLIP_NONE = -1, UI_CLIP_SHUT = -2, UI_CLIP_LATE = -3 };
typedef struct UiClip { struct UiClip *next; int64_t id; size_t len; char *text; } UiClip;
static UiClip *uc_all;            /* under uc_mu, with uc_next */
static int64_t uc_next;
static pthread_mutex_t uc_mu = PTHREAD_MUTEX_INITIALIZER;

static int64_t ui_clip_keep(const char *text, size_t len) {
  UiClip *c = malloc(sizeof *c);
  char *own = malloc(len + 1);
  if (!c || !own) abort();
  memcpy(own, text, len);
  pthread_mutex_lock(&uc_mu);
  *c = (UiClip){ uc_all, uc_next++, len, own };
  uc_all = c;
  int64_t id = c->id;
  pthread_mutex_unlock(&uc_mu);
  return id;
}
int64_t limen_ui_pasted_size(int64_t id) {
  int64_t n = 0;
  pthread_mutex_lock(&uc_mu);
  for (UiClip *c = uc_all; c; c = c->next) if (c->id == id) n = (int64_t)c->len;
  pthread_mutex_unlock(&uc_mu);
  return n;
}
void limen_ui_pasted(int64_t id, char *to, int64_t n) {
  pthread_mutex_lock(&uc_mu);
  UiClip **at = &uc_all;
  while (*at && (*at)->id != id) at = &(*at)->next;
  UiClip *c = *at;
  if (c) *at = c->next;
  pthread_mutex_unlock(&uc_mu);
  if (!c) return;
  memcpy(to, c->text, (size_t)n < c->len ? (size_t)n : c->len);
  free(c->text);
  free(c);
}
