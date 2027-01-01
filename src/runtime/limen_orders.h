/* A test in every order of its tasks (`for all orders`, `limen test
   --orders`). Included after limen_rt.c, whose hooks (w_ord_...) call it.

   The test runs again and again in this process, each time with its tasks
   taking turns in another order. They run on one thread, on virtual time, and
   may be switched only at a point: before an operation another task can see
   (w_ord_at, which generated code calls) and where they wait. What a task
   does from one point to the next is a step. A step notes what it touched:
   which Atomic, Shared, channel, file or connection, and whether it only
   looked. Two steps that touch nothing in common, or only look, give the same
   in both orders, so only orders that differ in the others are tried:

   - source sets (Abdulla, Aronis, Jonsson, Sagonas, "Optimal dynamic partial
     order reduction", 2014): after a run, each pair of steps that touched
     the same thing, with nothing that orders them, is a race; where the first
     of them was chosen, a task is added that leads to the second going first;
   - sleep sets: a task whose step was already tried somewhere is not tried
     again until a step that matters to it has run.

   When there are too many orders, half of the runs go to that search and the
   others to orders at random (priorities that change a few times, Burckhardt
   et al., "A randomized scheduler with probabilistic guarantees", 2010, and
   plain random choices).

   Work takes no time on the virtual clock: it moves only when every task
   waits. Then every timer due at that instant may ring in any order among
   the tasks it wakes. Nothing that happens before that can change places
   with anything after it, so each such instant is an epoch of its own, and
   races are looked for inside one.

   A run that fails is made simpler (fewer switches from one task to another)
   before it is shown. */
#ifndef LIMEN_ONE

enum { W_OA_R, W_OA_W, W_OA_END, W_OA_ENDS, W_OA_AFTER, W_OA_EV, W_OA_SEES };
/* R and W: looks, changes. SEES: looks, but a change after it does not race
   with it. END: a task of a group has ended, and ENDS: they all had (ends do
   not race). AFTER: comes after the last W, without racing with it. EV: comes
   after the step whose number is `o`. */
typedef struct { uint64_t o; int k; } WOrdAcc;
typedef struct { int refs, n; WOrdAcc a[]; } WOrdPrint;   /* what a step touched */

typedef struct WOrdProc {
  uint64_t id;                 /* the same in every order: from who made it, and its how manieth */
  uint32_t kids;
  int num;                     /* for people: task 1, 2, ... in the order they were started */
  WFiber *f;                   /* a fiber, or a task that has none yet; NULL for a timer */
  WTimer *t; uint64_t tobj;    /* a timer that is due, NULL once it was taken back */
  bool deadline;               /* a timer that stops a group */
  uint64_t stop;               /* the group whose cancellation stops it, 0 for none */
  uint64_t rand, prio;
  int steps, op;               /* steps begun; what it does in this one */
  const char *where;
  bool ready, ended;
  struct WOrdProc *next, *prev;   /* in the list of those ready, or of due timers */
  struct WOrdProc *all;        /* every one of this run, newest first */
  int epoch, slot, last;       /* in this epoch: its place in the clocks, its last step */
  uint32_t seq, *clock; int nclock, cclock;
} WOrdProc;

typedef struct {
  WOrdProc *p, *dflt; int dstep;   /* who ran, and who would have without choosing */
  int epoch, slot; uint32_t seq;
  uint32_t *clock; int nclock;
  WOrdPrint *print;
  int op; const char *where; int64_t now;
  char *note;                      /* which file, or what was written */
  int starts;                      /* the number of the task it started */
  bool dead;
} WOrdEv;

typedef struct { uint64_t id; WOrdPrint *print; } WOrdSleep;
typedef struct {
  uint64_t chosen;
  uint64_t *todo; int ntodo, ctodo;
  WOrdSleep *sl; int nsl, csl;     /* asleep here, those tried here included */
} WOrdNode;
typedef struct { uint64_t at; int step; uint64_t to; bool used; } WOrdDev;   /* when `at` would begin that step, `to` goes first */

typedef struct { uint64_t key; uint32_t stamp; int v; } WOrdSlotE;
typedef struct { WOrdSlotE *e; size_t cap, n; uint32_t stamp; } WOrdMap;
typedef struct { int w; int *r; int nr, cr; int *ends; int nends, cends; } WOrdObj;
typedef struct { uint64_t id; int *ev; int closed; } WOrdPtr;
typedef struct WOrdChunk { struct WOrdChunk *next; size_t cap; max_align_t at[]; } WOrdChunk;

enum { W_OM_SEARCH, W_OM_RANDOM, W_OM_GUIDED };
enum { W_OO_NAMES = 2, W_OO_NET, W_OO_FS, W_OO_SPACE };
#define W_ORD_RUNS 10000            /* unless the command says */
#define W_ORD_TOTAL 5000000         /* steps in all of them */
#define W_ORD_STEPS 1000000         /* steps of one run, which then counts as one that never ends */
#define W_ORD_EVENTS 20000          /* a run with more is not searched, only run in random orders */
#define W_ORD_CLOCKS ((size_t)256 << 20)
#define W_ORD_STREAK 200            /* points one task goes on for while others are ready */
#define W_ORD_TRIES 200             /* runs to make a failing order simpler */
#define W_ORD_SHOW 40

static struct {
  void (*run)(void);
  int mode;
  jmp_buf jb;
  /* this run */
  WOrdProc *cur, *nextp, *ready, *ready_last, *due, *due_last, *all, *mainp;
  bool yielded, blocked, failed, abort, last, analyse, unstable, big, quiet, hold;
  int nproc, streak; WOrdProc *streak_of;
  WOrdEv *ev; int nev, cev;
  int epoch, nslots;
  int **slotev; int *nslotev, *cslotev; int cslots;
  WOrdAcc *acc; int nacc, cacc;
  WOrdProc **woke; int nwoke, cwoke;
  WOrdChunk *chunks, *chunk; size_t used, clocks;
  WOrdMap ptrs, objs; WOrdPtr *ptr; int nptr, cptr; WOrdObj *obj; int nobj, cobj;
  int *races; int craces;
  char *msg, *where;
  /* the search */
  WOrdNode *node; int nnode, cnode, fresh;
  int64_t runs, work;
  uint64_t seed, rng; int change[3]; int est;
  WOrdDev *dev; int ndev, cdev;
  char *out; size_t nout, cout;
} w_o;

#define W_GROW(p, n, c) do { if ((n) >= (c)) { (c) = (c) ? (c) * 2 : 16; (p) = w_realloc((p), sizeof *(p) * (size_t)(c)); } } while (0)

