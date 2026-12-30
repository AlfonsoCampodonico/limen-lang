/* The std `ui` module's drawings, the part both backends share; it is pasted
   into limen_ui_gtk.c and limen_ui_mac.m (selfhost/sources.lmn).

   A drawing arrives as text: its width and height, then its shapes, each a
   letter and its numbers, all with a space after them:
     s WIDTH COLOR n X Y...    a line through n points
     f COLOR n X Y...          the inside of one
     b X Y W H COLOR           a box, filled
     d X Y R COLOR             a disc, filled
     o X Y R WIDTH COLOR       a ring
     w X Y SIZE SIDE FACE COLOR len BYTES   words beside X (0), around it (1)
                               or before it (2), Y through their middle; FACE
                               is 1 for bold, 2 for italic and 4 for the
                               fixed-width font, added up
     p X Y W H len BYTES       a picture there: shapes of its own, seen only
                               inside its box
     i X Y W H ID              a photo that fills that box, by its number
     ( X Y W H                 what follows is seen only inside this box
     )                         and that ends
   COLOR is two numbers: the red, green and blue as one, or, below 0, a
   colour of the platform's (UI_PLAIN and on); and how much of it, 0 to 1. */
#include <locale.h>
#include <pthread.h>
#include <stdint.h>
#ifdef __APPLE__
#include <xlocale.h>
#endif
enum { UI_PLAIN = -1, UI_FAINT = -2, UI_ACCENT = -3, UI_RED = -4, UI_ORANGE = -5, UI_YELLOW = -6, UI_GREEN = -7, UI_BLUE = -8, UI_PURPLE = -9, UI_GREY = -10, UI_PAPER = -11, UI_PINK = -12, UI_TEAL = -13 };
typedef struct UiSketch UiSketch;
typedef struct { char kind; double x, y, w, h, size, much; int side, face, color, n; double *at; char *text; UiSketch *inner; } UiMark;
struct UiSketch { double width, height; int n; UiMark *marks; };

static void ui_sketch_free(UiSketch *s) {
  if (!s) return;
  for (int i = 0; i < s->n; i++) { free(s->marks[i].at); free(s->marks[i].text); ui_sketch_free(s->marks[i].inner); }
  free(s->marks);
  free(s);
}
/* The toolkit may have set a locale whose decimals have a comma. */
static double ui_sketch_num(const char **p, const char *end) {
  static locale_t c;
  if (!c) c = newlocale(LC_ALL_MASK, "C", NULL);
  if (*p >= end) return 0;
  /* Few digits, as nearly all are: both parts are exact, so the quotient is
     what strtod gives. */
  static const double tens[] = {1, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15};
  const char *q = *p;
  int minus = *q == '-', digits = 0, after = 0, dot = 0;
  long long n = 0;
  for (q += minus; q < end; q++) {
    if (*q >= '0' && *q <= '9' && digits < 15) { n = n * 10 + (*q - '0'); digits++; after += dot; }
    else if (*q == '.' && !dot) dot = 1;
    else break;
  }
  if (digits && q < end && *q == ' ') {
    *p = q + 1;
    double y = (double)n / tens[after];
    return minus ? -y : y;
  }
  char *to;
  double x = strtod_l(*p, &to, c);
  *p = to < end ? to + 1 : end;
  return x;
}
static UiSketch *ui_sketch_shapes(const char *p, const char *end) {
  UiSketch *s = calloc(1, sizeof *s);
  if (!s) abort();
  int room = 0;
  while (p < end) {
    if (s->n == room) {
      room = room ? room * 2 : 16;
      s->marks = realloc(s->marks, sizeof *s->marks * (size_t)room);
      if (!s->marks) abort();
    }
    UiMark *m = &s->marks[s->n++];
    memset(m, 0, sizeof *m);
    m->kind = *p;
    p = p + 2 < end ? p + 2 : end;
    if (m->kind == ')') continue;
    if (m->kind == 's') m->size = ui_sketch_num(&p, end);
    else if (m->kind != 'f') {
      m->x = ui_sketch_num(&p, end);
      m->y = ui_sketch_num(&p, end);
      m->w = ui_sketch_num(&p, end);
      if (m->kind == 'b' || m->kind == '(' || m->kind == 'p' || m->kind == 'i') m->h = ui_sketch_num(&p, end);
      if (m->kind == 'o') m->size = ui_sketch_num(&p, end);
      if (m->kind == 'w') { m->side = (int)ui_sketch_num(&p, end); m->face = (int)ui_sketch_num(&p, end); }
      if (m->kind == 'i') m->n = (int)ui_sketch_num(&p, end);
      if (m->kind == '(' || m->kind == 'i') continue;
    }
    if (m->kind != 'p') {
      m->color = (int)ui_sketch_num(&p, end);
      m->much = ui_sketch_num(&p, end);
    }
    if (m->kind == 's' || m->kind == 'f') {
      m->n = (int)ui_sketch_num(&p, end);
      m->at = calloc((size_t)m->n * 2 + 1, sizeof *m->at);
      if (!m->at) abort();
      for (int i = 0; i < m->n * 2; i++) m->at[i] = ui_sketch_num(&p, end);
    } else if (m->kind == 'w' || m->kind == 'p') {
      size_t n = (size_t)ui_sketch_num(&p, end);
      if (n > (size_t)(end - p)) n = (size_t)(end - p);
      m->text = malloc(n + 1);
      if (!m->text) abort();
      memcpy(m->text, p, n);
      m->text[n] = 0;
      m->n = (int)n;
      p = p + n + 1 < end ? p + n + 1 : end;
    }
  }
  return s;
}
/* data is followed by something that is not a number, as in a batch or a string */
static UiSketch *ui_sketch(const char *data, size_t len) {
  const char *p = data, *end = data + len;
  double width = ui_sketch_num(&p, end), height = ui_sketch_num(&p, end);
  UiSketch *s = ui_sketch_shapes(p, end);
  s->width = width;
  s->height = height;
  return s;
}
/* A picture's shapes, read when they are first drawn. */
static const UiSketch *ui_sketch_inner(UiMark *m) {
  if (!m->inner) m->inner = ui_sketch_shapes(m->text, m->text + m->n);
  return m->inner;
}
/* How much larger it is in a place so wide and tall, and where it starts. */
static double ui_sketch_fit(const UiSketch *s, double width, double height, int grows, double *x, double *y) {
  if (s->width <= 0 || s->height <= 0) return 0;
  double by = width / s->width < height / s->height ? width / s->width : height / s->height;
  if (!grows && by > 1) by = 1;
  *x = (width - s->width * by) / 2;
  *y = (height - s->height * by) / 2;
  return by;
}
/* A click there, as the program hears it: in thousandths, or nothing beside it. */
static int ui_sketch_hit(const UiSketch *s, double width, double height, int grows, double px, double py, char *out, size_t n) {
  double x, y, by = ui_sketch_fit(s, width, height, grows, &x, &y);
  if (by <= 0) return 0;
  px = (px - x) / by;
  py = (py - y) / by;
  if (px < 0 || py < 0 || px > s->width || py > s->height) return 0;
  snprintf(out, n, "%lld %lld", (long long)(px * 1000), (long long)(py * 1000));
  return 1;
}
/* The photos a program has read, by number, which is never used again. What one
   is is the platform's, as is having one more hold of it and one less, on any
   thread. */