static uint64_t w_ord_mix(uint64_t a, uint64_t b) { return lc_mix64(a * LC_GOLDEN ^ lc_mix64(b + LC_GOLDEN)) | 1; }
static uint64_t w_ord_draw(void) { return lc_mix64(w_o.rng += LC_GOLDEN); }
/* Memory that lasts as long as a run. */
static void *w_ord_room(size_t n) {
  n = (n + sizeof(max_align_t) - 1) / sizeof(max_align_t) * sizeof(max_align_t);
  while (!w_o.chunk || w_o.used + n > w_o.chunk->cap) {
    WOrdChunk *c = w_o.chunk ? w_o.chunk->next : w_o.chunks;
    if (!c) {
      size_t cap = n > (size_t)1 << 16 ? n : (size_t)1 << 16;
      c = (WOrdChunk *)w_raw(sizeof(WOrdChunk) + cap);
      c->cap = cap; c->next = NULL;
      if (w_o.chunk) w_o.chunk->next = c; else w_o.chunks = c;
    }
    w_o.chunk = c; w_o.used = 0;
  }
  void *p = (char *)w_o.chunk->at + w_o.used;
  w_o.used += n;
  return memset(p, 0, n);
}
/* Where `key` is in the map, or is to go (then its stamp is not the map's). */
static WOrdSlotE *w_ord_find(WOrdMap *m, uint64_t key) {
  if (m->n * 2 >= m->cap) {
    WOrdSlotE *old = m->e; size_t was = m->cap;
    m->cap = was ? was * 2 : 256;
    m->e = (WOrdSlotE *)w_raw(sizeof(WOrdSlotE) * m->cap);
    memset(m->e, 0, sizeof(WOrdSlotE) * m->cap);
    for (size_t i = 0; i < was; i++) if (old[i].stamp == m->stamp) {
      size_t at = lc_mix64(old[i].key) & (m->cap - 1);
      while (m->e[at].stamp == m->stamp) at = (at + 1) & (m->cap - 1);
      m->e[at] = old[i];
    }
    free(old);
  }
  size_t at = lc_mix64(key) & (m->cap - 1);
  while (m->e[at].stamp == m->stamp && m->e[at].key != key) at = (at + 1) & (m->cap - 1);
  return &m->e[at];
}
static void w_ord_clear(WOrdMap *m) { m->n = 0; if (++m->stamp == 0) { if (m->e) memset(m->e, 0, sizeof(WOrdSlotE) * m->cap); m->stamp = 1; } }
static void w_ord_put(WOrdMap *m, WOrdSlotE *e, uint64_t key, int v) {
  if (e->stamp != m->stamp) m->n++;
  e->key = key; e->stamp = m->stamp; e->v = v;
}
static WOrdObj *w_ord_obj(uint64_t o) {
  WOrdSlotE *e = w_ord_find(&w_o.objs, o);
  if (e->stamp != w_o.objs.stamp) {
    if (w_o.nobj == w_o.cobj) {
      int was = w_o.cobj;
      W_GROW(w_o.obj, w_o.nobj, w_o.cobj);
      memset(w_o.obj + was, 0, sizeof(WOrdObj) * (size_t)(w_o.cobj - was));
    }
    w_ord_put(&w_o.objs, e, o, w_o.nobj++);
    WOrdObj *x = &w_o.obj[e->v];
    x->w = -1; x->nr = x->nends = 0;
  }
  return &w_o.obj[e->v];
}

/* ---- what the runtime tells of a step ---- */

static uint64_t w_ord_new_id(void) {
  WOrdProc *p = w_o.cur ? w_o.cur : w_o.mainp;
  return w_ord_mix(p->id, ++p->kids);
}
static void w_ord_touch(int k, uint64_t o) {
  if (!w_o.cur || !w_o.analyse) return;
  for (int i = 0; i < w_o.nacc; i++) if (w_o.acc[i].o == o) {
    if (w_o.acc[i].k == k) return;
    if (k <= W_OA_W && w_o.acc[i].k <= W_OA_W) { w_o.acc[i].k = W_OA_W; return; }
  }
  W_GROW(w_o.acc, w_o.nacc, w_o.cacc);
  w_o.acc[w_o.nacc++] = (WOrdAcc){ o, k };
}
/* An Atomic, a Shared or a channel was made at p. */
static void w_ord_made(const void *p) {
  WOrdSlotE *e = w_ord_find(&w_o.ptrs, (uint64_t)(uintptr_t)p);
  W_GROW(w_o.ptr, w_o.nptr, w_o.cptr);
  w_o.ptr[w_o.nptr] = (WOrdPtr){ w_ord_new_id(), NULL, -1 };
  w_ord_put(&w_o.ptrs, e, (uint64_t)(uintptr_t)p, w_o.nptr++);
}
static WOrdPtr *w_ord_ptr(const void *p) {
  WOrdSlotE *e = w_ord_find(&w_o.ptrs, (uint64_t)(uintptr_t)p);
  if (e->stamp != w_o.ptrs.stamp) { w_ord_made(p); e = w_ord_find(&w_o.ptrs, (uint64_t)(uintptr_t)p); }
  return &w_o.ptr[e->v];
}
/* A channel has two sides, what is sent and what is received: a plain send
   and a plain receive do not race, since the value and the receiver are the
   same in both orders. `looks` is a select, which sees whether the other side
   is there. */
static void w_ord_chan(WChan *c, bool send, bool looks) {
  uint64_t id = w_ord_ptr(c)->id;
  if (send || looks) w_ord_touch(W_OA_W, id);
  if (!send || looks) w_ord_touch(W_OA_W, w_ord_mix(id, 1));
}
/* This step takes back a wait to send or receive: what would have ended that
   wait, had it come first, does not see it any more. */
static void w_ord_left(WChan *c, bool send) {
  uint64_t id = w_ord_ptr(c)->id;
  w_ord_touch(W_OA_R, id);
  if (send) w_ord_touch(W_OA_R, w_ord_mix(id, 1));
}
/* This step puts a value in place `at` of the channel, or takes it: after
   the step that did the other there. from: whose value it is (NULL: this
   step's). */
static void w_ord_cell(WChan *c, int64_t at, WFiber *from) {
  if (!w_o.analyse || !w_o.cur) return;
  WOrdPtr *p = w_ord_ptr(c);
  if (!p->ev) {
    p->ev = (int *)w_ord_room(sizeof(int) * (size_t)(c->cap ? c->cap : 1));
    for (int64_t i = 0; i < c->cap; i++) p->ev[i] = -1;
  }
  if (p->ev[at] >= 0 && p->ev[at] != w_o.nev) w_ord_touch(W_OA_EV, (uint64_t)p->ev[at]);
  p->ev[at] = from && from->ord ? ((WOrdProc *)from->ord)->last : w_o.nev;
}
static void w_ord_from(WFiber *f) { WOrdProc *p = f ? (WOrdProc *)f->ord : NULL; if (p && p->last >= 0) w_ord_touch(W_OA_EV, (uint64_t)p->last); }
static void w_ord_closed(WChan *c, bool closes) {
  WOrdPtr *p = w_ord_ptr(c);
  if (closes) p->closed = w_o.nev;
  else if (p->closed >= 0 && p->closed != w_o.nev) w_ord_touch(W_OA_EV, (uint64_t)p->closed);
}
static void w_ord_claim(WSel *tok, int won) { if (tok->ord) w_ord_touch(won ? W_OA_W : W_OA_R, tok->ord); }
static uint64_t w_ord_wait(void) { return w_o.cur ? w_ord_mix(w_o.cur->id, UINT64_MAX) : 0; }

static WOrdProc *w_ord_proc(uint64_t id) {
  WOrdProc *p = (WOrdProc *)w_ord_room(sizeof(WOrdProc));
  p->id = id; p->epoch = -1; p->last = -1;
  p->rand = w_ord_mix(w_o.seed, id);
  p->all = w_o.all; w_o.all = p;
  return p;
}
static void w_ord_group(WGroup *g, bool until) {
  g->ord = w_ord_new_id();
  WFiber *f = w_current();
  g->ord_stops = until || (w_o.cur && w_o.cur->stop) || (f && f->scopes);
}
static void w_ord_spawn(WTask *t) {
  WOrdProc *p = w_ord_proc(w_ord_new_id());
  p->f = (WFiber *)t; p->num = ++w_o.nproc;
  if (w_o.cur) w_o.ev[w_o.nev].starts = p->num;
  p->stop = t->g->ord_stops ? t->g->ord : 0;
  t->ord = p;
}
static void w_ord_end(WGroup *g) {
  if (w_o.cur) w_o.cur->ended = true;
  w_ord_touch(W_OA_END, w_ord_mix(g->ord, 2));
}
static void w_ord_started(WTask *t, WFiber *f) { f->ord = t->ord; ((WOrdProc *)t->ord)->f = f; }
static void w_ord_stop(WGroup *g) { w_ord_touch(W_OA_W, g->ord); }
/* About to wait for g's tasks (g NULL), or they have all ended. Where it
   did not have to wait, what comes next is a step of its own. */
static void w_ord_join_point(WGroup *g, bool waited) {
  if (g && !waited && w_o.cur) w_ord_point(w_current(), false);
  if (!w_o.cur) return;
  w_o.cur->op = g ? 0 : W_OP_JOIN;
  if (g) w_ord_touch(W_OA_ENDS, w_ord_mix(g->ord, 2));
}

static void w_ord_list(WOrdProc **first, WOrdProc **last, WOrdProc *p) {
  p->next = NULL; p->prev = *last;
  if (*last) (*last)->next = p; else *first = p;
  *last = p;
}
static void w_ord_unlist(WOrdProc **first, WOrdProc **last, WOrdProc *p) {
  if (p->prev) p->prev->next = p->next; else *first = p->next;
  if (p->next) p->next->prev = p->prev; else *last = p->prev;
  p->next = p->prev = NULL;
}
/* f can run from here on, because of this step. */
static void w_ord_ready(WFiber *f) {
  WOrdProc *p = (WOrdProc *)(f->start ? ((WTask *)f)->ord : f->ord);
  p->f = f; p->ready = true;
  w_ord_list(&w_o.ready, &w_o.ready_last, p);
  if (w_o.cur && w_o.cur != p) { W_GROW(w_o.woke, w_o.nwoke, w_o.cwoke); w_o.woke[w_o.nwoke++] = p; }
}
static void w_ord_timer(WTimer *t) { t->ord = w_ord_new_id(); }
static void w_ord_untimer(WTimer *t) {
  for (WOrdProc *p = w_o.due; p; p = p->next) if (p->t == t) p->t = NULL;
  if (t->fire && t->ord) w_ord_touch(W_OA_W, w_ord_mix(t->ord, 3));
}
static uint64_t w_ord_rand(void) {
  WOrdProc *p = w_o.cur ? w_o.cur : w_o.mainp;
  return lc_mix64(p->rand += LC_GOLDEN);
}

/* What this step does, for the run that is shown. */
static void w_ord_note(const char *what, size_t nw, const char *s, size_t n) {
  if (!w_o.last || !w_o.cur || w_o.ev[w_o.nev].note) return;
  char *to = w_o.ev[w_o.nev].note = (char *)w_ord_room(nw + 96);
  memcpy(to, what, nw);
  size_t k = 0;
  while (k < n && k < 90 && (unsigned char)s[k] >= 32 && s[k] != 127) k++;
  while (k > 0 && k < n && ((unsigned char)s[k] & 0xC0) == 0x80) k--;   /* whole characters */
  memcpy(to + nw, s, k);
}

/* The files of a test, by path: a file, a directory's list of names, and
   those above it, without which it would not be there. */
static void w_ord_path(WCap *fs, WStr *rel, bool write, bool list) {
  WFsErr e;
  char *norm = w_fs_norm(rel->data, (size_t)rel->len, &e);
  if (!norm) return;
  uint64_t h = 7, up = 7;
  const char *parts[2] = { fs->root, norm };
  for (int i = 0; i < 2; i++)
    for (const char *s = parts[i]; *s; ) {
      while (*s == '/') s++;
      if (!*s) break;
      w_ord_touch(W_OA_R, h);
      up = h;
      uint64_t n = 0;
      while (*s && *s != '/') n = n * 1099511628211u + (unsigned char)*s++;
      h = w_ord_mix(h, n);
    }
  free(norm);
  w_ord_touch(write ? W_OA_W : W_OA_R, h);
  if (write) w_ord_touch(W_OA_W, w_ord_mix(up, 4));
  if (list) w_ord_touch(W_OA_R, w_ord_mix(h, 4));
}
static void w_ord_files(WCap *fs, const char *op, WStr *rel, WStr *to) {
  static const char *changes[] = { "write", "append", "remove", "make_dir", "rename", "touch", "set_executable" };
  if (rel) { char what[40]; w_ord_note(what, (size_t)snprintf(what, sizeof what, "files: %s ", op), rel->data, (size_t)rel->len); }
  if (!w_o.analyse) return;
  bool write = false, moves = strcmp(op, "rename") == 0;
  for (size_t i = 0; i < sizeof changes / sizeof *changes; i++) write = write || strcmp(op, changes[i]) == 0;
  w_ord_touch(moves || w_vf_at ? W_OA_W : W_OA_R, W_OO_FS);
  if ((write || to) && w_vfs_space != INT64_MAX) w_ord_touch(W_OA_W, W_OO_SPACE);
  if (rel) w_ord_path(fs, rel, write, strcmp(op, "list") == 0);
  if (to) w_ord_path(fs, to, true, false);
}
static void w_ord_faults(void) { w_ord_touch(W_OA_W, W_OO_NET); w_ord_touch(W_OA_W, W_OO_FS); w_ord_touch(W_OA_W, W_OO_SPACE); }
/* The network of a test. A read that had to wait for its bytes comes after the
   write of the first of them; whether the writes after that one came in time to
   be read with it, or only later, is a race. */
static uint64_t w_ord_sent(uint64_t end) { return w_ord_mix(end, 5); }
static uint64_t w_ord_open(uint64_t end) { return w_ord_mix(end, 6); }
/* an end is closed by its own side (its ord) or by the other (open): two
   closes do not see each other */