typedef struct { void *is; double w, h; int film; } UiPhoto;
static void *ui_photo_hold(void *is);
static void ui_photo_drop(void *is);
static UiPhoto *up_all;           /* under up_mu, with up_n */
static int64_t up_n;
static pthread_mutex_t up_mu = PTHREAD_MUTEX_INITIALIZER;
static int64_t ui_photo_keep(void *is, double w, double h) {
  pthread_mutex_lock(&up_mu);
  UiPhoto *more = realloc(up_all, sizeof *more * (size_t)(up_n + 1));
  if (!more) abort();
  up_all = more;
  up_all[up_n] = (UiPhoto){ is, w, h, 0 };
  int64_t id = up_n++;
  pthread_mutex_unlock(&up_mu);
  return id;
}
/* the caller drops it; NULL when it was given back */
static void *ui_photo_get(int64_t id) {
  pthread_mutex_lock(&up_mu);
  void *is = id >= 0 && id < up_n && up_all[id].is ? ui_photo_hold(up_all[id].is) : NULL;
  pthread_mutex_unlock(&up_mu);
  return is;
}
/* in thousandths of a point */
int64_t limen_ui_photo_size(int64_t id, int64_t tall) {
  pthread_mutex_lock(&up_mu);
  double x = id >= 0 && id < up_n ? (tall ? up_all[id].h : up_all[id].w) : 0;
  pthread_mutex_unlock(&up_mu);
  return (int64_t)(x * 1000);
}
void limen_ui_photo_forget(int64_t id) {
  pthread_mutex_lock(&up_mu);
  void *is = id >= 0 && id < up_n ? up_all[id].is : NULL;
  if (is) up_all[id].is = NULL;
  pthread_mutex_unlock(&up_mu);
  if (is) ui_photo_drop(is);
}
/* A film is a photo whose picture is another from one moment to the next. Each
   backend has what it draws of one follow, in ui_film_shown. */
static void ui_film_shown(int64_t id);
static int ui_photo_films(int64_t id) {
  pthread_mutex_lock(&up_mu);
  int yes = id >= 0 && id < up_n && up_all[id].film;
  pthread_mutex_unlock(&up_mu);
  return yes;
}
int64_t limen_ui_film(int64_t w, int64_t h) {
  int64_t id = ui_photo_keep(NULL, (double)w, (double)h);
  pthread_mutex_lock(&up_mu);
  up_all[id].film = 1;
  pthread_mutex_unlock(&up_mu);
  return id;
}
/* The picture of `from` is the film's now, and `from` has none any more. */
void limen_ui_film_show(int64_t id, int64_t from) {
  pthread_mutex_lock(&up_mu);
  void *old = NULL;
  int ok = id >= 0 && id < up_n && up_all[id].film && from >= 0 && from < up_n && from != id && up_all[from].is;
  if (ok) {
    old = up_all[id].is;
    up_all[id].is = up_all[from].is;
    up_all[from].is = NULL;
  }
  pthread_mutex_unlock(&up_mu);
  if (old) ui_photo_drop(old);
  if (ok) ui_film_shown(id);
}