static uint64_t w_ord_read(uint64_t end) { return w_ord_mix(end, 9); }
static uint64_t w_ord_got(uint64_t end) { return w_ord_mix(end, 7); }
static uint64_t w_ord_ended(uint64_t end) { return w_ord_mix(end, 8); }
static int w_ord_step(void) { return w_o.cur ? w_o.nev : -1; }
static void w_ord_came(int step) { if (step >= 0 && step != w_o.nev) w_ord_touch(W_OA_EV, (uint64_t)step); }
static void w_ord_writes(const char *b, size_t n) {
  if (n > 0 && (unsigned char)*b >= 32) w_ord_note("sends: ", 7, b, n);
}
static void w_ord_net(int what, WMemEnd *e) {
  w_ord_touch(W_OA_R, W_OO_NET);
  switch (what) {
  case W_ON_LISTEN: w_ord_touch(W_OA_W, W_OO_NAMES); break;
  case W_ON_FIND: w_ord_touch(W_OA_R, W_OO_NAMES); break;
  case W_ON_CONNECT: w_ord_touch(W_OA_W, w_ord_sent(e->ord)); break;
  case W_ON_READ:
    w_ord_touch(W_OA_W, w_ord_read(e->ord));
    if (e->kind == 2) {
      if (e->nback) w_ord_came(w_mem_end(e->back[0])->made);
      else if (e->shut) w_ord_touch(W_OA_AFTER, w_ord_ended(e->ord));
      break;
    }
    if (w_mem_ended(e)) w_ord_touch(W_OA_AFTER, w_ord_ended(e->ord));
    if (!e->n) break;
    w_ord_came(e->came);
    if (e->more) w_ord_touch(W_OA_R, w_ord_sent(e->ord));
    w_ord_touch(W_OA_W, w_ord_got(e->ord));
    break;
  case W_ON_WRITE: {
    w_ord_touch(W_OA_R, e->ord); w_ord_touch(W_OA_R, w_ord_open(e->ord));
    if (e->peer < 0) break;
    WMemEnd *p = w_mem_end(e->peer);
    w_mem_arrive(p);
    if (p->n + p->late == W_MEM_CAP) break;
    if (p->n + p->late == 0) { p->came = w_ord_step(); p->more = false; } else p->more = true;
    w_ord_touch(W_OA_W, w_ord_sent(p->ord));
    w_ord_touch(W_OA_SEES, w_ord_got(p->ord));
    break;
  }
  case W_ON_LEFT: w_ord_touch(W_OA_R, e->ord); w_ord_touch(W_OA_R, w_ord_sent(e->ord)); w_ord_touch(W_OA_R, w_ord_ended(e->ord)); break;
  case W_ON_LEFT_FULL: w_ord_touch(W_OA_R, e->ord); w_ord_touch(W_OA_R, w_ord_open(e->ord)); if (e->peer >= 0) w_ord_touch(W_OA_R, w_ord_got(e->other)); break;
  case W_ON_SHUT:
    w_ord_touch(W_OA_W, e->ord); w_ord_touch(W_OA_W, w_ord_read(e->ord));
    if (e->kind == 2) { w_ord_touch(W_OA_W, W_OO_NAMES); w_ord_touch(W_OA_W, w_ord_sent(e->ord)); w_ord_touch(W_OA_W, w_ord_ended(e->ord)); }
    if (e->other) { w_ord_touch(W_OA_W, w_ord_open(e->other)); w_ord_touch(W_OA_W, w_ord_ended(e->other)); }
  }
}

/* ---- a step's end: what it comes after, and its races ---- */

static void w_ord_join(WOrdProc *p, const uint32_t *c, int n) {
  if (p->epoch != w_o.epoch) { p->epoch = w_o.epoch; p->slot = -1; p->nclock = 0; p->seq = 0; }
  if (n > p->cclock) {
    int cap = n + 8;
    uint32_t *to = (uint32_t *)w_ord_room(sizeof(uint32_t) * (size_t)cap);
    memcpy(to, p->clock, sizeof(uint32_t) * (size_t)p->nclock);
    p->clock = to; p->cclock = cap;
  }
  while (p->nclock < n) p->clock[p->nclock++] = 0;
  for (int i = 0; i < n; i++) if (c && c[i] > p->clock[i]) p->clock[i] = c[i];
}
static bool w_ord_before(const WOrdEv *e, const uint32_t *c, int n) { return e->slot < n && c[e->slot] >= e->seq; }
/* How many steps the task in `slot` had taken by step i. */
static uint32_t w_ord_count(int slot, int i) {
  int lo = 0, hi = w_o.nslotev[slot];
  while (lo < hi) { int m = (lo + hi) / 2; if (w_o.slotev[slot][m] <= i) lo = m + 1; else hi = m; }
  return (uint32_t)lo;
}
static bool w_ord_asleep(const WOrdNode *n, uint64_t id) {
  for (int i = 0; i < n->nsl; i++) if (n->sl[i].id == id) return true;
  return false;
}
/* Steps i and j race: make the search run what leads to i before j. c: what
   i comes after, but for what only had to go first here. */
static void w_ord_race(int j, int i, const uint32_t *c, int n_c) {
  WOrdNode *n = &w_o.node[j];
  uint64_t add = 0;
  for (int k = j + 1; k <= i; k++) {
    WOrdEv *e = &w_o.ev[k];
    w_o.work++;
    if (k < i && w_ord_before(&w_o.ev[j], e->clock, e->nclock)) continue;
    bool first = true;
    const uint32_t *after = k < i ? e->clock : c;
    for (int q = 0, m = k < i ? e->nclock : n_c; q < m && first; q++)
      if (after[q]) first = after[q] - (q == e->slot) <= w_ord_count(q, j);
    if (!first) continue;
    uint64_t id = e->p->id;
    if (id == n->chosen || w_ord_asleep(n, id)) return;
    for (int q = 0; q < n->ntodo; q++) if (n->todo[q] == id) return;
    if (!add) add = id;
  }
  if (!add) return;
  W_GROW(n->todo, n->ntodo, n->ctodo);
  n->todo[n->ntodo++] = add;
}
static int w_ord_late(const void *a, const void *b) { int x = *(const int *)a, y = *(const int *)b; return x < y ? 1 : x > y ? -1 : 0; }
static void w_ord_due(WOrdProc *by);
static void w_ord_analyse(int i) {
  WOrdEv *e = &w_o.ev[i];
  WOrdProc *p = e->p;
  w_ord_join(p, NULL, 0);
  if (p->slot < 0) {
    p->slot = w_o.nslots++;
    if (p->slot >= w_o.cslots) {
      int was = w_o.cslots, c = was ? was * 2 : 64;
      w_o.slotev = (int **)w_realloc(w_o.slotev, sizeof(int *) * (size_t)c);
      w_o.nslotev = (int *)w_realloc(w_o.nslotev, sizeof(int) * (size_t)c);
      w_o.cslotev = (int *)w_realloc(w_o.cslotev, sizeof(int) * (size_t)c);
      for (int k = was; k < c; k++) { w_o.slotev[k] = NULL; w_o.cslotev[k] = 0; }
      w_o.cslots = c;
    }
    w_o.nslotev[p->slot] = 0;
  }
  w_ord_join(p, NULL, p->slot + 1);
  p->clock[p->slot] = ++p->seq;
  e->slot = p->slot; e->seq = p->seq;
  W_GROW(w_o.slotev[p->slot], w_o.nslotev[p->slot], w_o.cslotev[p->slot]);
  w_o.slotev[p->slot][w_o.nslotev[p->slot]++] = i;
  /* it could not have gone before the tasks it waited for had ended */
  for (int a = 0; a < w_o.nacc; a++) if (w_o.acc[a].k == W_OA_ENDS) {
    WOrdObj *o = w_ord_obj(w_o.acc[a].o);
    for (int k = 0; k < o->nends; k++) w_ord_join(p, w_o.ev[o->ends[k]].clock, w_o.ev[o->ends[k]].nclock);
  }
  int n = 0;
  for (int a = 0; a < w_o.nacc; a++) {
    WOrdAcc x = w_o.acc[a];
    if (x.k > W_OA_W && x.k != W_OA_SEES) continue;
    WOrdObj *o = w_ord_obj(x.o);
    if (o->w >= 0) { W_GROW(w_o.races, n, w_o.craces); w_o.races[n++] = o->w; }
    if (x.k == W_OA_W) for (int k = 0; k < o->nr; k++) { W_GROW(w_o.races, n, w_o.craces); w_o.races[n++] = o->r[k]; }
  }
  /* the latest first, so that one that another lies between is no race */
  if (n > 1) qsort(w_o.races, (size_t)n, sizeof(int), w_ord_late);
  int m = 0;
  for (int k = 0; k < n; k++) {
    WOrdEv *v = &w_o.ev[w_o.races[k]];
    if (w_ord_before(v, p->clock, p->nclock)) continue;
    w_ord_join(p, v->clock, v->nclock);
    w_o.races[m++] = w_o.races[k];
  }
  /* what it got came from these. It could have begun before them, and waited:
     a send to a full channel does, whose room a receive made. So a race
     stays one with such a step between */
  int nfree = p->nclock;
  uint32_t *freely = m ? (uint32_t *)w_ord_room(sizeof(uint32_t) * (size_t)nfree) : NULL;
  if (m) memcpy(freely, p->clock, sizeof(uint32_t) * (size_t)nfree);
  for (int a = 0; a < w_o.nacc; a++) {
    WOrdAcc x = w_o.acc[a];
    if (x.k == W_OA_EV) { WOrdEv *v = &w_o.ev[x.o]; if ((int)x.o < i && v->epoch == e->epoch) w_ord_join(p, v->clock, v->nclock); }
    else if (x.k == W_OA_AFTER) { int w = w_ord_obj(x.o)->w; if (w >= 0) w_ord_join(p, w_o.ev[w].clock, w_o.ev[w].nclock); }
  }
  for (int a = 0; a < w_o.nacc; a++) {
    WOrdAcc x = w_o.acc[a];
    WOrdObj *o = w_ord_obj(x.o);
    if (x.k == W_OA_W) { o->w = i; o->nr = 0; }
    else if (x.k == W_OA_R) { W_GROW(o->r, o->nr, o->cr); o->r[o->nr++] = i; }
    else if (x.k == W_OA_END) { W_GROW(o->ends, o->nends, o->cends); o->ends[o->nends++] = i; }
  }
  e->nclock = p->nclock;
  e->clock = (uint32_t *)w_ord_room(sizeof(uint32_t) * (size_t)p->nclock);
  memcpy(e->clock, p->clock, sizeof(uint32_t) * (size_t)p->nclock);
  w_o.clocks += sizeof(uint32_t) * (size_t)p->nclock;
  for (int k = 0; k < w_o.nwoke; k++) w_ord_join(w_o.woke[k], e->clock, e->nclock);
  if (i >= w_o.fresh && !w_o.blocked) for (int k = 0; k < m; k++) w_ord_race(w_o.races[k], i, freely, nfree);
}
static void w_ord_print_free(WOrdPrint *p) { if (p && --p->refs == 0) free(p); }
static void w_ord_step_end(void) {
  WOrdProc *p = w_o.cur;
  if (!p) return;
  int i = w_o.nev;
  WOrdEv *e = &w_o.ev[i];
  e->op = p->op; e->where = p->where;
  if (w_o.analyse) {
    int n = 0;
    for (int a = 0; a < w_o.nacc; a++) if (w_o.acc[a].k <= W_OA_W || w_o.acc[a].k == W_OA_SEES) n++;
    e->print = (WOrdPrint *)w_raw(sizeof(WOrdPrint) + sizeof(WOrdAcc) * (size_t)n);
    e->print->refs = 1; e->print->n = 0;
    for (int a = 0; a < w_o.nacc; a++) if (w_o.acc[a].k <= W_OA_W || w_o.acc[a].k == W_OA_SEES) e->print->a[e->print->n++] = w_o.acc[a];
    w_ord_analyse(i);
    if (i >= W_ORD_EVENTS || w_o.clocks > W_ORD_CLOCKS) { w_o.big = true; w_o.analyse = false; }
  }
  p->last = i;
  w_o.nev++;
  w_o.nacc = w_o.nwoke = 0;
  w_o.cur = NULL;
  w_ord_due(p);
}
static void w_ord_step_begin(WOrdProc *p) {
  if (p->ready) { w_ord_unlist(&w_o.ready, &w_o.ready_last, p); p->ready = false; }
  w_o.cur = p;
  p->steps++;
  p->op = 0;
  if (p->stop) w_ord_touch(W_OA_R, p->stop);
  WFiber *f = p->f;
  if (f && !f->start) for (WScope *s = f->scopes; s; s = s->prev) w_ord_touch(W_OA_R, s->g->ord);
}

/* ---- whose turn it is ---- */

/* The timers due by now become something that can run, `by` having set
   them, or the clock having moved. */
static void w_ord_due(WOrdProc *by) {
  WTimers *h = &w_tm_main;
  while (h->n && h->heap[0]->at <= w_vnow_ns) {
    WTimer *t = h->heap[0];
    w_tm_unlink(h, t);
    WOrdProc *p = w_ord_proc(t->ord);
    p->t = t; p->deadline = t->fire != NULL;
    p->tobj = t->fire ? w_ord_mix(t->ord, 3) : t->sel->ord;
    w_ord_list(&w_o.due, &w_o.due_last, p);
    if (by && w_o.analyse && by->epoch == w_o.epoch) w_ord_join(p, by->clock, by->nclock);
  }
}
/* A timer's step: it rings, unless it was taken back meanwhile. */
static void w_ord_ring(WOrdProc *p) {
  w_ord_unlist(&w_o.due, &w_o.due_last, p);
  w_ord_step_begin(p);
  WTimer *t = p->t;
  p->t = NULL; p->ended = true;
  w_o.ev[w_o.nev].dead = !t;
  if (!t) w_ord_touch(W_OA_R, p->tobj);
  else if (t->fire) { w_ord_touch(W_OA_W, p->tobj); t->fire(t->arg); }
  else { WFiber *f = t->f; if (w_tok_claim(t->sel, t->idx)) { w_ord_touch(W_OA_W, p->tobj); w_wake(f); } else w_ord_touch(W_OA_R, p->tobj); }
  w_ord_step_end();
}
static WOrdProc *w_ord_nth(WOrdProc *now, WOrdProc *last) {   /* those that can run: now, the ready ones, the timers */
  if (!last) return now ? now : w_o.ready ? w_o.ready : w_o.due;
  if (last == now) return w_o.ready ? w_o.ready : w_o.due;
  if (last->next) return last->next;
  return last->ready && last != now ? w_o.due : NULL;
}
static bool w_ord_apart(const WOrdPrint *a, const WOrdPrint *b) {
  for (int i = 0; i < a->n; i++) for (int k = 0; k < b->n; k++)
    if (a->a[i].o == b->a[k].o && (a->a[i].k == W_OA_W || b->a[k].k == W_OA_W)) return false;
  return true;
}
/* The step after the ones so far is whose? `now`: the task at a point, which
   could go on. NULL: nobody's, ever. */
static WOrdProc *w_ord_choose(WOrdProc *now) {
  int i = w_o.nev;
  if (!now && !w_o.ready && !w_o.due) {
    if (!w_tm_main.n) return NULL;
    if (w_tm_main.heap[0]->at > w_vnow_ns) w_vnow_ns = w_tm_main.heap[0]->at;
    w_o.epoch++; w_o.nslots = 0; w_o.nobj = 0; w_ord_clear(&w_o.objs);
    w_ord_due(NULL);
  }
  /* unless told otherwise a task goes on until it waits, then the one that
     has been ready for longest does, and then the timer set first: the one
     order a test has without all this */
  bool others = w_o.ready || w_o.due;
  if (now && (w_o.streak_of != now || !others)) { w_o.streak_of = now; w_o.streak = 0; }
  bool aside = now && others && (w_o.yielded || ++w_o.streak > W_ORD_STREAK);
  w_o.yielded = false;
  if (aside) { w_o.streak = 0; now->ready = true; w_ord_list(&w_o.ready, &w_o.ready_last, now); now = NULL; }
  WOrdProc *dflt = w_ord_nth(now, NULL), *to = NULL, *p;
  if (w_o.mode == W_OM_SEARCH && !w_o.blocked && w_o.analyse) {
    if (i < w_o.nnode) {
      for (p = dflt; p; p = w_ord_nth(now, p)) if (p->id == w_o.node[i].chosen) to = p;
      if (!to) { w_o.unstable = w_o.blocked = true; w_o.nnode = i; }
    } else {
      if (w_o.nnode == w_o.cnode) {
        int was = w_o.cnode;
        W_GROW(w_o.node, w_o.nnode, w_o.cnode);
        memset(w_o.node + was, 0, sizeof(WOrdNode) * (size_t)(w_o.cnode - was));
      }
      WOrdNode *n = &w_o.node[i], *b = i ? n - 1 : NULL;
      n->ntodo = n->nsl = 0;
      for (int k = 0; b && k < b->nsl; k++) if (w_ord_apart(b->sl[k].print, w_o.ev[i - 1].print)) {
        W_GROW(n->sl, n->nsl, n->csl);
        n->sl[n->nsl++] = b->sl[k]; b->sl[k].print->refs++;
      }
      for (p = dflt; p && !to; p = w_ord_nth(now, p)) if (!w_ord_asleep(n, p->id)) to = p;
      if (to) { n->chosen = to->id; w_o.nnode++; }
      else {   /* every order from here on has been tried */
        w_o.blocked = true;
        for (int k = 0; k < n->nsl; k++) w_ord_print_free(n->sl[k].print);
        n->nsl = 0;
      }
    }
  } else if (w_o.mode == W_OM_GUIDED) {
    for (int k = 0; k < w_o.ndev && !to; k++) if (!w_o.dev[k].used && w_o.dev[k].at == dflt->id && w_o.dev[k].step == dflt->steps)
      for (p = dflt; p && !to; p = w_ord_nth(now, p)) if (p->id == w_o.dev[k].to) { to = p; w_o.dev[k].used = true; }
  } else if (w_o.mode == W_OM_RANDOM) {
    if (w_o.runs % 2) {
      if (w_ord_draw() % 4 == 0) {
        int n = 0;
        for (p = dflt; p; p = w_ord_nth(now, p)) n++;
        n = (int)(w_ord_draw() % (uint64_t)n);
        for (to = dflt; n > 0; n--) to = w_ord_nth(now, to);
      }
    } else {
      for (int k = 0; k < 3; k++) if (w_o.change[k] == i) dflt->prio = (uint64_t)k + 1;
      if (aside) w_o.ready_last->prio = 1;
      for (p = dflt; p; p = w_ord_nth(now, p)) {
        if (!p->prio) p->prio = w_ord_draw() | (uint64_t)1 << 32;
        if (!to || p->prio > to->prio) to = p;
      }
    }
  }
  if (!to) to = dflt;
  if (now && to != now) { now->ready = true; w_ord_list(&w_o.ready, &w_o.ready_last, now); }
  W_GROW(w_o.ev, i, w_o.cev);
  memset(&w_o.ev[i], 0, sizeof(WOrdEv));
  w_o.ev[i].p = to; w_o.ev[i].dflt = dflt; w_o.ev[i].dstep = dflt->steps;
  w_o.ev[i].epoch = w_o.epoch; w_o.ev[i].now = w_vnow_ns;
  return to;
}
#define W_ORD_ENDLESS "the test does not end in this order of its tasks: it has taken 1000000 steps"
#define W_ORD_STUCK "all tasks are blocked (deadlock)"
static void w_ord_failed(const char *msg, const char *where);
/* The scheduler: what runs next. */
static WFiber *w_ord_next(void) {
  while (!w_o.abort) {
    WOrdProc *p = w_o.nextp;
    w_o.nextp = NULL;
    if (!p) { w_ord_step_end(); p = w_ord_choose(NULL); }
    if (!p) { w_ord_failed(W_ORD_STUCK, "every task is waiting"); break; }
    if (w_o.nev > W_ORD_STEPS) { w_ord_failed(W_ORD_ENDLESS, "?"); break; }
    if (!p->f) { w_ord_ring(p); continue; }
    w_ord_step_begin(p);
    return p->f;
  }
  return w_main_fiber;
}
/* A point: another task may go first. */
static void w_ord_point(WFiber *f, bool aside) {
  WOrdProc *p = (WOrdProc *)f->ord;
  if (w_o.nev > W_ORD_STEPS) w_fatal_c(W_ORD_ENDLESS, p->where ? p->where : "?");
  w_ord_step_end();
  w_o.yielded = aside;
  WOrdProc *to = w_ord_choose(p);
  if (to == p) { w_ord_step_begin(p); return; }
  w_o.nextp = to;
  w_park(NULL, NULL);
}
static void w_ord_resumed(void) { if (w_o.abort && w_current() == w_main_fiber) { w_o.abort = false; _longjmp(w_o.jb, 1); } }

W_RT void w_ord_at(const void *obj, int64_t op, const char *where) {
  if (__builtin_expect(!w_ord_on, 1)) return;
  WFiber *f = w_current();
  if (!f || !f->ord || !w_o.cur) return;
  if (!f->in_update && !f->in_cb) w_ord_point(f, false);
  else if (w_o.cur->op) op = 0;
  if (op) { w_o.cur->op = (int)op; w_o.cur->where = where; }
  if (obj && op >= W_OP_GET && op <= W_OP_UPDATE) w_ord_touch(op == W_OP_GET || op == W_OP_SHARED_GET ? W_OA_R : W_OA_W, w_ord_ptr(obj)->id);
}

/* ---- a run ---- */

/* What a task printed: kept in the first run, until it is clear that the
   test passes, and then dropped. */
static bool w_ord_text(const char *s, size_t n) {
  if (w_o.hold) {
    if (w_o.nout + n > w_o.cout) { w_o.cout = (w_o.nout + n) * 2; w_o.out = (char *)w_realloc(w_o.out, w_o.cout); }
    memcpy(w_o.out + w_o.nout, s, n);
    w_o.nout += n;
  }
  return w_o.hold || w_o.quiet;
}
static const char *w_ord_does(int op) {
  static const char *const does[] = { "", "receives from a channel", "sends to a channel", "closes a channel", "selects", "starts a task",
    "reads an Atomic", "sets an Atomic", "adds to an Atomic", "swaps an Atomic", "compares and sets an Atomic",
    "reads a Shared", "sets a Shared", "updates a Shared", "uses its files", "uses the network", "sets a fault", "waits for its tasks" };
  return op > 0 && op < (int)(sizeof does / sizeof *does) ? does[op] : "waits";
}
static void w_ord_who(const WOrdProc *p, char *b, size_t n) {
  if (!p->num) snprintf(b, n, "the test");
  else snprintf(b, n, "task %d", p->num);
}
/* The steps of the standard library are its own business, but for what they
   send and which files they use. */
static bool w_ord_std(const char *where) { return !where || strncmp(where, "<std>", 5) == 0; }
static bool w_ord_shown(const WOrdEv *e) {
  return (e->op && (e->note || !w_ord_std(e->where))) || (e->p->deadline && !e->dead);
}
/* The order that failed, for people. */
static void w_ord_tell(const char *msg, const char *where) {
  char who[64];
  w_out_release_all();
  fflush(stdout);
  fprintf(stderr, "panic: %s\n  --> %s\n", msg, where);
  int lines = 0, inside = 0, wide = 8;
  for (int i = 0; i < w_o.nev; i++) { WOrdEv *e = &w_o.ev[i]; if (w_ord_shown(e)) lines++; else if (e->op) inside++; }
  fprintf(stderr, "  in order %lld of its tasks:\n", (long long)w_o.runs);
  int skip = lines > W_ORD_SHOW ? lines - W_ORD_SHOW : 0;
  if (inside) fprintf(stderr, "    (without %d steps inside the standard library)\n", inside);
  if (skip) fprintf(stderr, "    (%d steps before these)\n", skip);
  int64_t now = -1;
  for (int i = 0; i < w_o.nev; i++) {
    WOrdEv *e = &w_o.ev[i];
    bool rings = e->p->deadline && !e->dead;
    if (!w_ord_shown(e)) { if (now < 0) now = e->now; continue; }
    if (skip-- > 0) { now = e->now; continue; }
    if (now >= 0 && e->now != now) {
      long long ms = (long long)((e->now - now) / 1000000);
      fprintf(stderr, "    %lld%s later\n", ms % 1000 ? ms : ms / 1000, ms % 1000 ? "ms" : "s");
    }
    now = e->now;
    if (rings) { fprintf(stderr, "    a deadline passes\n"); continue; }
    w_ord_who(e->p, who, sizeof who);
    char what[160];
    snprintf(what, sizeof what, "%s", e->note ? e->note : w_ord_does(e->op));
    if (e->starts) snprintf(what, sizeof what, "starts task %d", e->starts);
    if (w_ord_std(e->where)) fprintf(stderr, "    %-*s %s\n", wide, who, what);
    else fprintf(stderr, "    %-*s %-28s %s\n", wide, who, what, e->where);
  }
  if (strcmp(msg, W_ORD_STUCK) == 0) {
    fprintf(stderr, "  and these wait for ever:\n");
    WOrdProc **left = (WOrdProc **)w_raw(sizeof(WOrdProc *) * (size_t)(w_o.nproc + 1));
    int n = 0;
    for (WOrdProc *p = w_o.all; p; p = p->all) if (p->f && !p->ended) left[n++] = p;
    for (int i = n - 1, k = 0; i >= 0; i--, k++) {
      if (k == W_ORD_SHOW) { fprintf(stderr, "    and %d more\n", i + 1); break; }
      w_ord_who(left[i], who, sizeof who);
      fprintf(stderr, "    %-*s %-28s %s\n", wide, who, w_ord_does(left[i]->op), left[i]->where && left[i]->op != W_OP_JOIN ? left[i]->where : "");
    }
    free(left);
  }
  exit(1);
}
/* A panic that nothing catches, or a deadlock: this run is over. */
static void w_ord_failed(const char *msg, const char *where) {
  w_ord_step_end();
  if (w_o.last) w_ord_tell(msg, where);
  free(w_o.msg); free(w_o.where);
  w_o.msg = w_strdup(msg); w_o.where = w_strdup(where);
  w_o.failed = w_o.abort = true;
  w_o.nextp = NULL;
}
__attribute__((noreturn)) static void w_ord_fatal(const char *msg, const char *where) {
  w_ord_failed(msg, where);
  w_out_locked = 0;
  WWorker *w = w_self();
  WFiber *f = w->current;
  if (f == w_main_fiber) { w_o.abort = false; _longjmp(w_o.jb, 1); }
  w->after = NULL;
  w_switch(f, &w->sched, 1);
  __builtin_unreachable();
}
/* Everything as it was before the test ran. What an abandoned run held is
   not given back: there are few of them, and then the program ends. */
static void w_ord_fresh(void) {
  for (int i = 0; i < w_o.nev; i++) w_ord_print_free(w_o.ev[i].print);
  w_o.chunk = NULL; w_o.used = w_o.clocks = 0;
  w_o.cur = w_o.nextp = w_o.ready = w_o.ready_last = w_o.due = w_o.due_last = w_o.all = w_o.streak_of = NULL;
  w_o.yielded = w_o.blocked = w_o.failed = w_o.abort = false;
  w_o.nproc = w_o.nev = w_o.nslots = w_o.nacc = w_o.nwoke = w_o.nptr = w_o.nobj = 0;
  w_o.epoch++;
  w_ord_clear(&w_o.ptrs); w_ord_clear(&w_o.objs);
  w_o.analyse = w_o.mode == W_OM_SEARCH;
  w_vnow_ns = 0;
  while (w_tm_main.n) w_tm_unlink(&w_tm_main, w_tm_main.heap[w_tm_main.n - 1]);
  w_tm_main.seq = 0;
  w_live_groups = NULL; w_held = 0;
  w_stopping = 0; w_io_waiters = 0;
  w_vfs_reset();
  w_mem_reset();
  WFiber *f = w_main_fiber;
  f->catch_top = NULL; f->arena = NULL; f->scopes = NULL; f->wait = NULL; f->in_cb = NULL; f->upd_where = NULL; f->out = NULL; f->cb_foreign = NULL;
  f->cancelled = f->unwinding = f->hold = f->in_update = f->wlock = 0;
  f->park_state = W_RUNNING;
  w_stk_get()->arena = NULL;
  w_o.mainp = w_ord_proc(1);
  w_o.mainp->f = f;
  f->ord = w_o.mainp;
  for (int k = 0; k < w_o.ndev; k++) w_o.dev[k].used = false;
}
/* Run the test once: does it pass? */
__attribute__((noinline)) static bool w_ord_once(void) {
  w_ord_fresh();
  if (_setjmp(w_o.jb) == 0) {
    w_ord_step_begin(w_ord_choose(w_o.mainp));
    w_o.run();
    w_ord_step_end();
    /* timers that were taken back in the last instant: another order may
       have them ring first */
    while (w_o.due) w_ord_ring(w_ord_choose(NULL));
  }
  w_o.work += w_o.nev;
  return !w_o.failed;
}
/* The next order to try, by the last place where one is left. */
static bool w_ord_further(void) {
  while (w_o.nnode > 0) {
    WOrdNode *n = &w_o.node[w_o.nnode - 1];
    W_GROW(n->sl, n->nsl, n->csl);
    WOrdPrint *p = w_o.ev[w_o.nnode - 1].print;
    p->refs++;
    n->sl[n->nsl++] = (WOrdSleep){ n->chosen, p };
    while (n->ntodo) {
      uint64_t id = n->todo[--n->ntodo];
      if (w_ord_asleep(n, id)) continue;
      n->chosen = id;
      w_o.fresh = w_o.nnode - 1;
      return true;
    }
    for (int k = 0; k < n->nsl; k++) w_ord_print_free(n->sl[k].print);
    n->nsl = 0;
    w_o.nnode--;
  }
  return false;
}
/* A run failed. Find a simpler one that fails the same, and show it. */
__attribute__((noreturn)) static void w_ord_report(void) {
  w_o.quiet = true; w_o.hold = false;
  char *msg = w_strdup(w_o.msg), *where = w_strdup(w_o.where);
  for (int i = 0; i < w_o.nev; i++) if (w_o.ev[i].p != w_o.ev[i].dflt) {
    W_GROW(w_o.dev, w_o.ndev, w_o.cdev);
    w_o.dev[w_o.ndev++] = (WOrdDev){ w_o.ev[i].dflt->id, w_o.ev[i].dstep, w_o.ev[i].p->id, false };
  }
  w_o.mode = W_OM_GUIDED;
  if (w_ord_once() || strcmp(w_o.msg, msg) != 0) {
    fflush(stdout);
    fprintf(stderr, "panic: %s\n  --> %s\n  in order %lld of its tasks, and not when that order ran again: the test depends on something else too\n", msg, where, (long long)w_o.runs);
    exit(1);
  }
  WOrdDev *all = (WOrdDev *)w_raw(sizeof(WOrdDev) * (size_t)(w_o.ndev + 1));
  int tries = 0;
  for (int size = (w_o.ndev + 1) / 2; size > 0; size = size > 1 ? (size + 1) / 2 : 0) {
    for (int at = w_o.ndev - size; tries < W_ORD_TRIES && w_o.ndev > 0; at -= size) {
      int from = at < 0 ? 0 : at, n = w_o.ndev;
      int to = at < 0 ? at + size : from + size;
      if (to > n) to = n;
      if (to <= from) break;
      memcpy(all, w_o.dev, sizeof(WOrdDev) * (size_t)n);
      memmove(w_o.dev + from, w_o.dev + to, sizeof(WOrdDev) * (size_t)(n - to));
      w_o.ndev = n - (to - from);
      tries++;
      if (w_ord_once() || strcmp(w_o.msg, msg) != 0) { memcpy(w_o.dev, all, sizeof(WOrdDev) * (size_t)n); w_o.ndev = n; }
      if (at <= 0) break;
    }
  }
  w_o.quiet = false; w_o.last = true;
  w_ord_once();
  w_fatal_c(msg, where);   /* not reached: that run fails as the last one did */
}
/* Run the test in as many orders as `runs` or `ns` allow (0: the usual), on
   the main task. Ends the program with the order if one fails. */
W_RT void w_orders(void (*run)(void), int64_t runs, int64_t ns) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  int64_t t0 = (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec, used = 0;
  int64_t most = runs > 0 ? runs : ns > 0 ? INT64_MAX : W_ORD_RUNS, steps = runs > 0 || ns > 0 ? INT64_MAX : W_ORD_TOTAL;
  bool all = false;
  w_o.run = run;
  w_o.seed = w_o.rng = g_rand_state;
  w_o.ptrs.stamp = w_o.objs.stamp = 1;
  w_o.hold = true;
  w_ord_on = true;
  for (int64_t searched = 0;; searched++) {
    bool ok = w_ord_once();
    if (!w_o.blocked || !ok) w_o.runs++;
    if (!ok) w_ord_report();
    if (w_o.hold) { w_o.hold = false; w_o.quiet = true; w_o.est = w_o.nev; }
    if (w_o.unstable || w_o.big) break;
    if (!w_ord_further()) { all = true; break; }
    clock_gettime(CLOCK_MONOTONIC, &ts);
    used = (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec - t0;
    if (searched >= most / 2 || w_o.work >= steps / 2 || (ns > 0 && used >= ns / 2)) break;
  }
  w_o.mode = W_OM_RANDOM;
  while (!all && w_o.runs < most && w_o.work < steps && (ns <= 0 || used < ns)) {
    for (int k = 0; k < 3; k++) w_o.change[k] = (int)(w_ord_draw() % (uint64_t)(w_o.est + 1));
    w_o.runs++;
    if (!w_ord_once()) w_ord_report();
    if (w_o.nev > w_o.est) w_o.est = w_o.nev;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    used = (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec - t0;
  }
  if (!all && ns > 0) w_from_outside();   /* how far it got is the machine's doing */
  w_ord_fresh();
  w_ord_on = false;
  w_main_fiber->ord = NULL;
  for (int i = 0; i < w_o.cnode; i++) {
    for (int k = 0; i < w_o.nnode && k < w_o.node[i].nsl; k++) w_ord_print_free(w_o.node[i].sl[k].print);
    free(w_o.node[i].todo); free(w_o.node[i].sl);
  }
  for (int i = 0; i < w_o.cobj; i++) { free(w_o.obj[i].r); free(w_o.obj[i].ends); }
  for (int i = 0; i < w_o.cslots; i++) free(w_o.slotev[i]);
  while (w_o.chunks) { WOrdChunk *c = w_o.chunks; w_o.chunks = c->next; free(c); }
  free(w_o.node); free(w_o.obj); free(w_o.slotev); free(w_o.nslotev); free(w_o.cslotev); free(w_o.ev); free(w_o.acc); free(w_o.woke);
  free(w_o.ptr); free(w_o.ptrs.e); free(w_o.objs.e); free(w_o.races); free(w_o.dev);
  if (w_o.nout) fwrite(w_o.out, 1, w_o.nout, stdout);
  free(w_o.out);
  fflush(stdout);
  fprintf(stderr, "limen-orders: %lld %s\n", (long long)w_o.runs, all ? "all" : "some");
}
#else
W_RT void w_ord_at(const void *obj, int64_t op, const char *where) { (void)obj; (void)op; (void)where; }
W_RT void w_orders(void (*run)(void), int64_t runs, int64_t ns) { (void)runs; (void)ns; run(); }
#endif
