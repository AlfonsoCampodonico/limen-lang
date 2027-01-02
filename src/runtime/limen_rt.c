/* Limen C runtime: the definitions, after limen_rt.h (see the note at the
   top of it). Functions are W_RT: static in a one-file build, callable from
   the program's pieces when the runtime is an object. */
/* The work stacks of w_share, w_eq, w_show, w_cmp and w_hash (limen_rt.h).
   Each grows as needed and is given back when a large one empties, or when
   the thread ends: they hang off one block of the thread's, which is also
   the value of a pthread key, so the key's destructor frees them without
   reading thread-local variables (not safe in a destructor on Darwin). */
/* Small blocks are kept when freed, for the thread's next allocation of
   their size: most programs that work on trees and lists spend more on
   malloc and free than on anything else. A block's class is its size in
   steps of 16 bytes, the header included, or 0 when it is too large to
   keep. Each is an ordinary malloc block, so it does not matter which
   thread frees it, and what a thread keeps is bounded (W_POOL_KEEP bytes in
   all, and one block of each class past that) and given back when the
   thread ends. The bound is a few MB so that dropping a tree of thousands
   of values and building the next one, as a program reading one JSON
   document after another does, needs no malloc. The sanitizers see every
   allocation: with them nothing is kept, unless W_POOL_ON is given. */
#define W_POOL_CLASSES 32
#define W_POOL_KEEP (4 << 20)
#define W_SPARE_KEEP (8 << 20)
#define W_SPARE_BATCH 64
#if defined(W_POOL_ON)   /* as given: test/run.py's "blocks" cases */
#elif defined(LIMEN_BOARD)   /* memory is short, and its malloc is quick (limen_board.c) */
#define W_POOL_ON 0
#elif defined(__SANITIZE_ADDRESS__) || defined(__SANITIZE_THREAD__)
#define W_POOL_ON 0
#elif defined(__has_feature)
#if __has_feature(address_sanitizer) || __has_feature(thread_sanitizer) || __has_feature(memory_sanitizer)
#define W_POOL_ON 0
#endif
#endif
#ifndef W_POOL_ON
#define W_POOL_ON 1
#endif
/* Larger blocks, up to 64 KB, are kept too, a few of each size: a server
   that builds an answer of some KB for each request, or a list grown item by
   item, gets back what it just let go of, where malloc would search, split
   and join. Their class is W_MID and more than how many steps of 16 bytes
   they are, so that a block is used for what
   fits it: at least four fifths of it, or what a program keeps for long
   would hold on to the rest. */
#if W_POOL_ON && !defined(LIMEN_ONE)
#define W_MID_ON 1
#else
#define W_MID_ON 0
#endif
#define W_MID (1 << 16)
#define W_MID_BYTES 65536
#define W_MID_LISTS 8   /* by the size's power of two, from 512 on */
#define W_MID_KEEP 4    /* of each, by a thread */
/* Arenas (`arena.run`, and each request of an http server). While a task has
   one open, its small blocks (those with a class, above) are cut in turn
   from 64 KB chunks instead of coming from malloc, so what one request makes
   lies together, and when nothing of it is left the chunks start again from
   the beginning, whole. A block of class c has size_class -c.

   Nothing has to stay inside. Values are counted and dropped as always; the
   arena only decides where blocks come from. What is still alive when the
   arena closes (its result, a value put in a Shared or sent to another task)
   stays where it is, and the arena waits with its chunks, on a thread's list
   of idle ones, for the next task that opens one. That one takes the free
   blocks around the survivors first, so a small value kept from each request
   costs its own size and not a chunk.

   Only the task that has an arena open touches it. A block freed by anyone
   else (another task, or this one after closing it) goes on `remote`, which
   anyone pushes to and only the one with the arena open takes from, all at
   once. Tasks started inside allocate as usual. */
#if W_POOL_ON && !defined(LIMEN_ONE)
#define W_ARENA_ON 1
#else
#define W_ARENA_ON 0
#endif
#define W_CHUNK_BYTES 65536
#define W_CHUNK_KEEP 128   /* chunks (8 MB) an empty arena keeps for the next task... */
#define W_CHUNK_IDLE 8     /* ...and one with a newer idle arena before it */
#define W_ARENA_KEEP 8     /* idle arenas a thread keeps, before it shares half of them */
#define W_ARENA_SHARED 32  /* idle arenas all threads share, if the others are empty */
#define W_FREED (-1)       /* the kind of an arena's free block, for w_arena_sweep */
typedef struct WChunk { struct WArena *arena; struct WChunk *next; char *end; int64_t pad; } WChunk;   /* aligned to its size; end: where its blocks end, once it is full */
struct WArena {
  struct WArena *next;       /* the task's outer arena; the next idle one */
  WChunk *first, *cur;       /* cur: where blocks are cut from; the chunks after it are unused */
  char *p, *e;               /* the rest of cur */
  int64_t live, chunks, sweep_at;
  WHdr *remote;
  WHdr *pool[W_POOL_CLASSES + 1];
};
typedef struct { void (*kids)(void *); void *o; } WShareItem;
typedef struct { WEqFn f; void *a, *b; int64_t i; } WEqItem;
/* f == NULL: i bytes of text, on top of the text stack */
typedef struct { WShowFn f; void *v; int64_t i, pos; } WShowItem;
/* f == NULL: an answer found ahead of time, i (w_cmp_res) */
typedef struct { WCmpFn f; void *a, *b; int64_t i; } WCmpItem;
/* A fresh part, or (wait) a call waiting at part i, with h the hash before
   that part's */
typedef struct { WHashFn f; void *o; int64_t i; uint64_t h; int wait; } WHashItem;
typedef struct WStacks {
  WShareItem *sh; WEqItem *eq; WShowItem *show, *show_tmp; char *text; WCmpItem *cmp; WHashItem *hash;
  int64_t sh_cap, eq_cap, show_cap, show_tmp_cap, text_cap, cmp_cap, hash_cap;
  char *buf_spare; int64_t buf_spare_cap;   /* a WBuf's block, kept for the next buf_init */
  WHdr *pool[W_POOL_CLASSES + 1]; int64_t pool_n;   /* freed blocks, see w_alloc_k, and how many steps of 16 bytes they are */
  WHdr *over[W_POOL_CLASSES + 1]; int32_t over_n[W_POOL_CLASSES + 1];   /* freed blocks beyond W_POOL_KEEP, on their way to w_spare */
  WHdr *mid[W_MID_LISTS]; int32_t mid_n[W_MID_LISTS];   /* freed blocks of W_MID, and how many */
  WHdr *rel_queue; int rel_busy;            /* w_release's */
  WWorker *self;                            /* w_self_tls, for w_alloc_k: one thread-local read, not two */
  struct WArena *arena;                     /* the one the running task has open: set on every switch */
  struct WArena *arenas; int64_t arenas_n;  /* idle ones */
  int64_t live, allocs;                     /* this thread's part of w_live and w_allocs */
  int64_t started, finished;                /* and of the tasks started and finished, for w_runtime_stats */
  int64_t fibers;                           /* and of w_fibers_alive: those it made less those it freed */
  bool forever;                             /* what is shared now becomes immortal (limen_forever) */
#ifdef W_INSPECT
  int64_t bytes, sample_at;                 /* bytes it has allocated, and how many when the next is noted (w_hp_take) */
  uint64_t sample_rand;
  pthread_t thread;
#ifdef __linux__
  int tid, timer; bool timed;               /* its timer while the CPU is watched (w_cpu_arm) */
#endif
#endif
  struct WStacks *prev, *next;              /* in w_stk_all */
} WStacks;
static __thread WStacks *w_stk;
#ifdef W_INSPECT
/* limen_inspect.h. An allocation that was noted has a block of its own,
   whose size_class is W_SAMPLED more than its place among them. */
#define W_SAMPLED (1 << 22)
static int w_insp_on;
static int32_t w_hp_take(WStacks *s, size_t size);
static void w_hp_gone(int32_t class);
static size_t w_hp_size(int32_t class);
static void w_hp_grown(int32_t class, size_t size);
static void w_insp_thread(WStacks *s);
static void w_insp_thread_ends(WStacks *s);
static void w_insp_wait(WFiber *f);
static int64_t w_insp_now(void);
static void w_insp_gone(WFiber *f);
#define W_IS_NOTED(h) ((h)->size_class >= W_SAMPLED)
/* Whether these bytes more are to be noted */
#define W_HP_DUE(s, size) __builtin_expect(((s)->bytes += (int64_t)(size)) >= __atomic_load_n(&(s)->sample_at, __ATOMIC_RELAXED), 0)
#else
#define W_IS_NOTED(h) false
#endif
/* The allocations made and not yet freed, and those ever made: each thread
   counts its own, since a shared counter would cost every allocation an
   atomic operation, and the counts of the threads that ended are here. */
static pthread_mutex_t w_stk_mu = PTHREAD_MUTEX_INITIALIZER;
static WStacks *w_stk_all;
static int64_t w_live_ended, w_allocs_ended, w_started_ended, w_finished_ended, w_fibers_ended;
#define W_COUNT(field, n) __atomic_store_n(&(field), (field) + (n), __ATOMIC_RELAXED)   /* only its thread writes it */
W_RT int64_t w_live(void) {
  pthread_mutex_lock(&w_stk_mu);
  int64_t n = w_live_ended;
  for (WStacks *s = w_stk_all; s; s = s->next) n += __atomic_load_n(&s->live, __ATOMIC_RELAXED);
  pthread_mutex_unlock(&w_stk_mu);
  return n;
}
W_RT int64_t w_allocs(void) {
  pthread_mutex_lock(&w_stk_mu);
  int64_t n = w_allocs_ended;
  for (WStacks *s = w_stk_all; s; s = s->next) n += __atomic_load_n(&s->allocs, __ATOMIC_RELAXED);
  pthread_mutex_unlock(&w_stk_mu);
  return n;
}
static void w_tasks_counted(int64_t *started, int64_t *finished) {
  pthread_mutex_lock(&w_stk_mu);
  *started = w_started_ended; *finished = w_finished_ended;
  for (WStacks *s = w_stk_all; s; s = s->next) {
    /* finished first: one that finished had started */
    *finished += __atomic_load_n(&s->finished, __ATOMIC_ACQUIRE);
  }
  for (WStacks *s = w_stk_all; s; s = s->next) *started += __atomic_load_n(&s->started, __ATOMIC_ACQUIRE);
  pthread_mutex_unlock(&w_stk_mu);
}
W_RT int64_t w_fibers_alive(void) {
  pthread_mutex_lock(&w_stk_mu);
  int64_t n = w_fibers_ended;
  for (WStacks *s = w_stk_all; s; s = s->next) n += __atomic_load_n(&s->fibers, __ATOMIC_ACQUIRE);
  pthread_mutex_unlock(&w_stk_mu);
  return n;
}
static pthread_key_t w_stacks_key;
static pthread_once_t w_stacks_once = PTHREAD_ONCE_INIT;
/* w_stk still points at the block after this has freed it; nothing reads
   it then, since the thread is ending and runs no more Limen code */
static void w_arenas_orphan(WStacks *s);
static void w_stacks_free(void *p) {
  WStacks *s = (WStacks *)p;
  w_arenas_orphan(s);
  pthread_mutex_lock(&w_stk_mu);
#ifdef W_INSPECT
  w_insp_thread_ends(s);
#endif
  w_live_ended += s->live; w_allocs_ended += s->allocs;
  w_started_ended += s->started; w_finished_ended += s->finished; w_fibers_ended += s->fibers;
  if (s->prev) s->prev->next = s->next; else w_stk_all = s->next;
  if (s->next) s->next->prev = s->prev;
  pthread_mutex_unlock(&w_stk_mu);
  free(s->sh); free(s->eq); free(s->show); free(s->show_tmp); free(s->text); free(s->cmp); free(s->hash);
  free(s->buf_spare);
  for (int c = 1; c <= W_POOL_CLASSES; c++)
    for (int k = 0; k < 2; k++)
      for (WHdr *h = k ? s->over[c] : s->pool[c], *n; h; h = n) { n = h->next; free(h); }
  for (int c = 0; c < W_MID_LISTS; c++) for (WHdr *h = s->mid[c], *n; h; h = n) { n = h->next; free(h); }
  free(s);
}
static void w_stacks_key_new(void) { pthread_key_create(&w_stacks_key, w_stacks_free); }
__attribute__((noinline)) static WStacks *w_stk_new(void) {
  WStacks *s = (WStacks *)calloc(1, sizeof *s);
  if (!s) w_oom();
  pthread_once(&w_stacks_once, w_stacks_key_new);
  pthread_setspecific(w_stacks_key, s);
  s->self = w_self_tls;
  pthread_mutex_lock(&w_stk_mu);
  s->next = w_stk_all;
  if (s->next) s->next->prev = s;
  w_stk_all = s;
#ifdef W_INSPECT
  w_insp_thread(s);
#endif
  pthread_mutex_unlock(&w_stk_mu);
  w_stk = s;
  return s;
}
static inline WStacks *w_stk_get(void) { return __builtin_expect(w_stk != NULL, 1) ? w_stk : w_stk_new(); }
/* glibc puts 8 bytes of its own before a block and rounds the two up to 16
   together, so a block of c steps has room for 8 bytes more. */
#if defined(__GLIBC__) && defined(__LP64__)
#define W_BLOCK_MORE 8
#else
#define W_BLOCK_MORE 0
#endif
static inline size_t w_pool_class(size_t size) { return W_POOL_ON && size <= W_POOL_CLASSES * 16 + W_BLOCK_MORE ? (size + 15 - W_BLOCK_MORE) / 16 : 0; }
#if W_ARENA_ON
static inline struct WArena *w_arena_of(WHdr *h) { return ((WChunk *)((uintptr_t)h & ~(uintptr_t)(W_CHUNK_BYTES - 1)))->arena; }
static inline void w_arena_put(struct WArena *a, WHdr *h) {
  int32_t c = -h->size_class;
  h->kind = W_FREED;
  h->next = a->pool[c]; a->pool[c] = h;
  a->live--;
}
static void w_arena_take_remote(struct WArena *a) {
  if (!__atomic_load_n(&a->remote, __ATOMIC_RELAXED)) return;
  for (WHdr *h = __atomic_exchange_n(&a->remote, NULL, __ATOMIC_ACQUIRE), *n; h; h = n) { n = h->next; w_arena_put(a, h); }
}
__attribute__((noinline)) static void w_arena_grow(struct WArena *a) {
  if (a->cur) a->cur->end = a->p;
  WChunk *k = a->cur ? a->cur->next : a->first;
  if (!k) {
    void *m;
    if (posix_memalign(&m, W_CHUNK_BYTES, W_CHUNK_BYTES)) w_oom();
    k = (WChunk *)m;
    k->arena = a; k->next = NULL;
    if (a->cur) a->cur->next = k; else a->first = k;
    a->chunks++;
  }
  a->cur = k; a->p = (char *)(k + 1); a->e = (char *)k + W_CHUNK_BYTES;
}
static inline WHdr *w_arena_block(struct WArena *a, size_t c) {
  WHdr *h = a->pool[c];
  if (h) a->pool[c] = h->next;
  else {
    if ((size_t)(a->e - a->p) < c * 16) {
      w_arena_take_remote(a);
      if ((h = a->pool[c])) { a->pool[c] = h->next; a->live++; return h; }
      w_arena_grow(a);
    }
    h = (WHdr *)a->p; a->p += c * 16;
  }
  a->live++;
  return h;
}
static void w_arena_free(WStacks *s, WHdr *h) {
  struct WArena *a = w_arena_of(h);
  if (a == s->arena) { w_arena_put(a, h); return; }
  WHdr *old = __atomic_load_n(&a->remote, __ATOMIC_RELAXED);
  do h->next = old; while (!__atomic_compare_exchange_n(&a->remote, &old, h, 1, __ATOMIC_RELEASE, __ATOMIC_RELAXED));
}
/* Nothing in it is alive: start again, with `keep` chunks at most */
static void w_arena_reset(struct WArena *a, int keep) {
  if (a->cur) memset(a->pool, 0, sizeof a->pool);
  a->cur = NULL; a->p = a->e = NULL; a->sweep_at = 0;
  if (a->chunks <= keep) return;
  WChunk *k = a->first;
  for (int i = 1; i < keep; i++) k = k->next;
  for (WChunk *d = k->next, *n; d; d = n) { n = d->next; free(d); }
  k->next = NULL; a->chunks = keep;
}
static void w_arena_destroy(struct WArena *a) {
  for (WChunk *k = a->first, *n; k; k = n) { n = k->next; free(k); }
  free(a);
}
/* A large arena with a few survivors: give the chunks that hold none back.
   Every block is in place, so walking the chunks finds them all. Costs a
   look at each block, so not again until the arena has doubled. */
static void w_arena_sweep(struct WArena *a, int over) {
  if (a->chunks <= over || a->chunks < a->sweep_at) return;
  if (!a->cur) return;
  a->cur->end = a->p;
  memset(a->pool, 0, sizeof a->pool);
  WChunk **at = &a->first, *last = a->cur, *k = a->first, *kept = NULL;
  int used = 1;
  while (k) {
    WChunk *n = k->next;
    int live = 0;
    if (used)
      for (char *q = (char *)(k + 1); q < k->end && !live; q += (size_t)-((WHdr *)q)->size_class * 16) live = ((WHdr *)q)->kind != W_FREED;
    if (live) {
      for (char *q = (char *)(k + 1); q < k->end; q += (size_t)-((WHdr *)q)->size_class * 16) {
        WHdr *h = (WHdr *)q;
        if (h->kind == W_FREED) { h->next = a->pool[-h->size_class]; a->pool[-h->size_class] = h; }
      }
      *at = k; at = &k->next; kept = k;
    } else { free(k); a->chunks--; }
    if (k == last) used = 0;
    k = n;
  }
  *at = NULL;
  /* what is left of the last chunk kept is still free to cut from */
  a->cur = kept;
  a->p = kept ? kept->end : NULL; a->e = kept ? (char *)kept + W_CHUNK_BYTES : NULL;
  a->sweep_at = a->chunks * 2;
}
/* The idle arenas of no thread, for any to take. A task that waits may go on
   in another thread, which then has the arena when it closes. So a thread
   that mostly ends requests gets more arenas than it opens, and one that
   mostly starts them has to find them again here. */
static struct { pthread_mutex_t mu; struct WArena *first, **last; int64_t n; } w_arena_idle = { PTHREAD_MUTEX_INITIALIZER, NULL, NULL, 0 };
/* All of these with w_arena_idle.mu held. */
static void w_arena_idle_add(struct WArena *a) {
  a->next = NULL;
  if (w_arena_idle.first) *w_arena_idle.last = a; else __atomic_store_n(&w_arena_idle.first, a, __ATOMIC_RELAXED);
  w_arena_idle.last = &a->next;
  __atomic_store_n(&w_arena_idle.n, w_arena_idle.n + 1, __ATOMIC_RELAXED);
}
static struct WArena *w_arena_idle_pop(void) {
  struct WArena *a = w_arena_idle.first;
  if (!a) return NULL;
  __atomic_store_n(&w_arena_idle.first, a->next, __ATOMIC_RELAXED);
  __atomic_store_n(&w_arena_idle.n, w_arena_idle.n - 1, __ATOMIC_RELAXED);
  return a;
}
/* Give back what is empty of the first `look`, while there are too many.
   The others go to the end, so the next look is at others. */
static void w_arena_idle_trim(int look) {
  while (look-- > 0 && w_arena_idle.n > W_ARENA_SHARED) {
    struct WArena *a = w_arena_idle_pop();
    w_arena_take_remote(a);
    if (a->live) w_arena_idle_add(a); else w_arena_destroy(a);
  }
}
static void w_arenas_orphan(WStacks *s) {
  pthread_mutex_lock(&w_arena_idle.mu);
  for (struct WArena *a = s->arenas, *n; a; a = n) {
    n = a->next;
    w_arena_take_remote(a);
    if (a->live) w_arena_idle_add(a); else w_arena_destroy(a);
  }
  pthread_mutex_unlock(&w_arena_idle.mu);
  s->arenas = NULL; s->arenas_n = 0;
}
/* This thread has too many: the half it used last stays */
__attribute__((noinline)) static void w_arenas_share(WStacks *s) {
  struct WArena **at = &s->arenas, *a;
  for (int i = 0; i < W_ARENA_KEEP / 2; i++) at = &(*at)->next;
  a = *at; *at = NULL; s->arenas_n = W_ARENA_KEEP / 2;
  for (struct WArena *b = a; b; b = b->next) {
    w_arena_take_remote(b);
    if (!b->live) w_arena_reset(b, W_CHUNK_IDLE);
  }
  pthread_mutex_lock(&w_arena_idle.mu);
  for (struct WArena *n; a; a = n) { n = a->next; w_arena_idle_add(a); }
  w_arena_idle_trim(W_ARENA_KEEP * 2);
  pthread_mutex_unlock(&w_arena_idle.mu);
}
/* Open an arena for the running task, inside the one it may have open. */
W_TLS_FN void w_arena_open(void) {
  WStacks *s = w_stk_get();
  WFiber *f = s->self->current;
  struct WArena *a = s->arenas;
  if (a) { s->arenas = a->next; s->arenas_n--; }
  else if (__atomic_load_n(&w_arena_idle.first, __ATOMIC_RELAXED)) {
    pthread_mutex_lock(&w_arena_idle.mu);
    a = w_arena_idle_pop();
    pthread_mutex_unlock(&w_arena_idle.mu);
  }
  if (!a) {
    a = (struct WArena *)calloc(1, sizeof *a);
    if (!a) w_oom();
  }
  w_arena_take_remote(a);
  if (!a->live) w_arena_reset(a, W_CHUNK_KEEP); else w_arena_sweep(a, W_CHUNK_IDLE);
  a->next = f->arena; f->arena = s->arena = a;
  /* after many tasks at once: give an empty one back each time */
  if (__atomic_load_n(&w_arena_idle.n, __ATOMIC_RELAXED) > W_ARENA_SHARED && pthread_mutex_trylock(&w_arena_idle.mu) == 0) {
    w_arena_idle_trim(1);
    pthread_mutex_unlock(&w_arena_idle.mu);
  }
}
W_TLS_FN void w_arena_close(void) {
  WStacks *s = w_stk_get();
  WFiber *f = s->self->current;
  struct WArena *a = f->arena;
  f->arena = s->arena = a->next;
  w_arena_take_remote(a);
  if (!a->live) w_arena_reset(a, W_CHUNK_KEEP); else w_arena_sweep(a, W_CHUNK_KEEP);   /* a result still in use is often dropped before the next open: a small arena waits for it */
  struct WArena *b = s->arenas;
  if (b && b->chunks > W_CHUNK_IDLE) {
    w_arena_take_remote(b);
    if (!b->live) w_arena_reset(b, W_CHUNK_IDLE);
  }
  a->next = s->arenas; s->arenas = a;
  if (++s->arenas_n > W_ARENA_KEEP) w_arenas_share(s);
}
#else
static void w_arenas_orphan(WStacks *s) { (void)s; }
W_TLS_FN void w_arena_open(void) {}
W_TLS_FN void w_arena_close(void) {}
#endif
/* Freed blocks any thread may take, in batches of W_SPARE_BATCH linked by
   `next`, the batches of a class by their first block's `prev`. Where one
   thread makes what others free (a loop starting tasks, a task sending to a
   channel), the others' own blocks are soon enough for them, and giving the
   rest back to malloc one at a time has every thread wait for the lock of
   the arena they came from. */
static struct WSpare { pthread_mutex_t mu; WHdr *first; } __attribute__((aligned(64))) w_spare[W_POOL_CLASSES + 1] = { [0 ... W_POOL_CLASSES] = { PTHREAD_MUTEX_INITIALIZER, NULL } };
static int64_t w_spare_n;   /* how many steps of 16 bytes they are */
__attribute__((noinline)) static void w_spare_put(WStacks *s, WHdr *h, int32_t c) {
  if (__atomic_load_n(&w_spare_n, __ATOMIC_RELAXED) >= W_SPARE_KEEP / 16) { free(h); return; }
  h->next = s->over[c]; s->over[c] = h;
  if (++s->over_n[c] < W_SPARE_BATCH) return;
  s->over[c] = NULL; s->over_n[c] = 0;
  __atomic_fetch_add(&w_spare_n, (int64_t)c * W_SPARE_BATCH, __ATOMIC_RELAXED);
  w_mu_lock(&w_spare[c].mu);
  h->prev = w_spare[c].first;
  __atomic_store_n(&w_spare[c].first, h, __ATOMIC_RELAXED);
  pthread_mutex_unlock(&w_spare[c].mu);
}
/* A block for a thread that has none of class c. */
__attribute__((noinline)) static WHdr *w_spare_take(WStacks *s, size_t c) {
  WHdr *h = s->over[c];
  int64_t n = s->over_n[c];
  if (h) { s->over[c] = NULL; s->over_n[c] = 0; }
  else if (__atomic_load_n(&w_spare[c].first, __ATOMIC_RELAXED)) {
    w_mu_lock(&w_spare[c].mu);
    if ((h = w_spare[c].first)) __atomic_store_n(&w_spare[c].first, h->prev, __ATOMIC_RELAXED);
    pthread_mutex_unlock(&w_spare[c].mu);
    n = W_SPARE_BATCH;
    if (h) __atomic_fetch_sub(&w_spare_n, (int64_t)c * W_SPARE_BATCH, __ATOMIC_RELAXED);
  }
  if (!h) return (WHdr *)malloc(c * 16 + W_BLOCK_MORE);
  s->pool[c] = h->next; s->pool_n += (n - 1) * (int64_t)c;
  return h;
}
/* A block of `size` bytes that is too large for the pool, or NULL. */
static inline int w_mid_list(size_t size) { return 54 - __builtin_clzll((unsigned long long)size); }   /* 512 is in the first */
static WHdr *w_mid_take(WStacks *s, size_t size, int32_t *class) {
#if W_MID_ON
  if (size <= W_MID_BYTES) {
    /* one that fits, of the same power of two or the next */
    size = (size + 15) & ~(size_t)15;
    int i = w_mid_list(size);
    int32_t want = W_MID + (int32_t)(size / 16);
    for (int k = i; k < W_MID_LISTS && k <= i + 1; k++)
      for (WHdr **at = &s->mid[k], *h; (h = *at); at = &h->next)
        if (h->size_class >= want && (h->size_class - W_MID) * 4 <= (want - W_MID) * 5) { *at = h->next; s->mid_n[k]--; *class = h->size_class; return h; }
    *class = want;
  }
#endif
  (void)s; (void)class;
  return (WHdr *)malloc(size);
}
static inline void w_mid_put(WStacks *s, WHdr *h) {
  int k = w_mid_list((size_t)(h->size_class - W_MID) * 16);
  if (s->mid_n[k] >= W_MID_KEEP) { free(h); return; }
  h->next = s->mid[k]; s->mid[k] = h; s->mid_n[k]++;
}
/* Never inlined, like everything that reads the thread's variables. */
W_TLS_FN void *w_alloc_k(size_t n, int kind) {
  if (n > SIZE_MAX - sizeof(WHdr)) w_oom();
  size_t size = sizeof(WHdr) + (n ? n : 1), c = w_pool_class(size);
  WStacks *s = w_stk_get();
  WHdr *h;
  int32_t class = (int32_t)c;
#if W_ARENA_ON
  size_t steps = (size + 15) / 16;   /* an arena's blocks are of whole steps */
#endif
#ifdef W_INSPECT
  int32_t noted = W_HP_DUE(s, size) ? w_hp_take(s, size) : 0;
  if (noted) {
    h = (WHdr *)malloc(size);
    if (!h) w_oom();
    class = noted;
  } else
#endif
#if W_ARENA_ON
  if (c && s->arena && steps <= W_POOL_CLASSES) { h = w_arena_block(s->arena, steps); class = -(int32_t)steps; }
  else
#endif
  if (c && (h = s->pool[c])) { s->pool[c] = h->next; s->pool_n -= (int64_t)c; }
  else {
    h = c ? w_spare_take(s, c) : w_mid_take(s, size, &class);
    if (!h) w_oom();
  }
  h->prev = h->next = NULL; h->kind = kind; h->size_class = class; h->kids = NULL;
  W_COUNT(s->live, 1);
  W_COUNT(s->allocs, 1);
  if (kind != WK_BUF && !w_in_handler()) {
    WWorker *w = s->self;
    if (w && w->current && w->current->catch_top) w_hdr_link(&w->current->catch_top->objs, h);
  }
  return h + 1;
}
/* rc is -1 and the reference is the caller's: owned from here on, and on the
   list of what the innermost boundary frees, as a copy would be. Acquire:
   after what the others did with it before they let go. */
W_TLS_FN bool w_rc_mine(int64_t *rc) {
  if (__atomic_load_n(rc, __ATOMIC_ACQUIRE) != -1) return false;
  __atomic_store_n(rc, 1, __ATOMIC_RELAXED);
  WHdr *h = (WHdr *)rc - 1;
  WWorker *w = w_stk_get()->self;
  if (!h->prev && w && w->current && w->current->catch_top) w_hdr_link(&w->current->catch_top->objs, h);
  return true;
}
/* a buffer owned by an object (list data, map tables): never on a list */
W_RT void *w_alloc(size_t n) { return w_alloc_k(n, WK_BUF); }
/* The texts of one long list (Str_split and the like), cut one after another
   from blocks of W_SLAB_BYTES: a text's size_class is W_SLAB more than how
   many steps of 8 bytes into its block it is. Any thread may drop one, and
   the last to go frees the block, so a text kept from a long list keeps at
   most W_SLAB_BYTES. While a block is being cut from, `live` is W_SLAB_OPEN
   more than what it holds. */
#define W_SLAB_BYTES 4096
#define W_SLAB_ITEM 512     /* a longer text has a block of its own */
#define W_SLAB_AFTER 64     /* and so have a list's first ones */
#define W_SLAB (1 << 20)
#define W_SLAB_OPEN ((int64_t)1 << 32)
typedef struct { int64_t live; int32_t noted, pad; } WSlab;   /* noted: its size_class, had it one (W_SAMPLED), or 0 (limen_inspect.h) */
typedef struct { WStacks *s; WHdr *objs; WSlab *slab; char *p; int64_t n; } WSlabs;
static inline void w_slab_less(WSlab *b, int64_t n) {
  if (__atomic_sub_fetch(&b->live, n, __ATOMIC_ACQ_REL) != 0) return;
#ifdef W_INSPECT
  if (b->noted) w_hp_gone(b->noted);
#endif
  free(b);
}
static inline void w_free_block(WStacks *s, WHdr *h) {
  w_hdr_unlink(h);
  W_COUNT(s->live, -1);
  int32_t c = h->size_class;
  if (__builtin_expect(c >= W_SLAB, 0)) {
#ifdef W_INSPECT
    if (c >= W_SAMPLED) { w_hp_gone(c); free(h); return; }
#endif
    w_slab_less((WSlab *)(void *)((char *)h - (size_t)(c - W_SLAB) * 8), 1);
    return;
  }
#if W_ARENA_ON
  if (c < 0) { w_arena_free(s, h); return; }
#endif
#if W_MID_ON
  if (c >= W_MID) { w_mid_put(s, h); return; }
#endif
  if (c && (s->pool_n < W_POOL_KEEP / 16 || !s->pool[c])) { h->next = s->pool[c]; s->pool[c] = h; s->pool_n += c; }
  else if (c) w_spare_put(s, h, c);
  else free(h);
}
static inline void w_free_buf(WStacks *s, void *p) { if (p) w_free_block(s, (WHdr *)p - 1); }
/* The count of an object with r references that is to be shared. One that
   lives until the program ends is not counted among what it leaves behind. */
W_TLS_FN int64_t w_share_count(int64_t *rc, int64_t r) {
  WStacks *s = w_stk_get();
  if (__builtin_expect(!s->forever, 1)) return -r;
  WHdr *h = (WHdr *)rc - 1;
  int64_t n = 1;
  if (h->kind == WK_LIST) n += ((WListAny *)rc)->data != NULL;
  else if (h->kind == WK_MAP) {
    WMapAny *m = (WMapAny *)rc;
    n += m->idx ? 4 + (m->txt != NULL) : m->keys != NULL;
  }
  W_COUNT(s->live, -n);
  return 0;
}
W_TLS_FN void w_forever(int64_t on) { w_stk_get()->forever = on != 0; }
W_TLS_FN void w_count_task(int start) { WStacks *s = w_stk_get(); if (start) W_COUNT(s->started, 1); else W_COUNT(s->finished, 1); }
/* released: the exit frees what fibers used once it sees none alive */
W_TLS_FN void w_count_fiber(int n) { WStacks *s = w_stk_get(); __atomic_store_n(&s->fibers, s->fibers + n, __ATOMIC_RELEASE); }
W_TLS_FN void w_count_live(int n) { WStacks *s = w_stk_get(); W_COUNT(s->live, n); }   /* an object freed elsewhere (TLS clients) */
W_TLS_FN void w_free(void *p) { if (p) w_free_block(w_stk_get(), (WHdr *)p - 1); }
W_TLS_FN void w_release(void *o) {
  WStacks *s = w_stk_get();
  WHdr *h = (WHdr *)o - 1;
  w_hdr_unlink(h);
  if (s->rel_busy) { h->next = s->rel_queue; s->rel_queue = h; return; }
  s->rel_busy = 1;
  do {
    h->next = NULL;
    void *p = h + 1;
    if (h->kids) h->kids(p);
    if (h->kind == WK_LIST) w_free_buf(s, ((WListAny *)p)->data);
    else if (h->kind == WK_MAP) {
      WMapAny *m = (WMapAny *)p;
      w_free_buf(s, m->keys);
      if (m->idx) { w_free_buf(s, m->vals); w_free_buf(s, m->live); w_free_buf(s, m->idx); w_free_buf(s, m->txt); }
    }
    w_free_block(s, h);
    if ((h = s->rel_queue)) s->rel_queue = h->next;
  } while (h);
  s->rel_busy = 0;
}
#define w_sh_st (w_stk_get()->sh)
#define w_sh_cap (w_stk_get()->sh_cap)
#define w_eq_st (w_stk_get()->eq)
#define w_eq_cap (w_stk_get()->eq_cap)
#define w_show_st (w_stk_get()->show)
#define w_show_cap (w_stk_get()->show_cap)
#define w_show_tmp (w_stk_get()->show_tmp)
#define w_show_tmp_cap (w_stk_get()->show_tmp_cap)
#define w_text (w_stk_get()->text)
#define w_text_cap (w_stk_get()->text_cap)
#define w_cmp_st (w_stk_get()->cmp)
#define w_cmp_cap (w_stk_get()->cmp_cap)
#define w_hash_st (w_stk_get()->hash)
#define w_hash_cap (w_stk_get()->hash_cap)
static void *w_stack_grow(void *p, int64_t *cap, int64_t need, size_t size) {
  if (need <= *cap) return p;
  int64_t c = *cap ? *cap : 64;
  while (c < need) { if (c > INT64_MAX / 2) w_oom(); c *= 2; }
  *cap = c;
  return w_realloc(p, w_bytes(c, size));
}
#define W_STACK_KEEP 4096
__thread WShTls w_sh_tls;
W_TLS_FN WShTls *w_sh_here(void) { return &w_sh_tls; }
static __thread int64_t w_sh_n;
W_TLS_FN void w_share_push(void *o, void (*kids)(void *)) {
  w_sh_st = (WShareItem *)w_stack_grow(w_sh_st, &w_sh_cap, w_sh_n + 1, sizeof(WShareItem));
  w_sh_st[w_sh_n++] = (WShareItem){ kids, o };
}
W_TLS_FN void w_share_outer(void *o, void (*kids)(void *)) {
  w_sh_busy = 1; w_sh_depth = 0;
  kids(o);
  while (w_sh_n > 0) { WShareItem it = w_sh_st[--w_sh_n]; it.kids(it.o); }
  if (w_sh_cap > W_STACK_KEEP) { free(w_sh_st); w_sh_st = NULL; w_sh_cap = 0; }
  w_sh_busy = 0;
}
__thread WEqTls w_eq_tls;
W_TLS_FN WEqTls *w_eq_here(void) { return &w_eq_tls; }
W_TLS_FN void w_eq_push(WEqFn f, void *a, void *b, int64_t i) {
  w_eq_st = (WEqItem *)w_stack_grow(w_eq_st, &w_eq_cap, w_eq_n + 1, sizeof(WEqItem));
  w_eq_st[w_eq_n++] = (WEqItem){ f, a, b, i };
}
/* f, then reverse what it left on the stack, so the first is compared first */
static bool w_eq_step(WEqFn f, void *a, void *b, int64_t i) {
  int64_t mark = w_eq_n;
  bool ok = f(a, b, i);
  for (int64_t lo = mark, hi = w_eq_n - 1; lo < hi; lo++, hi--) { WEqItem t = w_eq_st[lo]; w_eq_st[lo] = w_eq_st[hi]; w_eq_st[hi] = t; }
  return ok;
}
W_TLS_FN bool w_eq_outer(WEqFn f, void *a, void *b, int64_t i) {
  int depth = w_eq_depth;
  int64_t base = w_eq_n;
  w_eq_busy = 1; w_eq_depth = 0;
  bool ok = w_eq_step(f, a, b, i);
  while (ok && w_eq_n > base) { WEqItem it = w_eq_st[--w_eq_n]; ok = w_eq_step(it.f, it.a, it.b, it.i); }
  w_eq_n = base;
  if (base == 0 && w_eq_cap > W_STACK_KEEP) { free(w_eq_st); w_eq_st = NULL; w_eq_cap = 0; }
  w_eq_busy = 0; w_eq_depth = depth;
  return ok;
}
__thread WShowTls w_show_tls;
W_TLS_FN WShowTls *w_show_here(void) { return &w_show_tls; }
static __thread int64_t w_text_n;
W_TLS_FN void w_show_push(WBuf *b, WShowFn f, void *v, int64_t i) {
  w_show_st = (WShowItem *)w_stack_grow(w_show_st, &w_show_cap, w_show_n + 1, sizeof(WShowItem));
  w_show_st[w_show_n++] = (WShowItem){ f, v, i, b->len };
}
/* f, then cut the text written after the first object it left on the stack
   into pieces, one after each such object, and order the stack so that
   popping it writes each object and then its piece */
static void w_show_step(WBuf *b, WShowFn f, void *v, int64_t i) {
  int64_t mark = w_show_n;
  f(b, v, i);
  int64_t k = w_show_n - mark;
  if (k == 0) return;
  w_show_tmp = (WShowItem *)w_stack_grow(w_show_tmp, &w_show_tmp_cap, k, sizeof(WShowItem));
  memcpy(w_show_tmp, w_show_st + mark, (size_t)k * sizeof(WShowItem));
  w_show_st = (WShowItem *)w_stack_grow(w_show_st, &w_show_cap, mark + 2 * k, sizeof(WShowItem));
  w_show_n = mark;
  int64_t end = b->len;
  for (int64_t j = k - 1; j >= 0; j--) {
    int64_t p = w_show_tmp[j].pos, len = end - p;
    if (len > 0) {
      w_text = (char *)w_stack_grow(w_text, &w_text_cap, w_text_n + len, 1);
      memcpy(w_text + w_text_n, b->p + p, (size_t)len);
      w_text_n += len;
      w_show_st[w_show_n++] = (WShowItem){ NULL, NULL, len, 0 };
    }
    w_show_st[w_show_n++] = w_show_tmp[j];
    end = p;
  }
  b->len = w_show_tmp[0].pos;
  if (w_show_tmp_cap > W_STACK_KEEP) { free(w_show_tmp); w_show_tmp = NULL; w_show_tmp_cap = 0; }
}
W_TLS_FN void w_show_outer(WBuf *b, WShowFn f, void *v, int64_t i) {
  WBuf *buf = w_show_buf;
  int depth = w_show_depth;
  int64_t base = w_show_n;
  w_show_buf = b; w_show_depth = 0;
  w_show_step(b, f, v, i);
  while (w_show_n > base) {
    WShowItem it = w_show_st[--w_show_n];
    if (it.f) w_show_step(b, it.f, it.v, it.i);
    else { w_text_n -= it.i; buf_putn(b, w_text + w_text_n, it.i); }
  }
  if (base == 0) {
    if (w_show_cap > W_STACK_KEEP) { free(w_show_st); w_show_st = NULL; w_show_cap = 0; }
    if (w_text_cap > 16 * W_STACK_KEEP) { free(w_text); w_text = NULL; w_text_cap = 0; }
  }
  w_show_buf = buf; w_show_depth = depth;
}
__thread WCmpTls w_cmp_tls;
W_TLS_FN WCmpTls *w_cmp_here(void) { return &w_cmp_tls; }
W_TLS_FN void w_cmp_push(WCmpFn f, void *a, void *b, int64_t i) {
  w_cmp_st = (WCmpItem *)w_stack_grow(w_cmp_st, &w_cmp_cap, w_cmp_n + 1, sizeof(WCmpItem));
  w_cmp_st[w_cmp_n++] = (WCmpItem){ f, a, b, i };
}
/* as w_eq_step; f answers only if it left nothing on the stack */
static int w_cmp_step(WCmpItem it) {
  if (!it.f) return (int)it.i;
  int64_t mark = w_cmp_n;
  w_cmp_base = mark;
  int r = it.f(it.a, it.b, it.i);
  for (int64_t lo = mark, hi = w_cmp_n - 1; lo < hi; lo++, hi--) { WCmpItem t = w_cmp_st[lo]; w_cmp_st[lo] = w_cmp_st[hi]; w_cmp_st[hi] = t; }
  return r;
}
W_TLS_FN int w_cmp_outer(WCmpFn f, void *a, void *b, int64_t i) {
  int depth = w_cmp_depth, busy = w_cmp_busy;
  int64_t base = w_cmp_n, sbase = w_cmp_base;
  w_cmp_busy = 1; w_cmp_depth = 0;
  int r = w_cmp_step((WCmpItem){ f, a, b, i });
  while (r == 0 && w_cmp_n > base) r = w_cmp_step(w_cmp_st[--w_cmp_n]);
  w_cmp_n = base; w_cmp_base = sbase;
  if (base == 0 && w_cmp_cap > W_STACK_KEEP) { free(w_cmp_st); w_cmp_st = NULL; w_cmp_cap = 0; }
  w_cmp_busy = busy; w_cmp_depth = depth;
  return r;
}
__thread WHashTls w_hash_tls;
W_TLS_FN WHashTls *w_hash_here(void) { return &w_hash_tls; }
static __thread int64_t w_hash_n;
W_TLS_FN void w_hash_push(WHashFn f, void *o) {
  w_hash_st = (WHashItem *)w_stack_grow(w_hash_st, &w_hash_cap, w_hash_n + 1, sizeof(WHashItem));
  w_hash_st[w_hash_n++] = (WHashItem){ f, o, 0, W_HASH_SEED, 0 };
  w_hash_susp = 1;
}
W_TLS_FN void w_hash_wait(WHashFn f, void *o, int64_t i, uint64_t h) {
  w_hash_st = (WHashItem *)w_stack_grow(w_hash_st, &w_hash_cap, w_hash_n + 1, sizeof(WHashItem));
  w_hash_st[w_hash_n++] = (WHashItem){ f, o, i, h, 1 };
}
/* f from part i; if a part went on the stack, the part is pushed first and
   then each waiting call, innermost first, so reverse them: the part runs
   next, and each waiting call resumes after the one it waits for */
static uint64_t w_hash_step(WHashFn f, void *o, int64_t i, uint64_t h) {
  int64_t mark = w_hash_n;
  w_hash_susp = 0;
  uint64_t r = f(o, i, h);
  if (!w_hash_susp) return r;
  w_hash_susp = 0;
  for (int64_t lo = mark, hi = w_hash_n - 1; lo < hi; lo++, hi--) { WHashItem t = w_hash_st[lo]; w_hash_st[lo] = w_hash_st[hi]; w_hash_st[hi] = t; }
  return 0;
}
W_TLS_FN uint64_t w_hash_outer(WHashFn f, void *o) {
  int depth = w_hash_depth, busy = w_hash_busy, susp = w_hash_susp;
  int64_t base = w_hash_n;
  w_hash_busy = 1; w_hash_depth = 0;
  uint64_t h = w_hash_step(f, o, 0, W_HASH_SEED);
  while (w_hash_n > base) {
    WHashItem it = w_hash_st[--w_hash_n];
    if (it.wait) { it.h = w_hash_mix(it.h, h); it.i++; }
    h = w_hash_step(it.f, it.o, it.i, it.h);
  }
  if (base == 0 && w_hash_cap > W_STACK_KEEP) { free(w_hash_st); w_hash_st = NULL; w_hash_cap = 0; }
  w_hash_busy = busy; w_hash_depth = depth; w_hash_susp = susp;
  return h;
}
#undef w_sh_st
#undef w_sh_cap
#undef w_eq_st
#undef w_eq_cap
#undef w_show_st
#undef w_show_cap
#undef w_show_tmp
#undef w_show_tmp_cap
#undef w_text
#undef w_text_cap
#undef w_cmp_st
#undef w_cmp_cap
#undef w_hash_st
#undef w_hash_cap
/* Start a boundary's list; its parent is the current innermost boundary. */
W_RT void w_catch_init(WCatch *c) {
  c->msg = NULL; c->where = NULL; c->unwinding = 0; c->cancel = 0; c->to = NULL;
  c->objs.prev = c->objs.next = &c->objs;
  WCatch **slot = w_catch_slot();
  c->prev = slot ? *slot : NULL;
#ifdef W_CL_CHAIN
  c->cl = w_cl_top;
#endif
}
/* Normal exit: what the boundary allocated and still lives now belongs to
   the enclosing boundary, or to nobody. */
W_RT void w_catch_end(WCatch *c) {
  if (c->objs.next == &c->objs) return;
  if (c->prev) {
    WHdr *first = c->objs.next, *last = c->objs.prev, *p = &c->prev->objs;
    last->next = p->next; p->next->prev = last; p->next = first; first->prev = p;
  } else {
    WHdr *h = c->objs.next;
    while (h != &c->objs) { WHdr *n = h->next; h->prev = h->next = NULL; h = n; }
  }
  c->objs.prev = c->objs.next = &c->objs;
}

/* realloc for a buffer from w_alloc */
W_RT void *w_brealloc(void *p, size_t n) {
  WHdr *h = (WHdr *)p - 1;
  if (n > SIZE_MAX - sizeof(WHdr)) w_oom();
  size_t size = sizeof(WHdr) + (n ? n : 1), had;
  int32_t c = h->size_class;
#ifdef W_INSPECT
  if (c >= W_SAMPLED) {
    if (size <= w_hp_size(c)) return p;
    h = (WHdr *)realloc(h, size);
    if (!h) w_oom();
    w_hp_grown(c, size);
    return h + 1;
  }
#endif
  had = c < 0 ? (size_t)-c * 16 : c >= W_MID ? (size_t)(c - W_MID) * 16 : c ? (size_t)c * 16 + W_BLOCK_MORE : 0;
  if (size <= had) return p;
  /* a block grown into a kept one is a copy, one beyond those malloc's work */
  if (had && (c < 0 || w_pool_class(size) || (W_MID_ON && size <= W_MID_BYTES))) {
    void *q = w_alloc(n);
    memcpy(q, p, had - sizeof(WHdr));
    w_free(p);
    return q;
  }
  h = (WHdr *)realloc(h, size);
  if (!h) w_oom();
  h->size_class = 0;
  return h + 1;
}
W_RT void *w_raw(size_t n) {
  void *p = malloc(n ? n : 1);
  if (!p) { fputs("panic: out of memory\n", stderr); exit(1); }
  return p;
}
__attribute__((noreturn)) W_RT void w_oom(void) { fputs("panic: out of memory\n", stderr); exit(1); }
/* count * size with overflow check */
W_RT size_t w_bytes(int64_t count, size_t size) {
  if (count < 0 || (size && (uint64_t)count > SIZE_MAX / size)) w_oom();
  return (size_t)count * size;
}
W_RT void *w_realloc(void *p, size_t n) {
  void *q = realloc(p, n ? n : 1);
  if (!q) w_oom();
  return q;
}
W_RT char *w_strdup(const char *c) { char *p = strdup(c); if (!p) w_oom(); return p; }
W_RT char *w_strndup(const char *c, size_t n) { char *p = strndup(c, n); if (!p) w_oom(); return p; }
W_RT void w_leakcheck(void) {
  w_kept_release();
  int check = getenv("LIMEN_LEAKCHECK") != NULL;
#ifndef LIMEN_ONE
  w_stop_release();
  if (check) w_bl_settle();
#endif
  if (check) fprintf(stderr, "limen-leakcheck: %lld live\n", (long long)w_live());
}
/* `limen test --coverage`: the test binary marks where each statement it
   runs starts (selfhost/cgen.lmn), as hit[i] for the place at[2i] (a file in files)
   and at[2i+1] (an offset in it), and says which ran on stderr at exit,
   one `limen-coverage: OFFSET FILE` line each. A panic exits too. */
static const char *const *w_cov_files;
static const int32_t *w_cov_at;
static unsigned char *w_cov_hit;
static int32_t w_cov_n;
static void w_cov_report(void) {
  fflush(stdout);
  for (int32_t i = 0; i < w_cov_n; i++)
    if (__atomic_load_n(&w_cov_hit[i], __ATOMIC_RELAXED))
      fprintf(stderr, "limen-coverage: %d %s\n", (int)w_cov_at[2 * i + 1], w_cov_files[w_cov_at[2 * i]]);
}
W_RT void w_cov_start(const char *const *files, const int32_t *at, unsigned char *hit, int32_t n) {
  w_cov_files = files; w_cov_at = at; w_cov_hit = hit; w_cov_n = n;
  atexit(w_cov_report);
}
/* What limen_orders.h is told while it runs a test in every order. */
#ifndef LIMEN_ONE
static bool w_ord_on;
#define W_ORD(call) do { if (__builtin_expect(w_ord_on, 0)) { call; } } while (0)
enum { W_ON_LISTEN, W_ON_FIND, W_ON_CONNECT, W_ON_READ, W_ON_WRITE, W_ON_SHUT, W_ON_LEFT, W_ON_LEFT_FULL };
__attribute__((noreturn)) static void w_ord_fatal(const char *msg, const char *where);
static void w_ord_ready(WFiber *f);
static WFiber *w_ord_next(void);
static void w_ord_resumed(void);
static void w_ord_point(WFiber *f, bool aside);
static void w_ord_timer(WTimer *t);
static void w_ord_untimer(WTimer *t);
static void w_ord_claim(WSel *tok, int won);
static uint64_t w_ord_wait(void);
static uint64_t w_ord_rand(void);
static bool w_ord_text(const char *s, size_t n);
static void w_ord_made(const void *p);
static void w_ord_group(WGroup *g, bool until);
static void w_ord_stop(WGroup *g);
static void w_ord_spawn(WTask *t);
static void w_ord_started(WTask *t, WFiber *f);
static void w_ord_end(WGroup *g);
static void w_ord_join_point(WGroup *g, bool waited);
static void w_ord_chan(WChan *c, bool send, bool looks);
static void w_ord_left(WChan *c, bool send);
static void w_ord_cell(WChan *c, int64_t at, WFiber *from);
static void w_ord_from(WFiber *f);
static void w_ord_closed(WChan *c, bool closes);
static uint64_t w_ord_new_id(void);
#else
#define W_ORD(call) do { } while (0)
#endif
static inline int w_tok_claim(WSel *tok, int idx) {
  int zero = 0;
  int won = __atomic_compare_exchange_n(&tok->done, &zero, 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
  W_ORD(w_ord_claim(tok, won));
  if (!won) return 0;
  __atomic_store_n(&tok->fired, idx, __ATOMIC_RELEASE);
  return 1;
}
/* Errors no boundary can handle: report and exit, after the output tasks
   still hold. */
__attribute__((noreturn)) W_RT void w_fatal_c(const char *msg, const char *where) {
#ifdef LIMEN_BOARD
  if (w_in_handler()) w_handler_panic(msg, where);
#endif
  W_ORD(w_ord_fatal(msg, where));
  w_out_release_all();
  fflush(stdout);
  fprintf(stderr, "panic: %s\n  --> %s\n", msg, where);
  exit(1);
}
/* Unwinding runs every frame's cleanups. The boundary's frame has a guard
   variable declared after its other locals, so its cleanup runs first
   there and jumps back into the boundary before that frame's own locals
   are touched. The stop function only catches a failed unwind. */
W_RT _Unwind_Reason_Code w_unwind_stop(int version, _Unwind_Action actions, _Unwind_Exception_Class cls,
                                         struct _Unwind_Exception *exc, struct _Unwind_Context *ctx, void *param) {
  (void)version; (void)cls; (void)exc; (void)ctx;
  if (actions & _UA_END_OF_STACK) _longjmp(((WCatch *)param)->jb, 1);
  return _URC_NO_REASON;
}
W_RT void w_catch_land(WCatch **g) { if ((*g)->unwinding) _longjmp((*g)->jb, 1); }
/* Unwind to the innermost boundary, running the cleanups of every frame on
   the way, so owned locals are dropped; fall back to a plain jump if
   unwinding fails. */
__attribute__((noreturn)) W_RT void w_unwind_to(WCatch **slot, WCatch *c) {
  *slot = c->prev;
  c->unwinding = 1;
  memset(&c->uexc, 0, sizeof c->uexc);
  c->uexc.exception_class = 0x56454c4150414e43ULL; /* "LIMENPANC" */
#ifndef LIMEN_WASM
  _Unwind_ForcedUnwind(&c->uexc, w_unwind_stop, c);
#else   /* no unwinder in WebAssembly: the plain jump, after what a cleanup must do */
  w_wasm_abandon(c);
#endif
  _longjmp(c->jb, 1);
}
__attribute__((noreturn)) W_RT void w_panic_c(const char *msg, const char *where) {
#ifdef LIMEN_BOARD
  if (w_in_handler()) w_handler_panic(msg, where);
#endif
  WCatch **slot = w_catch_slot();
  if (slot && *slot) {
    WCatch *c = *slot;
    w_mark_stops(0);
    c->msg = w_strdup(msg);
    c->where = w_strdup(where);
    w_unwind_to(slot, c);
  }
  w_fatal_c(msg, where);
}
/* A cancelled task stops at a wait: unwind like a panic. A `catch` on the
   way frees what it owns and passes the cancellation on (see Catch in
   selfhost/cgen.lmn), so only the task's own boundary ends it. Tasks always have a
   boundary, and only tasks are cancelled. */
__attribute__((noreturn)) W_RT void w_cancel_unwind(void) {
  WCatch **slot = w_catch_slot();
  w_update_waits();
  if (!slot || !*slot) w_fatal_c("internal: cancelled outside a task", "?");
  w_mark_unwinding();
  (*slot)->cancel = 1;
  w_unwind_to(slot, *slot);
}
/* `stop`, in an arm of a `handle`: its value is in `cell`, and the code
   that asked unwinds, as for a cancellation, to the handle's boundary. */
__attribute__((noreturn)) W_RT void w_stop_unwind(void *cell) {
  WCatch **slot = w_catch_slot();
  if (!slot || !*slot) w_fatal_c("internal: stop outside a handle", "?");
  w_mark_stops(1);
  (*slot)->cancel = 2;
  (*slot)->to = cell;
  w_unwind_to(slot, *slot);
}
/* On from a boundary that is not its own: a cancellation, or a `stop`. */
__attribute__((noreturn)) W_RT void w_pass_on(int cancel, void *to) {
  if (cancel == 2) w_stop_unwind(to);
  w_cancel_unwind();
}
/* What landed on a handle's boundary c, which is released: true for a `stop`
   with its cell. A panic goes on from here. */
W_RT bool w_stopped(WCatch *c, void *cell) {
  if (c->cancel) {
    bool mine = c->cancel == 2 && c->to == cell;
    if (mine) w_mark_stops(0);
    return mine;
  }
  char m[1024], w[512];
  snprintf(m, sizeof m, "%s", c->msg); snprintf(w, sizeof w, "%s", c->where);
  free(c->msg); free(c->where);
  w_panic_c(m, w);
}
/* Where the panic that `catch` stopped last on this thread happened, for
   std's supervisor (limen_panic_where), which asks right after its catch:
   a task changes threads only where it waits. Takes `where`. */
static __thread char *w_last_where;
W_TLS_FN void w_caught_at(char *where) { free(w_last_where); w_last_where = where; }
W_TLS_FN WStr *w_panic_where(void) { w_from_outside(); return Str_from(w_last_where ? w_last_where : "", w_last_where ? (int64_t)strlen(w_last_where) : 0); }
__attribute__((noreturn)) W_RT void w_unreachable(void) { w_panic_c("internal: unreachable", "?"); }

/* len bytes, with room for cap (at least len) */
static WStr *Str_new_cap(int64_t len, int64_t cap) {
  if (len < 0 || cap < len || (uint64_t)cap > SIZE_MAX - sizeof(WStr) - 1) w_oom();
  WStr *s = (WStr *)w_alloc_k(sizeof(WStr) + (size_t)cap + 1, WK_PLAIN);
  s->rc = 1; s->len = len; s->cap = cap; s->data = (char *)(s + 1); s->data[len] = 0;
  return s;
}
W_RT WStr *Str_new(int64_t len) { return Str_new_cap(len, len); }
W_RT WStr *Str_from(const char *p, int64_t len) { WStr *s = Str_new(len); memcpy(s->data, p, (size_t)len); return s; }
W_RT int Str_cmp(WStr *a, WStr *b) { return lc_bytes_cmp(a->data, (size_t)a->len, b->data, (size_t)b->len); }
W_RT WStr *Str_concat(WStr *a, WStr *b) {
  WStr *s = Str_new(a->len + b->len);
  memcpy(s->data, a->data, (size_t)a->len); memcpy(s->data + a->len, b->data, (size_t)b->len);
  return s;
}
W_RT WStr *Str_append(WStr *a, WStr *b) {
  if (b->len > INT64_MAX - a->len) w_oom();
  int64_t need = a->len + b->len;
  if (!w_rc_unique(&a->rc) || a->cap < need) {
    /* A short text gets no spare room, since most are never added to again;
       from W_STR_GROW bytes on, half as much again, so that a text built in
       a loop is copied a number of times that does not grow with its length. */
    enum { W_STR_GROW = 64 };
    int64_t cap = need;
    if (a->len > 0 && need >= W_STR_GROW && need <= INT64_MAX / 2) cap += need / 2;
    WStr *s = Str_new_cap(a->len, cap);
    memcpy(s->data, a->data, (size_t)a->len);
    Str_drop(a);
    a = s;
  }
  memcpy(a->data + a->len, b->data, (size_t)b->len);
  a->len = need;
  a->data[need] = 0;
  return a;
}
/* An interpolation builds its text in a WBuf and copies it out (buf_take):
   the block is kept for the thread's next buf_init, so a loop that prints
   or builds strings does not allocate twice for each. */
#define W_BUF_SPARE_MAX 4096
W_TLS_FN void buf_init(WBuf *b) {
  WStacks *k = w_stk_get();
  b->len = 0;
  if (k->buf_spare) { b->p = k->buf_spare; b->cap = k->buf_spare_cap; k->buf_spare = NULL; return; }
  b->cap = 64; b->p = (char *)w_raw(64);
}
W_RT void buf_putn(WBuf *b, const char *s, int64_t n) {
  if (n < 0 || b->len > INT64_MAX - n) w_oom();
  if (b->len + n > b->cap) { while (b->len + n > b->cap) { if (b->cap > INT64_MAX / 2) w_oom(); b->cap *= 2; } b->p = (char *)w_realloc(b->p, (size_t)b->cap); }
  memcpy(b->p + b->len, s, (size_t)n); b->len += n;
}
W_RT void buf_puts(WBuf *b, const char *s) { buf_putn(b, s, (int64_t)strlen(s)); }
W_TLS_FN WStr *buf_take(WBuf *b) {
  WStr *s = Str_from(b->p, b->len);
  WStacks *k = w_stk_get();
  if (!k->buf_spare && b->cap <= W_BUF_SPARE_MAX) { k->buf_spare = b->p; k->buf_spare_cap = b->cap; }
  else free(b->p);
  return s;
}

/* A Float as Float.to_str prints it (lc_fmt_float). */
W_RT void fmt_float(char *out, size_t n, double x) { lc_fmt_float(out, n, x); }

/* A Str as it prints inside a container (lc_escape), through a stack
   buffer, or one from w_raw for a longer string. */
W_RT void buf_escaped(WBuf *b, WStr *s) {
  char small[512];
  size_t k = lc_escaped_len(s->data, (size_t)s->len);
  char *t = k <= sizeof small ? small : (char *)w_raw(k);
  lc_escape(s->data, (size_t)s->len, t);
  buf_putn(b, t, (int64_t)k);
  if (t != small) free(t);
}

/* Float's total order (lc_float_cmp), used by sort. */
W_RT int Float_cmp(double a, double b) { return lc_float_cmp(a, b); }
W_RT int Float32_cmp(float a, float b) { return lc_float_cmp((double)a, (double)b); }

/* x in decimal, ending just before end; returns where it starts */
static char *w_utoa(char *end, uint64_t x) {
  static const char d2[] = "00010203040506070809101112131415161718192021222324252627282930313233343536373839"
                           "40414243444546474849505152535455565758596061626364656667686970717273747576777879"
                           "8081828384858687888990919293949596979899";
  while (x >= 100) { unsigned r = (unsigned)(x % 100); x /= 100; end -= 2; end[0] = d2[2 * r]; end[1] = d2[2 * r + 1]; }
  if (x >= 10) { end -= 2; end[0] = d2[2 * x]; end[1] = d2[2 * x + 1]; }
  else *--end = (char)('0' + x);
  return end;
}
W_RT void Int_show(WBuf *b, int64_t x, bool top) {
  (void)top;
  char t[24], *e = t + sizeof t;
  char *p = w_utoa(e, x < 0 ? 0 - (uint64_t)x : (uint64_t)x);
  if (x < 0) *--p = '-';
  buf_putn(b, p, (int64_t)(e - p));
}
W_RT void UInt_show(WBuf *b, uint64_t x, bool top) {
  (void)top;
  char t[24], *e = t + sizeof t;
  char *p = w_utoa(e, x);
  buf_putn(b, p, (int64_t)(e - p));
}
/* Most floats a program writes are whole, or end in a half or a quarter:
   those are exact in so few digits, and need no search for the fewest. */
W_RT void Float_show(WBuf *b, double x, bool top) {
  (void)top;
  if (x > -1e9 && x < 1e9 && (x != 0 || !signbit(x))) {
    int64_t q = (int64_t)(x * 4);
    if ((double)q == x * 4) {
      uint64_t m = q < 0 ? 0 - (uint64_t)q : (uint64_t)q;
      static const char part[4][3] = { "0", "25", "5", "75" };
      char t[24], *e = t + sizeof t, *p = e;
      if (m & 1) *--p = part[m & 3][1];
      *--p = part[m & 3][0];
      *--p = '.';
      p = w_utoa(p, m >> 2);
      if (q < 0) *--p = '-';
      buf_putn(b, p, (int64_t)(e - p));
      return;
    }
  }
  char t[LC_FLOAT_MAX]; fmt_float(t, sizeof t, x); buf_puts(b, t);
}
W_RT void Float32_show(WBuf *b, float x, bool top) { (void)top; char t[LC_FLOAT_MAX]; lc_fmt_float32(t, sizeof t, x); buf_puts(b, t); }
W_RT void Bool_show(WBuf *b, bool x, bool top) { (void)top; buf_puts(b, x ? "true" : "false"); }
W_RT void Unit_show(WBuf *b, W_Unit x, bool top) { (void)x; (void)top; buf_puts(b, "()"); }
W_RT void Str_show(WBuf *b, WStr *s, bool top) { if (top) buf_putn(b, s->data, s->len); else buf_escaped(b, s); }

__attribute__((noreturn)) W_RT void w_panic_truncate(int64_t n, int64_t len, const char *where) {
  char m[LC_MSG_MAX];
  lc_msg_list_truncate(m, sizeof m, n, len);
  w_panic_c(m, where);
}
__attribute__((noreturn)) W_RT void w_panic_index(int64_t i, int64_t len, const char *where) {
  char m[LC_MSG_MAX];
  lc_msg_list_index(m, sizeof m, i, len);
  w_panic_c(m, where);
}
uint64_t g_hash_k0, g_hash_k1, g_hash_int0, g_hash_int1;
W_RT void w_seed_hash(void) {
  uint64_t k[4] = { 0, 0, 0, 0 };
#if defined(__linux__) && !defined(LIMEN_ONE)
  /* in one system call; not while the system starts and has no randomness yet, which it would wait for */
  if (getrandom(k, sizeof k, GRND_NONBLOCK) != (ssize_t)sizeof k)
#endif
  {
    int fd = open("/dev/urandom", O_RDONLY);
    if (fd >= 0) { if (read(fd, k, sizeof k) != (ssize_t)sizeof k) { k[0] = 0; k[1] = 0; } close(fd); }
  }
  if (k[0] == 0 && k[1] == 0) {
    struct timeval tv; gettimeofday(&tv, NULL);
    k[0] = (uint64_t)tv.tv_usec * 0x9E3779B97F4A7C15ULL ^ (uint64_t)getpid();
    k[1] = (uint64_t)tv.tv_sec * 0xBF58476D1CE4E5B9ULL ^ (uint64_t)(uintptr_t)&k;
    k[2] = w_mul_fold(k[0] ^ 0x243F6A8885A308D3ULL, k[1] ^ 0x13198A2E03707345ULL);
    k[3] = w_mul_fold(k[1] ^ 0xA4093822299F31D1ULL, k[0] ^ 0x082EFA98EC4E6C89ULL);
  }
  g_hash_k0 = k[0]; g_hash_k1 = k[1];
  /* odd, as they are multiplied by */
  g_hash_int0 = k[2] | 1; g_hash_int1 = k[3] | 1;
}
static pthread_mutex_t g_const_mu = PTHREAD_MUTEX_INITIALIZER;
W_RT void w_const_lock(void) { pthread_mutex_lock(&g_const_mu); }
W_RT void w_const_unlock(void) { pthread_mutex_unlock(&g_const_mu); }
W_RT uint64_t w_siphash13(const unsigned char *in, size_t len) {
  uint64_t v0 = 0x736f6d6570736575ULL ^ g_hash_k0, v1 = 0x646f72616e646f6dULL ^ g_hash_k1;
  uint64_t v2 = 0x6c7967656e657261ULL ^ g_hash_k0, v3 = 0x7465646279746573ULL ^ g_hash_k1;
  const unsigned char *end = in + (len - len % 8);
  for (; in != end; in += 8) {
    uint64_t m;
    memcpy(&m, in, 8);
    v3 ^= m; W_SIPROUND; v0 ^= m;
  }
  /* the bytes left, the first the lowest, under the length */
  uint64_t b = 0;
  size_t left = len & 7;
  if (left && len >= 8) { memcpy(&b, in + left - 8, 8); b >>= 64 - 8 * left; }
  else if (left >= 4) {
    uint32_t lo, hi;
    memcpy(&lo, in, 4); memcpy(&hi, in + left - 4, 4);
    b = (uint64_t)lo | (uint64_t)hi << (8 * (left - 4));
  } else if (left) b = (uint64_t)in[0] | (uint64_t)in[left / 2] << (8 * (left / 2)) | (uint64_t)in[left - 1] << (8 * (left - 1));
  b |= (uint64_t)len << 56;
  v3 ^= b; W_SIPROUND; v0 ^= b;
  v2 ^= 0xff;
  W_SIPROUND; W_SIPROUND; W_SIPROUND;
  return v0 ^ v1 ^ v2 ^ v3;
}
/* w_siphash13 of up to 15 bytes: the first eight, if there are so many, and
   the rest under the length */
static inline uint64_t w_siphash_txt(WTxt x) {
  uint64_t v0 = 0x736f6d6570736575ULL ^ g_hash_k0, v1 = 0x646f72616e646f6dULL ^ g_hash_k1;
  uint64_t v2 = 0x6c7967656e657261ULL ^ g_hash_k0, v3 = 0x7465646279746573ULL ^ g_hash_k1;
  if (x.b >> 56 >= 8) { v3 ^= x.a; W_SIPROUND; v0 ^= x.a; }
  v3 ^= x.b; W_SIPROUND; v0 ^= x.b;
  v2 ^= 0xff;
  W_SIPROUND; W_SIPROUND; W_SIPROUND;
  return v0 ^ v1 ^ v2 ^ v3;
}
W_RT uint64_t w_txt_hash(WTxt *x, const WStr *s) {
  if (s->len > 15) {
    x->a = w_siphash13((const unsigned char *)s->data, (size_t)s->len);
    x->b = (uint64_t)s->len | (uint64_t)255 << 56;
    return x->a;
  }
  *x = w_txt_short(s);
  return w_siphash_txt(*x);
}
W_RT uint64_t w_txt_again(WTxt x) { return W_TXT_LONG(x) ? x.a : w_siphash_txt(x); }
__attribute__((noreturn)) W_RT void w_panic_key(WBuf *key, const char *where) {
  size_t n = lc_msg_key(NULL, 0, key->p, (size_t)key->len);
  char *m = (char *)malloc(n + 1);
  if (!m) w_oom();
  lc_msg_key(m, n + 1, key->p, (size_t)key->len);
  w_panic_c(m, where);
}

W_RT int64_t L_Int_sum(L_Int *l, const char *where) { int64_t s = 0; for (int64_t i = 0; i < l->len; i++) s = w_add(s, l->data[i], where); return s; }
/* a few bytes in line, more by memcpy */
static inline char *w_put_text(char *to, const WStr *s) {
  size_t n = (size_t)s->len;
  if (n >= 4 && n <= 16) {
    size_t m = n >= 8 ? 8 : 4;
    char lo[8], hi[8];
    if (m == 8) { memcpy(lo, s->data, 8); memcpy(hi, s->data + n - 8, 8); memcpy(to, lo, 8); memcpy(to + n - 8, hi, 8); }
    else { memcpy(lo, s->data, 4); memcpy(hi, s->data + n - 4, 4); memcpy(to, lo, 4); memcpy(to + n - 4, hi, 4); }
  } else if (n < 4) for (size_t i = 0; i < n; i++) to[i] = s->data[i];
  else memcpy(to, s->data, n);
  return to + n;
}
W_RT WStr *L_Str_join(L_Str *l, WStr *sep) {
  int64_t n = 0;
  for (int64_t i = 0; i < l->len; i++)
    if (__builtin_add_overflow(n, l->data[i]->len, &n) || (i && __builtin_add_overflow(n, sep->len, &n))) w_oom();
  WStr *r = Str_new(n);
  char *to = r->data;
  for (int64_t i = 0; i < l->len; i++) { if (i) to = w_put_text(to, sep); to = w_put_text(to, l->data[i]); }
  return r;
}

/* ---------- string methods ---------- */

W_RT int64_t Str_find(WStr *s, WStr *sub, int64_t from) {
  if (sub->len == 0) return from;
  size_t i = lc_find(s->data, (size_t)s->len, sub->data, (size_t)sub->len, (size_t)from);
  return i == SIZE_MAX ? -1 : (int64_t)i;
}
/* the last occurrence; an empty sub is found at the end */
W_RT int64_t Str_rfind(WStr *s, WStr *sub) {
  for (int64_t i = s->len - sub->len; i >= 0; i--)
    if (memcmp(s->data + i, sub->data, (size_t)sub->len) == 0) return i;
  return -1;
}
/* The texts of one byte: many are made of a text taken apart, so they are
   the program's, like its literals. */
#ifndef LIMEN_BOARD
#define W_B4(f, i) f(i), f((i) + 1), f((i) + 2), f((i) + 3)
#define W_B16(f, i) W_B4(f, i), W_B4(f, (i) + 4), W_B4(f, (i) + 8), W_B4(f, (i) + 12)
#define W_B64(f, i) W_B16(f, i), W_B16(f, (i) + 16), W_B16(f, (i) + 32), W_B16(f, (i) + 48)
#define W_B256(f) W_B64(f, 0), W_B64(f, 64), W_B64(f, 128), W_B64(f, 192)
#define W_BYTE_TEXT(i) { (char)(i), 0 }
#define W_BYTE_STR(i) { 0, 1, w_byte_text[i], 0 }
static char w_byte_text[256][2] = { W_B256(W_BYTE_TEXT) };
static WStr w_byte_strs[256] = { W_B256(W_BYTE_STR) };
static inline WStr *w_str_piece(const char *p, int64_t len) { return len == 1 ? &w_byte_strs[(unsigned char)*p] : Str_from(p, len); }
#else
static inline WStr *w_str_piece(const char *p, int64_t len) { return Str_from(p, len); }
#endif
/* w_str_piece for a list that has n texts so far; w_slabs_end after the last */
#if W_POOL_ON
W_NOINLINE static void w_slabs_end(WSlabs *k) {
  if (!k->slab) return;
  W_COUNT(k->s->live, k->n);
  W_COUNT(k->s->allocs, k->n);
  w_slab_less(k->slab, W_SLAB_OPEN - k->n);
  k->slab = NULL;
}
W_TLS_FN void w_slabs_next(WSlabs *k) {
  w_slabs_end(k);
  if (!(k->slab = (WSlab *)malloc(W_SLAB_BYTES))) w_oom();
  k->slab->live = W_SLAB_OPEN;
  k->p = (char *)(k->slab + 1); k->n = 0;
  k->s = w_stk_get();
#ifdef W_INSPECT
  k->slab->noted = 0;
  if (W_HP_DUE(k->s, W_SLAB_BYTES)) k->slab->noted = w_hp_take(k->s, W_SLAB_BYTES);
#endif
  WWorker *w = k->s->self;
  k->objs = w && w->current && w->current->catch_top ? &w->current->catch_top->objs : NULL;
}
static WStr *w_str_nth_piece(WSlabs *k, int64_t n, const char *p, int64_t len) {
  if (n < W_SLAB_AFTER || len < 2 || len > W_SLAB_ITEM) return w_str_piece(p, len);
  size_t size = (sizeof(WHdr) + sizeof(WStr) + (size_t)len + 1 + 7) & ~(size_t)7;
  if (!k->slab || (size_t)((char *)k->slab + W_SLAB_BYTES - k->p) < size) w_slabs_next(k);
  WHdr *h = (WHdr *)(void *)k->p;
  k->p += size; k->n++;
  h->prev = h->next = NULL; h->kind = WK_PLAIN; h->kids = NULL;
  h->size_class = (int32_t)(W_SLAB + ((char *)h - (char *)k->slab) / 8);
  if (k->objs) w_hdr_link(k->objs, h);
  WStr *s = (WStr *)(h + 1);
  s->rc = 1; s->len = len; s->cap = len; s->data = (char *)(s + 1);
  memcpy(s->data, p, (size_t)len);
  s->data[len] = 0;
  return s;
}
#else
static void w_slabs_end(WSlabs *k) { (void)k; }
static WStr *w_str_nth_piece(WSlabs *k, int64_t n, const char *p, int64_t len) { (void)k; (void)n; return w_str_piece(p, len); }
#endif
W_RT L_Str *Str_split(WStr *s, WStr *sep) {
  L_Str *out = L_Str_new(sep->len == 0 ? s->len : 4);
  WSlabs k = { 0 };
  size_t pos = 0, start, len;
  while (lc_split_next(s->data, (size_t)s->len, sep->data, (size_t)sep->len, &pos, &start, &len))
    L_Str_push_u(&out, w_str_nth_piece(&k, out->len, s->data + start, (int64_t)len));
  w_slabs_end(&k);
  return out;
}
W_RT int64_t Str_split_end(WStr *s, WStr *sep, int64_t from) {
  if (sep->len == 0) return from < s->len ? from + 1 : -1;
  if (from > s->len) return -1;
  size_t i = lc_find(s->data, (size_t)s->len, sep->data, (size_t)sep->len, (size_t)from);
  return i == SIZE_MAX ? s->len : (int64_t)i;
}
W_RT int64_t Str_line_end(WStr *s, int64_t from) {
  size_t pos = (size_t)from, start, len;
  return lc_lines_next(s->data, (size_t)s->len, &pos, &start, &len) ? (int64_t)pos - 1 : -1;
}
W_RT WStr *Str_line(WStr *s, int64_t from, int64_t end) {
  if (end > from && s->data[end - 1] == '\r') end--;
  return w_str_piece(s->data + from, end - from);
}
W_RT L_Str *Str_lines(WStr *s) {
  L_Str *out = L_Str_new(4);
  WSlabs k = { 0 };
  size_t pos = 0, start, len;
  while (lc_lines_next(s->data, (size_t)s->len, &pos, &start, &len)) L_Str_push_u(&out, w_str_nth_piece(&k, out->len, s->data + start, (int64_t)len));
  w_slabs_end(&k);
  return out;
}
W_RT WStr *Str_trim(WStr *s) {
  size_t a, b;
  lc_trim(s->data, (size_t)s->len, &a, &b);
  return w_str_piece(s->data + a, (int64_t)(b - a));
}
W_RT WStr *Str_map_case(WStr *s, bool upper) {
  WStr *r = Str_from(s->data, s->len);
  for (int64_t i = 0; i < r->len; i++) {
    char c = r->data[i];
    if (upper && c >= 'a' && c <= 'z') r->data[i] = (char)(c - 32);
    if (!upper && c >= 'A' && c <= 'Z') r->data[i] = (char)(c + 32);
  }
  return r;
}
W_RT WStr *Str_replace(WStr *s, WStr *a, WStr *b) {
  if (a->len == 0) return Str_dup(s);
  size_t n = (size_t)s->len, m = (size_t)a->len, at = 0, i = lc_find(s->data, n, a->data, m, 0);
  if (i == SIZE_MAX) return Str_dup(s);
  WBuf r; buf_init(&r);
  for (; i != SIZE_MAX; i = lc_find(s->data, n, a->data, m, at)) {
    buf_putn(&r, s->data + at, (int64_t)(i - at));
    buf_putn(&r, b->data, b->len);
    at = i + m;
  }
  buf_putn(&r, s->data + at, (int64_t)(n - at));
  return buf_take(&r);
}
W_RT bool Str_starts(WStr *s, WStr *p) { w_fuzz_text(s, p); return p->len <= s->len && memcmp(s->data, p->data, (size_t)p->len) == 0; }
W_RT bool Str_ends(WStr *s, WStr *p) { w_fuzz_text(s, p); return p->len <= s->len && memcmp(s->data + s->len - p->len, p->data, (size_t)p->len) == 0; }
W_RT bool Str_parse_int(WStr *s, int64_t *out) { return lc_parse_int(s->data, (size_t)s->len, out); }

/* n bytes, 2 to 15, of 16 that can be read at p: copied with one store, which
   the processor can hand to whatever reads the text next (a map's hash) before
   it is in the cache. A text written in two parts makes that read wait for
   everything before it, the last word's cache misses too. */
#if W_POOL_ON
static WStr *w_str_short(const char *p, int64_t n) {
  typedef uint8_t W16 __attribute__((vector_size(16)));
  static const uint8_t keep[32] = { 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 };
  WStr *r = Str_new(n);   /* a block is 16 times c bytes, or 8 more: from 8 letters on it has room for all 16, and else for 8 */
  W16 x, k;
  memcpy(&x, p, 16); memcpy(&k, keep + 16 - n, 16);
  x &= k;
  if (n < 8) memcpy(r->data, &x, 8); else memcpy(r->data, &x, 16);
  return r;
}
#endif
/* Byte offsets, clamped to the string. */
W_RT WStr *Str_slice(WStr *s, int64_t lo, int64_t hi) {
  if (lo < 0) lo = 0;
  if (lo > s->len) lo = s->len;
  if (hi > s->len) hi = s->len;
  if (hi < lo) hi = lo;
#if W_POOL_ON
  if (hi - lo > 1 && hi - lo < 16 && s->len - lo >= 16) return w_str_short(s->data + lo, hi - lo);
#endif
  return w_str_piece(s->data + lo, hi - lo);
}
W_RT L_Int *Str_bytes(WStr *s) {
  L_Int *out = L_Int_new(s->len);
  for (int64_t i = 0; i < s->len; i++) L_Int_push(&out, (int64_t)(unsigned char)s->data[i]);
  return out;
}
W_RT void Bytes_show(WBuf *b, WStr *s, bool top) {
  (void)top;
  char tmp[8];
  buf_puts(b, "bytes([");
  for (int64_t i = 0; i < s->len; i++) {
    snprintf(tmp, sizeof tmp, i ? ", %u" : "%u", (unsigned)(unsigned char)s->data[i]);
    buf_puts(b, tmp);
  }
  buf_puts(b, "])");
}
W_RT WStr *Bytes_from_list(L_Int *l, const char *where) {
  static WStr none = { 0, 0, "", 0 };  /* immortal: nothing to free, and its first change copies it */
  if (l->len == 0) return &none;
  WStr *s = Str_new(l->len);
  for (int64_t i = 0; i < l->len; i++) {
    int64_t v = l->data[i];
    if (v < 0 || v > 255) {
      char m[LC_MSG_MAX];
      lc_msg_byte_range(m, sizeof m, v);
      Str_drop(s);
      w_panic_c(m, where);
    }
    s->data[i] = (char)v;
  }
  return s;
}
W_RT WStr *Bytes_of(int64_t v, int64_t n, const char *where) {
  if ((uint64_t)v > 255) w_panic_byte(v, where);
  if (n < 0) w_panic_bytes_count(n, where);
  WStr *s = Str_new(n);
  memset(s->data, (int)v, (size_t)n);
  return s;
}
__attribute__((noreturn)) W_RT void w_panic_byte(int64_t v, const char *where) {
  char m[LC_MSG_MAX];
  lc_msg_byte_range(m, sizeof m, v);
  w_panic_c(m, where);
}
__attribute__((noreturn)) W_RT void w_panic_bytes_index(int64_t i, int64_t len, const char *where) {
  char m[LC_MSG_MAX];
  lc_msg_bytes_index(m, sizeof m, i, len);
  w_panic_c(m, where);
}
__attribute__((noreturn)) W_RT void w_panic_bytes_span(int64_t at, int64_t n, int64_t len, const char *where) {
  char m[LC_MSG_MAX];
  lc_msg_bytes_span(m, sizeof m, at, n, len);
  w_panic_c(m, where);
}
__attribute__((noreturn)) W_RT void w_panic_list_span(int64_t at, int64_t n, int64_t len, const char *where) {
  char m[LC_MSG_MAX];
  lc_msg_list_span(m, sizeof m, at, n, len);
  w_panic_c(m, where);
}
__attribute__((noreturn)) W_RT void w_panic_simd_lane(int64_t i, int64_t n, int two, const char *where) {
  char m[LC_MSG_MAX];
  lc_msg_simd_lane(m, sizeof m, i, n, two);
  w_panic_c(m, where);
}
__attribute__((noreturn)) W_RT void w_panic_bytes_count(int64_t n, const char *where) {
  char m[LC_MSG_MAX];
  lc_msg_bytes_count(m, sizeof m, n);
  w_panic_c(m, where);
}
/* A copy of *p that is the place's own, with room for need bytes: twice
   the old room when it has to grow, so pushing is amortised O(1). */
W_RT void Bytes_make(WStr **p, int64_t need) {
  WStr *s = *p;
  int64_t cap = need > s->len ? need : s->len;
  if (need > s->cap) {
    int64_t d = s->cap > INT64_MAX / 2 ? INT64_MAX : s->cap * 2;
    if (d < 16) d = 16;
    if (d > cap) cap = d;
  }
  /* A large text nobody else has grows where it is, if malloc can: its pages
     are moved, not copied. A block on a boundary's list stays where that
     list points. */
  WHdr *h = (WHdr *)s - 1;
  if (w_rc_unique(&s->rc) && s->data == (char *)(s + 1) && (h->size_class == 0 || W_IS_NOTED(h)) && !h->next) {
    if ((uint64_t)cap > SIZE_MAX - sizeof(WStr) - 1) w_oom();
    s = (WStr *)w_brealloc(s, sizeof(WStr) + (size_t)cap + 1);
    s->cap = cap; s->data = (char *)(s + 1);
    *p = s;
    return;
  }
  WStr *c = Str_new_cap(s->len, cap);
  memcpy(c->data, s->data, (size_t)s->len);
  *p = c;
  Str_drop(s);
}
/* b is borrowed: when it is *p itself (`b.push_all(b)`), a reference is
   held while *p is copied, so it stays valid. */
W_RT void Bytes_push_all(WStr **p, WStr *b, const char *where) {
  (void)where;
  int64_t n = b->len;
  if (n == 0) return;
  if (n > INT64_MAX - (*p)->len) w_oom();
  bool self = b == *p;
  if (self) Str_dup(b);
  Bytes_own(p, (*p)->len + n);
  WStr *s = *p;
  memcpy(s->data + s->len, b->data, (size_t)n);
  s->len += n;
  s->data[s->len] = 0;
  if (self) Str_drop(b);
}
W_RT void Bytes_push_int(WStr **p, int64_t x, const char *where) {
  (void)where;
  char t[24], *e = t + sizeof t;
  char *q = w_utoa(e, x < 0 ? 0 - (uint64_t)x : (uint64_t)x);
  if (x < 0) *--q = '-';
  int64_t n = e - q;
  if (n > INT64_MAX - (*p)->len) w_oom();
  Bytes_own(p, (*p)->len + n);
  WStr *s = *p;
  for (int64_t i = 0; i < n; i++) s->data[s->len + i] = q[i];
  s->len += n;
  s->data[s->len] = 0;
}
W_RT WStr *Str_but_last(WStr *s, int64_t n) { return Str_from(s->data, s->len > n ? s->len - n : 0); }
/* `b.push_all(x.slice(lo, hi))`, without making the slice. */
W_RT void Bytes_push_slice(WStr **p, WStr *b, int64_t lo, int64_t hi, const char *where) {
  (void)where;
  if (lo < 0) lo = 0;
  if (hi > b->len) hi = b->len;
  if (lo >= hi) return;
  int64_t n = hi - lo;
  if (n > INT64_MAX - (*p)->len) w_oom();
  bool self = b == *p;   /* the same bytes under another name */
  if (self) Str_dup(b);
  Bytes_own(p, (*p)->len + n);
  WStr *s = *p;
  memcpy(s->data + s->len, b->data + lo, (size_t)n);
  s->len += n;
  s->data[s->len] = 0;
  if (self) Str_drop(b);
}
W_RT void Bytes_truncate(WStr **p, int64_t n, const char *where) {
  if (n < 0 || n > (*p)->len) {
    char m[LC_MSG_MAX];
    lc_msg_bytes_truncate(m, sizeof m, n, (*p)->len);
    w_panic_c(m, where);
  }
  if (n == (*p)->len) return;
  Bytes_own(p, (*p)->len);
  (*p)->len = n;
  (*p)->data[n] = 0;
}
W_RT void Bytes_clear(WStr **p, const char *where) {
  (void)where;
  WStr *s = *p;
  if (w_rc_unique(&s->rc)) {
    s->len = 0;
    s->data[0] = 0;
  } else {
    *p = Str_new(0);
    Str_drop(s);
  }
}
W_RT void Bytes_reserve(WStr **p, int64_t n, const char *where) {
  if (n < 0) w_panic_bytes_count(n, where);
  if (n > INT64_MAX - (*p)->len) w_oom();
  Bytes_own(p, (*p)->len + n);
}
/* The characters (UTF-8 code points) of a string, each as a string. */
W_RT L_Str *Str_chars(WStr *s) {
  L_Str *out = L_Str_new(s->len);
  WSlabs b = { 0 };
  for (int64_t i = 0; i < s->len;) {
    int64_t k = (unsigned char)s->data[i] < 128 ? 1 : (int64_t)lc_utf8_len((const unsigned char *)s->data, (size_t)i, (size_t)s->len);
    L_Str_push_u(&out, w_str_nth_piece(&b, out->len, s->data + i, k));
    i += k;
  }
  w_slabs_end(&b);
  return out;
}
/* lo..<hi as a list */
W_RT L_Int *L_Int_range(int64_t lo, int64_t hi) {
  int64_t n = 0;
  if (hi > lo && __builtin_sub_overflow(hi, lo, &n)) w_oom();
  L_Int *out = L_Int_new(n);
  for (int64_t i = 0; i < n; i++) out->data[i] = lo + i;
  out->len = n;
  return out;
}
/* The UTF-8 encoding of a code point; U+FFFD for anything that is not one. */
W_RT WStr *Int_to_char(int64_t n) {
  char b[4];
  size_t k = lc_utf8_encode(n, b);
  return w_str_piece(b, (int64_t)k);
}
/* Fixed-point text with [d] decimals, clamped to 0..30 (lc_to_fixed). */
W_RT WStr *Float_to_fixed(double x, int64_t d) {
  char t[LC_FIXED_MAX];
  size_t n = lc_to_fixed(t, sizeof t, x, d);
  return Str_from(t, (int64_t)n);
}
/* A decimal float (lc_parse_float); out of memory for a long copy is w_oom. */
W_RT bool Str_parse_float(WStr *s, double *out) {
  lc_float_parse r = lc_parse_float(s->data, (size_t)s->len, out);
  if (r == LC_FLOAT_OOM) w_oom();
  return r == LC_FLOAT_OK;
}
/* ---------- lists and maps by description (limen_rt.h) ---------- */

static inline char *w_nth(void *p, int64_t i, int64_t size) { return (char *)p + i * size; }
W_RT void w_each(void *p, int64_t n, size_t size, void (*f)(void *)) {
  for (int64_t i = 0; i < n; i++) f(w_nth(p, i, (int64_t)size));
}
W_RT bool w_str_same(WStr *a, WStr *b) { return Str_eq(a, b); }
W_RT uint64_t w_shift_left(uint64_t a, uint64_t n, int64_t bits) { a = w_ushl_n(a, n, (int)bits); return bits == 64 ? a : a & (((uint64_t)1 << bits) - 1); }
W_RT uint64_t w_shift_right(uint64_t a, uint64_t n, int64_t bits) { return w_ushr_n(a, n, (int)bits); }
/* small signed integers, worked out as Int: the caller keeps the width's bits */
#define W_SMALL(name) W_RT int64_t w_small_##name(int64_t a, int64_t b, int64_t bits, const char *where) { return (int64_t)((uint64_t)w_##name(a, b, where) << (64 - bits)) >> (64 - bits); }
W_RT int64_t w_small_div(int64_t a, int64_t b, int64_t bits, const char *where) { return w_div_n(a, b, (int)bits, where); }
W_SMALL(shl)
W_SMALL(shr)
W_SMALL(mod)
W_RT void w_keep(void *at) { __asm__ volatile("" : : "r"(at) : "memory"); }
W_RT void w_share_one(int64_t *rc) { w_rc_share(rc); }
W_RT void w_share_deep(int64_t *rc, void (*kids)(void *)) { if (w_rc_share(rc)) w_share(rc, kids); }
W_RT void w_list_share_kids(void *l, const WElem *e) {
  WListAny *a = (WListAny *)l;
  if (e->share) w_each(a->data, a->len, (size_t)e->size, e->share);
}
WListAny w_no_list = { 0, 0, 0, NULL };
#define W_B4(n) { 0, n }, { 0, n + 1 }, { 0, n + 2 }, { 0, n + 3 }
#define W_B16(n) W_B4(n), W_B4(n + 4), W_B4(n + 8), W_B4(n + 12)
const WBare w_bare[W_BARE] = { W_B16(0), W_B16(16), W_B16(32), W_B16(48) };
static WListAny *w_list_new(int64_t cap, const WElem *e) {
  WListAny *l = (WListAny *)w_alloc_k(sizeof(WListAny), WK_LIST);
  w_set_kids(l, e->kids);
  l->rc = 1; l->len = 0; l->cap = w_list_room(cap, (size_t)e->size);
  l->data = w_alloc(w_bytes(l->cap, (size_t)e->size));
  return l;
}
/* n items from [from], at the end of l, which has room for them */
static void w_list_take(WListAny *l, void *from, int64_t n, const WElem *e) {
  char *to = w_nth(l->data, l->len, e->size);
  if (n > 0) memcpy(to, from, (size_t)(n * e->size));
  if (e->dup) w_each(to, n, (size_t)e->size, e->dup);
  l->len += n;
}
W_RT void *w_list_slice(void *l, int64_t from, int64_t to, const WElem *e) {
  WListAny *a = (WListAny *)l;
  if (from < 0) from = 0;
  if (to > a->len) to = a->len;
  if (to < from) to = from;
  WListAny *c = w_list_new(to - from, e);
  w_list_take(c, w_nth(a->data, from, e->size), to - from, e);
  return c;
}
/* An array's methods: `a` is its first item. */
W_RT void *w_array_to_list(void *a, int64_t n, const WElem *e) {
  WListAny *l = w_list_new(n, e);
  w_list_take(l, a, n, e);
  return l;
}
/* an Option, its payload and tag so far into `out` */
W_RT void w_array_get(void *out, void *a, int64_t n, int64_t i, const WElem *e, int64_t at, int64_t tag) {
  bool ok = i >= 0 && i < n;
  if (ok) {
    memcpy((char *)out + at, w_nth(a, i, e->size), (size_t)e->size);
    if (e->dup) e->dup((char *)out + at);
  }
  *(int32_t *)((char *)out + tag) = ok ? 0 : 1;
}
W_RT bool w_array_contains(void *a, int64_t n, void *x, const WType *t) {
  for (int64_t i = 0; i < n; i++) if (w_type_eq(w_nth(a, i, t->size), x, t)) return true;
  return false;
}
W_RT void *w_list_concat(void *x, void *y, const WElem *e) {
  WListAny *a = (WListAny *)x, *b = (WListAny *)y, *c = w_list_new(a->len + b->len, e);
  w_list_take(c, a->data, a->len, e);
  w_list_take(c, b->data, b->len, e);
  return c;
}
W_RT void *w_list_reverse(void *x, const WElem *e) {
  WListAny *a = (WListAny *)x, *c = w_list_new(a->len, e);
  for (int64_t i = a->len - 1; i >= 0; i--) w_list_take(c, w_nth(a->data, i, e->size), 1, e);
  return c;
}
W_RT bool w_list_contains(void *l, void *x, int64_t kind) {
  return kind ? L_Str_contains((L_Str *)l, *(WStr **)x) : L_Int_contains((L_Int *)l, *(int64_t *)x);
}
W_RT void w_bytes_push(WStr **p, int64_t v, const char *where) { Bytes_push(p, v, where); }
W_RT int64_t w_bytes_at(WStr *s, int64_t i, const char *where) { return Bytes_at(s, i, where); }
W_RT void w_bytes_set(WStr **p, int64_t i, int64_t v, const char *where) { Bytes_set(p, i, v, where); }
W_RT void w_list_truncate(void **p, int64_t n, const char *where, const WElem *e) {
  WListAny *l = (WListAny *)*p;
  if (n < 0 || n > l->len) w_panic_truncate(n, l->len, where);
  if (n == l->len) return;
  if (!w_rc_unique(&l->rc)) {
    *p = w_list_slice(l, 0, n, e);
    if (w_rc_dec(&l->rc)) w_release(l);
    return;
  }
  if (e->drop) w_each(w_nth(l->data, n, e->size), l->len - n, (size_t)e->size, e->drop);
  l->len = n;
}

/* ---------- Simd values by description ----------
   What a development or --quick build calls for its Simd values, where
   cgen writes C's vector types: `kind` says what a lane is, `n` how many
   there are, and a value is at an address, its lanes side by side as an
   array's are (a Bool's a byte, 0 or 1). `out` may be one of the operands.
   Each lane gets what the scalar operator gives it, as cgen.binop has it. */
#define W_LANES_INT(X)                                                       \
  X(0, int8_t, uint8_t) X(1, int16_t, uint16_t) X(2, int32_t, uint32_t) X(3, int64_t, uint64_t) \
  X(4, uint8_t, uint8_t) X(5, uint16_t, uint16_t) X(6, uint32_t, uint32_t) X(7, uint64_t, uint64_t)
#define W_LANES_SIGNED(X) X(0, int8_t, 8) X(1, int16_t, 16) X(2, int32_t, 32) X(3, int64_t, 64)
#define W_LANES_UNSIGNED(X) X(4, uint8_t, 8) X(5, uint16_t, 16) X(6, uint32_t, 32) X(7, uint64_t, 64)
#define W_LANES_FLOAT(X) X(8, float, float) X(9, double, double)
#define W_LANES_BOOL(X) X(10, int8_t, int8_t)
#define W_SIMD_MOST 64 /* lanes, and bytes */
/* 16 bytes at a time where there are as many: a value's size is a power of
   two. (What it reads need not be aligned as a vector is.) */
#define W_SIMD_VECTOR(U, e)                                                  \
  if (n * (int64_t)sizeof(U) >= 16) {                                        \
    typedef U V __attribute__((vector_size(16), aligned(1), may_alias));     \
    for (int64_t i = 0; i < n * (int64_t)sizeof(U); i += 16) {               \
      V a = *(const V *)((const char *)p + i), b = *(const V *)((const char *)q + i); \
      *(V *)((char *)out + i) = e;                                           \
    }                                                                        \
    return;                                                                  \
  }
#define W_SIMD_EACH(U, e) { W_SIMD_VECTOR(U, e) for (int64_t i = 0; i < n; i++) { U a = ((const U *)p)[i], b = ((const U *)q)[i]; ((U *)out)[i] = (U)(e); } return; }
#define W_SIMD_ARITH(name, e)                                                \
  W_RT void w_simd_##name(void *out, int64_t kind, const void *p, const void *q, int64_t n, const char *where) { \
    (void)where;                                                             \
    switch (kind) { W_LANES_INT(W_CASE_WRAP_##name) W_LANES_FLOAT(W_CASE_WRAP_##name) } \
  }
#define W_CASE_WRAP_add(k, T, U) case k: W_SIMD_EACH(U, a + b)
#define W_CASE_WRAP_sub(k, T, U) case k: W_SIMD_EACH(U, a - b)
/* (a small lane is an int to C, whose product could overflow) */
#define W_CASE_WRAP_mul(k, T, U) case k: { W_SIMD_VECTOR(U, a * b) for (int64_t i = 0; i < n; i++) ((U *)out)[i] = (U)w_lane_mul(((const U *)p)[i], ((const U *)q)[i]); return; }
#define w_lane_mul(a, b) _Generic((a), float: (a) * (b), double: (a) * (b), default: (uint64_t)(a) * (uint64_t)(b))
W_SIMD_ARITH(add, +)
W_SIMD_ARITH(sub, -)
W_SIMD_ARITH(mul, *)
#define W_SIMD_BITS(name, e)                                                 \
  W_RT void w_simd_##name(void *out, int64_t kind, const void *p, const void *q, int64_t n, const char *where) { \
    (void)where;                                                             \
    n *= w_lane_size(kind);                                                  \
    if (n == 8) { uint64_t a, b; memcpy(&a, p, 8); memcpy(&b, q, 8); a = e; memcpy(out, &a, 8); return; } \
    W_SIMD_EACH(uint8_t, e)                                                  \
  }
static inline int64_t w_lane_size(int64_t kind) { return kind < 8 ? 1 << (kind & 3) : kind == 8 ? 4 : kind == 9 ? 8 : 1; }
W_SIMD_BITS(and, a & b)
W_SIMD_BITS(or, a | b)
W_SIMD_BITS(xor, a ^ b)
/* These may panic half way, so `out` is written at the end. */
#define W_SIMD_SCALAR(k, T, e) case k: { T r[W_SIMD_MOST]; for (int64_t i = 0; i < n; i++) { T a = ((const T *)p)[i], b = ((const T *)q)[i]; r[i] = (T)(e); } memcpy(out, r, (size_t)n * sizeof(T)); return; }
#define W_SIMD_PANICS(name)                                                  \
  W_RT void w_simd_##name(void *out, int64_t kind, const void *p, const void *q, int64_t n, const char *where) { \
    switch (kind) { W_LANES_SIGNED(W_CASE_S_##name) W_LANES_UNSIGNED(W_CASE_U_##name) W_FLOATS_##name } \
  }
#define W_CASE_S_div(k, T, bits) W_SIMD_SCALAR(k, T, w_div_wrap(a, b, where))
#define W_CASE_U_div(k, T, bits) W_SIMD_SCALAR(k, T, w_udiv(a, b, where))
#define W_FLOATS_div case 8: W_SIMD_EACH(float, a / b) case 9: W_SIMD_EACH(double, a / b)
#define W_CASE_S_mod(k, T, bits) W_SIMD_SCALAR(k, T, w_mod(a, b, where))
#define W_CASE_U_mod(k, T, bits) W_SIMD_SCALAR(k, T, w_umod(a, b, where))
#define W_FLOATS_mod
#define W_CASE_S_shl(k, T, bits) W_SIMD_SCALAR(k, T, w_shl(a, b, where))
#define W_CASE_U_shl(k, T, bits) W_SIMD_SCALAR(k, T, w_ushl_n(a, b, bits))
#define W_FLOATS_shl
#define W_CASE_S_shr(k, T, bits) W_SIMD_SCALAR(k, T, w_shr(a, b, where))
#define W_CASE_U_shr(k, T, bits) W_SIMD_SCALAR(k, T, w_ushr_n(a, b, bits))
#define W_FLOATS_shr
W_SIMD_PANICS(div)
W_SIMD_PANICS(mod)
W_SIMD_PANICS(shl)
W_SIMD_PANICS(shr)
#define W_LANES(X) W_LANES_INT(X) W_LANES_FLOAT(X) W_LANES_BOOL(X)
/* a mask: a byte a lane (in a place of its own, since `out` may be p) */
#define W_SIMD_COMPARE(name, o)                                              \
  W_RT void w_simd_##name(void *out, int64_t kind, const void *p, const void *q, int64_t n) { \
    int8_t r[W_SIMD_MOST];                                                   \
    switch (kind) { W_LANES(W_CASE_##name) }                                 \
    memcpy(out, r, (size_t)n);                                               \
  }
#define W_COMPARE(k, T, o) case k: for (int64_t i = 0; i < n; i++) r[i] = ((const T *)p)[i] o ((const T *)q)[i]; break;
#define W_CASE_eq(k, T, U) W_COMPARE(k, T, ==)
#define W_CASE_ne(k, T, U) W_COMPARE(k, T, !=)
#define W_CASE_lt(k, T, U) W_COMPARE(k, T, <)
#define W_CASE_le(k, T, U) W_COMPARE(k, T, <=)
#define W_CASE_gt(k, T, U) W_COMPARE(k, T, >)
#define W_CASE_ge(k, T, U) W_COMPARE(k, T, >=)
W_SIMD_COMPARE(eq, ==)
W_SIMD_COMPARE(ne, !=)
W_SIMD_COMPARE(lt, <)
W_SIMD_COMPARE(le, <=)
W_SIMD_COMPARE(gt, >)
W_SIMD_COMPARE(ge, >=)
#define W_CASE_min(k, T, U) case k: for (int64_t i = 0; i < n; i++) { T a = ((const T *)p)[i], b = ((const T *)q)[i]; ((T *)out)[i] = b < a ? b : a; } return;
#define W_CASE_max(k, T, U) case k: for (int64_t i = 0; i < n; i++) { T a = ((const T *)p)[i], b = ((const T *)q)[i]; ((T *)out)[i] = b > a ? b : a; } return;
W_RT void w_simd_min(void *out, int64_t kind, const void *p, const void *q, int64_t n) { switch (kind) { W_LANES(W_CASE_min) } }
W_RT void w_simd_max(void *out, int64_t kind, const void *p, const void *q, int64_t n) { switch (kind) { W_LANES(W_CASE_max) } }
W_RT void w_simd_bitnot(void *out, int64_t kind, const void *p, int64_t n) {
  n *= w_lane_size(kind);
  for (int64_t i = 0; i < n; i++) ((uint8_t *)out)[i] = (uint8_t)~((const uint8_t *)p)[i];
}
#define W_CASE_neg(k, T, U) case k: for (int64_t i = 0; i < n; i++) ((U *)out)[i] = (U)-((const U *)p)[i]; return;
W_RT void w_simd_neg(void *out, int64_t kind, const void *p, int64_t n) { switch (kind) { W_LANES_INT(W_CASE_neg) W_LANES_FLOAT(W_CASE_neg) } }
W_RT void w_simd_not(void *out, int64_t kind, const void *p, int64_t n) {
  (void)kind;
  for (int64_t i = 0; i < n; i++) ((uint8_t *)out)[i] = ((const uint8_t *)p)[i] ^ 1;
}
W_RT void w_simd_sqrt(void *out, int64_t kind, const void *p, int64_t n) {
  if (kind == 8) for (int64_t i = 0; i < n; i++) ((float *)out)[i] = sqrtf(((const float *)p)[i]);
  else for (int64_t i = 0; i < n; i++) ((double *)out)[i] = sqrt(((const double *)p)[i]);
}
/* lane 0 first, then each in order, from 0, with the scalar `+` */
#define W_CASE_sum(k, T, U) case k: { U s = 0; for (int64_t i = 0; i < n; i++) s = (U)(s + ((const U *)p)[i]); memcpy(out, &s, sizeof s); return; }
#define W_CASE_min_lane(k, T, U) case k: { T m = ((const T *)p)[0]; for (int64_t i = 1; i < n; i++) if (((const T *)p)[i] < m) m = ((const T *)p)[i]; memcpy(out, &m, sizeof m); return; }
#define W_CASE_max_lane(k, T, U) case k: { T m = ((const T *)p)[0]; for (int64_t i = 1; i < n; i++) if (((const T *)p)[i] > m) m = ((const T *)p)[i]; memcpy(out, &m, sizeof m); return; }
W_RT void w_simd_sum(void *out, int64_t kind, const void *p, int64_t n) { switch (kind) { W_LANES_INT(W_CASE_sum) W_LANES_FLOAT(W_CASE_sum) } }
W_RT void w_simd_min_lane(void *out, int64_t kind, const void *p, int64_t n) { switch (kind) { W_LANES(W_CASE_min_lane) } }
W_RT void w_simd_max_lane(void *out, int64_t kind, const void *p, int64_t n) { switch (kind) { W_LANES(W_CASE_max_lane) } }
/* a mask's lanes are 0 or 1, so 8 of them add up in one byte of a word */
static inline uint64_t w_lanes_8(const uint8_t *p) { uint64_t w; memcpy(&w, p, 8); return w; }
#define W_EVERY_BYTE UINT64_C(0x0101010101010101)
W_RT int64_t w_simd_count(const uint8_t *p, int64_t n) {
  int64_t k = 0, i = 0;
  for (; i + 8 <= n; i += 8) k += (int64_t)((w_lanes_8(p + i) * W_EVERY_BYTE) >> 56);
  for (; i < n; i++) k += p[i];
  return k;
}
W_RT bool w_simd_any(const uint8_t *p, int64_t n) {
  int64_t i = 0;
  for (; i + 8 <= n; i += 8) if (w_lanes_8(p + i)) return true;
  for (; i < n; i++) if (p[i]) return true;
  return false;
}
W_RT bool w_simd_all(const uint8_t *p, int64_t n) {
  int64_t i = 0;
  for (; i + 8 <= n; i += 8) if (w_lanes_8(p + i) != W_EVERY_BYTE) return false;
  for (; i < n; i++) if (!p[i]) return false;
  return true;
}
#define W_BY_SIZE(size, X) switch (size) { case 1: X(uint8_t) case 2: X(uint16_t) case 4: X(uint32_t) default: X(uint64_t) }
W_RT void w_simd_splat(void *out, const void *p, int64_t size, int64_t n) {
#define X(T) { T a = *(const T *)p; for (int64_t i = 0; i < n; i++) ((T *)out)[i] = a; return; }
  W_BY_SIZE(size, X)
#undef X
}
W_RT void w_simd_copy(void *out, const void *p, int64_t size) { memmove(out, p, (size_t)size); }
W_RT void w_simd_choose(void *out, const uint8_t *m, const void *p, const void *q, int64_t size, int64_t n) {
#define X(T) { T r[W_SIMD_MOST]; for (int64_t i = 0; i < n; i++) r[i] = m[i] ? ((const T *)p)[i] : ((const T *)q)[i]; memcpy(out, r, (size_t)n * sizeof(T)); return; }
  W_BY_SIZE(size, X)
#undef X
}
W_RT void w_simd_load_bytes(void *out, WStr *b, int64_t at, int64_t size, int64_t mask, const char *where) {
  const unsigned char *q = w_simd_rd(b, at, size, where);
  if (!mask) { memcpy(out, q, (size_t)size); return; }
  for (int64_t i = 0; i < size; i++) ((uint8_t *)out)[i] = q[i] != 0;
}
W_RT void w_simd_load_list(void *out, void *l, int64_t at, int64_t size, int64_t n, const char *where) {
  WListAny *a = (WListAny *)l;
  if (at < 0 || at > a->len - n) w_panic_list_span(at, n, a->len, where);
  memcpy(out, w_nth(a->data, at, size), (size_t)(n * size));
}
/* m lanes, picked from p's n and then, where there is a q, from its */
W_RT void w_simd_shuffle(void *out, const char *p, const char *q, const int64_t *at, int64_t size, int64_t n, int64_t m, const char *where) {
  char r[W_SIMD_MOST];
  int64_t top = q ? 2 * n : n;
  for (int64_t i = 0; i < m; i++) {
    int64_t k = at[i];
    if ((uint64_t)k >= (uint64_t)top) w_panic_simd_lane(k, n, q != NULL, where);
    memcpy(r + i * size, k < n ? p + k * size : q + (k - n) * size, (size_t)size);
  }
  memcpy(out, r, (size_t)(m * size));
}
/* `how`: the kind of lane to make * 16 + the kind there is; what the scalar
   conversion gives (cgen.lane_conversion) */
W_RT void w_simd_convert(void *out, int64_t how, const void *p, int64_t n) {
  double r[W_SIMD_MOST];
  int64_t from = how & 15, to = how >> 4;
  for (int64_t i = 0; i < n; i++) {
    int64_t x = 0;
    double f = 0;
    bool real = from == 8 || from == 9;
    switch (from) {
#define X(k, T, U) case k: x = (int64_t)((const T *)p)[i]; break;
      W_LANES_INT(X)
#undef X
      case 8: f = ((const float *)p)[i]; break;
      case 9: f = ((const double *)p)[i]; break;
      default: x = ((const uint8_t *)p)[i]; break;
    }
    if (to == 8) ((float *)r)[i] = real ? (float)f : from == 7 ? (float)(uint64_t)x : (float)x;
    else if (to == 9) r[i] = real ? f : from == 7 ? w_u2f((uint64_t)x) : (double)x;
    else {
      if (real) x = w_f2i(f);
      memcpy((char *)r + i * w_lane_size(to), &x, (size_t)w_lane_size(to));
    }
  }
  memcpy(out, r, (size_t)(n * w_lane_size(to)));
}
W_RT void w_bytes_put_simd(WStr **p, int64_t at, const void *v, int64_t size, const char *where) { memcpy(w_simd_wr(p, at, size, where), v, (size_t)size); }
W_RT void w_list_put_simd(void **p, int64_t at, const void *v, int64_t n, const char *where, const WElem *e) {
  WListAny *l = (WListAny *)*p;
  if (!w_rc_unique(&l->rc)) {
    *p = w_list_slice(l, 0, l->len, e);
    if (w_rc_dec(&l->rc)) w_release(l);
    l = (WListAny *)*p;
  }
  if (at < 0 || at > l->len - n) w_panic_list_span(at, n, l->len, where);
  memcpy(w_nth(l->data, at, e->size), v, (size_t)(n * e->size));
}

static uint64_t w_key_hash(void *k, const WPair *t) {
  if (t->kind == 2) return w_type_hash(k, t->key);
  return t->kind ? Str_hash(*(WStr **)k) : Int_hash(*(int64_t *)k);
}
static bool w_key_same(void *a, void *b, const WPair *t) {
  if (t->kind == 2) return w_type_eq(a, b, t->key);
  return t->kind ? Str_eq(*(WStr **)a, *(WStr **)b) : *(int64_t *)a == *(int64_t *)b;
}
W_RT void *w_map_new(const WPair *t) {
  WMapAny *m = (WMapAny *)w_alloc_k(sizeof(WMapAny), WK_MAP);
  w_set_kids(m, t->kids);
  m->rc = 1; m->len = 0; m->n = 0; m->cap = 0; m->icap = 0; m->hot = 0; m->txt = NULL;
  m->keys = m->vals = m->live = m->idx = NULL;
  return m;
}
static void w_map_each(WMapAny *m, const WPair *t, void (*k)(void *), void (*v)(void *)) {
  if (!k && !v) return;
  for (int64_t i = 0; i < m->n; i++)
    if (((uint8_t *)m->live)[i]) {
      if (k) k(w_nth(m->keys, i, t->k.size));
      if (v) v(w_nth(m->vals, i, t->v.size));
    }
}
W_RT void w_map_kids(void *m, const WPair *t) { w_map_each((WMapAny *)m, t, t->k.drop, t->v.drop); }
W_RT void w_map_share_kids(void *m, const WPair *t) { w_map_each((WMapAny *)m, t, t->k.share, t->v.share); }
/* k's hash, and what txt would have of it */
static uint64_t w_map_hash(WMapAny *m, void *k, WTxt *x, const WPair *t) { return m->txt ? w_txt_hash(x, *(WStr **)k) : w_key_hash(k, t); }
static bool w_map_same(WMapAny *m, int64_t j, void *k, WTxt x, const WPair *t) {
  if (m->txt && (m->txt[j].a != x.a || m->txt[j].b != x.b)) return false;
  return (m->txt && !W_TXT_LONG(x)) || w_key_same(w_nth(m->keys, j, t->k.size), k, t);
}
/* the place in idx of k, whose hash is h: where it would go if it is not there */
static uint64_t w_map_place(WMapAny *m, void *k, uint64_t h, WTxt x, const WPair *t) {
  uint64_t mask = (uint64_t)m->icap - 1;
  int64_t tag = W_IDX_TAG(h);
  for (h &= mask;; h = (h + 1) & mask) {
    int64_t e = ((int64_t *)m->idx)[h];
    if (e == -1 || ((uint64_t)(e ^ tag) >> W_IDX_BITS == 0 && w_map_same(m, W_IDX_AT(e), k, x, t))) return h;
  }
}
/* the entry of k, or -1: then h is its hash and at where it goes in idx, if there is one */
static int64_t w_map_find(WMapAny *m, void *k, uint64_t *h, int64_t *at, WTxt *x, const WPair *t) {
  if (!m->idx) {
    *h = 0; *at = -1;
    for (int64_t j = 0; j < m->n; j++)
      if (((uint8_t *)m->live)[j] && w_key_same(w_nth(m->keys, j, t->k.size), k, t)) return j;
    return -1;
  }
  *h = w_map_hash(m, k, x, t); *at = (int64_t)w_map_place(m, k, *h, *x, t);
  int64_t e = ((int64_t *)m->idx)[*at];
  return e == -1 ? -1 : W_IDX_AT(e);
}
static void w_map_index(WMapAny *m, const WPair *t) {
  uint64_t mask = (uint64_t)m->icap - 1;
  int64_t *idx = (int64_t *)m->idx;
  memset(idx, 0xff, (size_t)m->icap * sizeof(int64_t));
  for (int64_t j = 0; j < m->n; j++) {
    uint64_t h = m->txt ? w_txt_again(m->txt[j]) : w_key_hash(w_nth(m->keys, j, t->k.size), t);
    int64_t tag = W_IDX_TAG(h);
    for (h &= mask; idx[h] != -1;) h = (h + 1) & mask;
    idx[h] = tag | j;
  }
}
static void w_map_rehash(WMapAny *m, int64_t cap, const WPair *t) {
  uint8_t *live = (uint8_t *)m->live;
  int64_t w = 0;
  for (int64_t i = 0; i < m->n; i++)
    if (live[i]) {
      if (w != i) {
        memcpy(w_nth(m->keys, w, t->k.size), w_nth(m->keys, i, t->k.size), (size_t)t->k.size);
        memcpy(w_nth(m->vals, w, t->v.size), w_nth(m->vals, i, t->v.size), (size_t)t->v.size);
        live[w] = 1;
        if (m->txt) m->txt[w] = m->txt[i];
      }
      w++;
    }
  m->n = w;
  if (cap <= W_MAP_SMALL) {
    if (cap == m->cap) return;
    WMapRoom to = w_map_room(cap, (size_t)t->k.size, (size_t)t->v.size);
    char *p = (char *)w_alloc(to.size);
    if (w) { memcpy(p, m->keys, (size_t)(w * t->k.size)); memcpy(p + to.vals, m->vals, (size_t)(w * t->v.size)); }
    memset(p + to.live, 1, (size_t)w);
    w_free(m->keys);
    m->keys = p; m->vals = p + to.vals; m->live = p + to.live;
    m->cap = cap;
    return;
  }
  if (!m->idx) {
    /* the first table: each part has a block of its own from here on */
    void *keys = m->keys, *vals = m->vals;
    m->keys = w_alloc(w_bytes(cap, (size_t)t->k.size));
    m->vals = w_alloc(w_bytes(cap, (size_t)t->v.size));
    m->live = w_alloc((size_t)cap);
    if (w) { memcpy(m->keys, keys, (size_t)(w * t->k.size)); memcpy(m->vals, vals, (size_t)(w * t->v.size)); }
    memset(m->live, 1, (size_t)w);
    w_free(keys);
  }
  if (cap != m->cap) {
    m->keys = w_brealloc(m->keys, w_bytes(cap, (size_t)t->k.size));
    m->vals = w_brealloc(m->vals, w_bytes(cap, (size_t)t->v.size));
    m->live = w_brealloc(m->live, (size_t)cap);
#ifndef LIMEN_FUZZ
    if (m->txt) m->txt = (WTxt *)w_brealloc(m->txt, w_bytes(cap, sizeof(WTxt)));
    else if (t->kind == 1 && cap >= W_TXT_FROM) {
      m->txt = (WTxt *)w_alloc(w_bytes(cap, sizeof(WTxt)));
      for (int64_t i = 0; i < w; i++) (void)w_txt_hash(&m->txt[i], *(WStr **)w_nth(m->keys, i, t->k.size));
    }
#endif
    m->cap = cap;
  }
  int64_t icap = 16;
  while (icap < 2 * cap) icap *= 2;
  if (icap != m->icap) {
    w_free(m->idx);
    m->idx = w_alloc(w_bytes(icap, sizeof(int64_t)));
    m->icap = icap;
  }
  w_map_index(m, t);
}
/* a new entry, whose key has the hash h and would go to place at, or anywhere (-1) */
static void w_map_insert(WMapAny *m, void *k, void *v, uint64_t h, int64_t at, WTxt x, const WPair *t) {
  if (m->n == m->cap) {
    if (m->cap > (int64_t)1 << (W_IDX_BITS - 2)) w_oom();
    bool had = m->idx != NULL;
    w_map_rehash(m, w_map_more(m->cap, m->len), t);
    at = -1;
    if (!had && m->idx) h = w_map_hash(m, k, &x, t);
    else if (m->txt) (void)w_txt_hash(&x, *(WStr **)k);   /* it may be new */
  }
  int64_t j = m->n++;
  memcpy(w_nth(m->keys, j, t->k.size), k, (size_t)t->k.size);
  memcpy(w_nth(m->vals, j, t->v.size), v, (size_t)t->v.size);
  ((uint8_t *)m->live)[j] = 1;
  if (m->txt) m->txt[j] = x;
  m->len++;
  int64_t *idx = (int64_t *)m->idx;
  if (!idx) return;
  if (at < 0) {
    uint64_t mask = (uint64_t)m->icap - 1, i = h & mask;
    while (idx[i] != -1) i = (i + 1) & mask;
    at = (int64_t)i;
  }
  idx[at] = W_IDX_TAG(h) | j;
}
W_RT void w_map_unique(void **p, const WPair *t) {
  WMapAny *m = (WMapAny *)*p;
  if (w_rc_unique(&m->rc)) return;
  WMapAny *c = (WMapAny *)w_map_new(t);
  int64_t cap = m->len ? 4 : 0;
  while (cap < m->len) cap *= 2;
  if (cap != c->cap) w_map_rehash(c, cap, t);
  for (int64_t i = 0; i < m->n; i++)
    if (((uint8_t *)m->live)[i]) {
      char *k = w_nth(m->keys, i, t->k.size), *v = w_nth(m->vals, i, t->v.size);
      if (t->k.dup) t->k.dup(k);
      if (t->v.dup) t->v.dup(v);
      WTxt x = { 0, 0 };
      uint64_t h = c->idx ? w_map_hash(c, k, &x, t) : 0;
      w_map_insert(c, k, v, h, -1, x, t);
    }
  *p = c;
  if (w_rc_dec(&m->rc)) w_release(m);
}
W_RT void *w_map_get(void *o, void *k, const WPair *t) {
  WMapAny *m = (WMapAny *)o;
  WTxt x = { 0, 0 };
  uint64_t h;
  int64_t at, e = w_map_find(m, k, &h, &at, &x, t);
  if (e < 0) return NULL;
  if (__atomic_load_n(&m->rc, __ATOMIC_RELAXED) == 1) m->hot = e + 1;
  return w_nth(m->vals, e, t->v.size);
}
W_RT void *w_map_slot(void *m, void *k, const char *where, const WPair *t) {
  void *v = w_map_get(m, k, t);
  if (!v) {
    WBuf b;
    buf_init(&b);
    if (t->kind == 2) w_type_show(&b, k, t->key, false);
    else if (t->kind) Str_show(&b, *(WStr **)k, false);
    else Int_show(&b, *(int64_t *)k, false);
    w_panic_key(&b, where);
  }
  return v;
}
W_RT void w_map_put(void **p, void *k, void *v, const WPair *t) {
  w_map_unique(p, t);
  WMapAny *m = (WMapAny *)*p;
  int64_t e = m->hot - 1;
  m->hot = 0;
  if (e < 0 || e >= m->n || !((uint8_t *)m->live)[e] || !((m->txt && w_txt_is(&m->txt[e], *(WStr **)k)) || w_key_same(w_nth(m->keys, e, t->k.size), k, t))) {
    WTxt x = { 0, 0 };
    uint64_t h;
    int64_t at;
    e = w_map_find(m, k, &h, &at, &x, t);
    if (e < 0) { w_map_insert(m, k, v, h, at, x, t); return; }
  }
  void *old = w_nth(m->vals, e, t->v.size);
  if (t->k.drop) t->k.drop(k);
  if (t->v.drop) t->v.drop(old);
  memcpy(old, v, (size_t)t->v.size);
}
W_RT void w_map_remove(void **p, void *k, const WPair *t) {
  w_map_unique(p, t);
  WMapAny *m = (WMapAny *)*p;
  WTxt x = { 0, 0 };
  uint64_t h;
  int64_t at, j = w_map_find(m, k, &h, &at, &x, t);
  if (j >= 0) {
    if (m->idx) ((int64_t *)m->idx)[at] = W_IDX_GONE;
    ((uint8_t *)m->live)[j] = 0;
    m->len--;
    if (t->k.drop) t->k.drop(w_nth(m->keys, j, t->k.size));
    if (t->v.drop) t->v.drop(w_nth(m->vals, j, t->v.size));
  }
  if (t->k.drop) t->k.drop(k);
}
W_RT void *w_map_from(void *pairs, const WElem *item, int64_t part, const WPair *t) {
  WListAny *l = (WListAny *)pairs;
  void *m = w_map_new(t);
  for (int64_t i = 0; i < l->len; i++) {
    char *k = w_nth(l->data, i, item->size), *v = k + part;
    if (t->k.dup) t->k.dup(k);
    if (t->v.dup) t->v.dup(v);
    w_map_put(&m, k, v, t);
  }
  return m;
}
W_RT void w_const_maps(WConstMaps *c) {
  if (__atomic_load_n(&c->ready, __ATOMIC_ACQUIRE)) return;
  w_const_lock();
  if (!c->ready) {
    for (int64_t i = 0; i < c->n; i++) {
      w_map_index(c->maps[i].m, c->maps[i].t);
    }
    __atomic_store_n(&c->ready, 1, __ATOMIC_RELEASE);
  }
  w_const_unlock();
}
/* The keys (part -1), the values (-2), or the entries: (key, value) pairs,
   the value part bytes in. */
W_RT void *w_map_list(void *o, const WElem *item, int64_t part, const WPair *t) {
  WMapAny *m = (WMapAny *)o;
  WListAny *l = w_list_new(m->len, item);
  for (int64_t i = 0; i < m->n; i++)
    if (((uint8_t *)m->live)[i]) {
      char *to = w_nth(l->data, l->len++, item->size);
      if (part != -2) memcpy(to, w_nth(m->keys, i, t->k.size), (size_t)t->k.size);
      if (part != -1) memcpy(part >= 0 ? to + part : to, w_nth(m->vals, i, t->v.size), (size_t)t->v.size);
      if (item->dup) item->dup(to);
    }
  return l;
}

/* ---------- values by the description of their type (WType) ---------- */

static int64_t w_type_int(void *p, const WType *t) {
  bool sg = t->kind == WT_INT;
  switch (t->size) {
    case 1: return sg ? *(int8_t *)p : *(uint8_t *)p;
    case 2: return sg ? *(int16_t *)p : *(uint16_t *)p;
    case 4: return sg ? *(int32_t *)p : (int64_t)*(uint32_t *)p;
    default: return *(int64_t *)p;
  }
}
/* the case of the value whose body is at p */
static const WCase *w_type_case(void *p, const WType *t) {
  const WCase *c = (const WCase *)t->of;
  return t->kind == WT_ENUM || t->kind == WT_BOXED ? &c[*(int32_t *)((char *)p + t->tag)] : c;
}
static void w_case_show(WBuf *b, void *p, const WCase *c) {
  buf_puts(b, c->open);
  for (int64_t i = 0; i < c->n; i++) {
    buf_puts(b, c->parts[i].text);
    w_type_show(b, (char *)p + c->parts[i].at, c->parts[i].type, false);
  }
  buf_puts(b, c->end);
}
/* the fields of a `bits` value, whose integer is x */
static void w_bits_show(WBuf *b, uint64_t x, const WCase *c) {
  buf_puts(b, c->open);
  for (int64_t i = 0; i < c->n; i++) {
    const WPart *f = &c->parts[i];
    int64_t lo = f->at & 255, len = f->at >> 8;
    uint64_t n = (x >> lo) & (len >= 64 ? ~(uint64_t)0 : ((uint64_t)1 << len) - 1);
    buf_puts(b, f->text);
    switch (f->type->kind) {
      case WT_INT: { uint64_t s = (uint64_t)1 << (len - 1); Int_show(b, (int64_t)((n ^ s) - s), false); break; }
      case WT_BOOL: Bool_show(b, n != 0, false); break;
      case WT_NAMES: {
        const WPart *q = (const WPart *)f->type->of, *found = NULL;
        for (int64_t j = 0; j < f->type->n && (!found || found->type); j++)
          if (q[j].type || (uint64_t)q[j].at == n) found = &q[j];
        if (!found) break;
        buf_puts(b, found->text);
        if (found->type) { UInt_show(b, n, false); buf_puts(b, ")"); }
        break;
      }
      default: UInt_show(b, n, false);
    }
  }
  buf_puts(b, c->end);
}
W_TLS_FN void w_type_show(WBuf *b, void *p, const WType *t, bool top) {
  if (top && (t->kind == WT_ENUM || t->kind == WT_BOXED)) {
    /* an error set's case has no words of its own: the error in it prints as
       it does alone, a text without quotes */
    void *o = t->kind == WT_BOXED ? *(void **)p : p;
    const WCase *c = o ? w_type_case(o, t) : NULL;
    if (c && c->n == 1 && !*c->open && !*c->end) { w_type_show(b, (char *)o + c->parts[0].at, c->parts[0].type, true); return; }
  }
  switch (t->kind) {
    case WT_INT: Int_show(b, w_type_int(p, t), top); return;
    case WT_UINT: UInt_show(b, (uint64_t)w_type_int(p, t), top); return;
    case WT_FLOAT: Float_show(b, *(double *)p, top); return;
    case WT_FLOAT32: Float32_show(b, *(float *)p, top); return;
    case WT_BOOL: Bool_show(b, *(bool *)p, top); return;
    case WT_UNIT: Unit_show(b, *(W_Unit *)p, top); return;
    case WT_STR: Str_show(b, *(WStr **)p, top); return;
    case WT_BYTES: Bytes_show(b, *(WStr **)p, top); return;
    case WT_POINTER: ((void (*)(WBuf *, void *, bool))t->of)(b, *(void **)p, top); return;
    case WT_SECRET: buf_puts(b, "***"); return;
    case WT_BITS: {
      WType raw = { WT_UINT, t->size, 0, 0, NULL, NULL, NULL, NULL, NULL, NULL, NULL };
      w_bits_show(b, (uint64_t)w_type_int(p, &raw), (const WCase *)t->of + 1);
      return;
    }
    case WT_STRUCT: case WT_ENUM: w_case_show(b, p, w_type_case(p, t)); return;
    case WT_ARRAY: case WT_SIMD:
      buf_puts(b, t->kind == WT_SIMD ? "simd([" : "[");
      for (int64_t i = 0; i < t->n; i++) { if (i) buf_puts(b, ", "); w_type_show(b, w_nth(p, i, t->a->size), t->a, false); }
      buf_puts(b, t->kind == WT_SIMD ? "])" : "]");
      return;
    default: w_show(b, t->show, *(void **)p, 0);
  }
}
W_TLS_FN void w_type_show_k(WBuf *b, void *o, int64_t i, const WType *t) {
  if (t->kind == WT_BOXED) { w_case_show(b, o, w_type_case(o, t)); return; }
  if (t->kind == WT_MAP) {
    WMapAny *m = (WMapAny *)o;
    bool first = true;
    buf_puts(b, "{");
    for (int64_t j = 0; j < m->n; j++)
      if (((uint8_t *)m->live)[j]) {
        if (!first) buf_puts(b, ", ");
        first = false;
        w_type_show(b, w_nth(m->keys, j, t->a->size), t->a, false);
        buf_puts(b, ": ");
        w_type_show(b, w_nth(m->vals, j, t->b->size), t->b, false);
      }
    buf_puts(b, "}");
    return;
  }
  WListAny *l = (WListAny *)o;
  if (i == 0) buf_puts(b, "[");
  for (; i < l->len; i++) {
    if (i) buf_puts(b, ", ");
    int64_t n = w_show_n;
    w_type_show(b, w_nth(l->data, i, t->a->size), t->a, false);
    if (w_show_n != n && i + 1 < l->len) { w_show_push(b, t->show, l, i + 1); return; }
  }
  buf_puts(b, "]");
}

static bool w_case_eq(void *p, void *q, const WType *t) {
  const WCase *c = w_type_case(p, t);
  if (c != w_type_case(q, t)) return false;
  for (int64_t i = 0; i < c->n; i++) {
    const WPart *f = &c->parts[i];
    char *x = (char *)p + f->at, *y = (char *)q + f->at;
    /* a secret text takes as long to compare wherever it differs */
    if (t->kind == WT_SECRET && (f->type->kind == WT_STR || f->type->kind == WT_BYTES)) { if (!w_same(*(WStr **)x, *(WStr **)y)) return false; }
    else if (!w_type_eq(x, y, f->type)) return false;
  }
  return true;
}
W_TLS_FN bool w_type_eq(void *p, void *q, const WType *t) {
  switch (t->kind) {
    case WT_INT: case WT_UINT: return w_type_int(p, t) == w_type_int(q, t);
    case WT_FLOAT: return *(double *)p == *(double *)q;
    case WT_FLOAT32: return *(float *)p == *(float *)q;
    case WT_BOOL: return *(bool *)p == *(bool *)q;
    case WT_UNIT: return true;
    case WT_STR: case WT_BYTES: return Str_eq(*(WStr **)p, *(WStr **)q);
    case WT_POINTER: return *(void **)p == *(void **)q;
    case WT_STRUCT: case WT_SECRET: case WT_BITS: case WT_ENUM: return w_case_eq(p, q, t);
    case WT_ARRAY: case WT_SIMD:
      for (int64_t i = 0; i < t->n; i++) if (!w_type_eq(w_nth(p, i, t->a->size), w_nth(q, i, t->a->size), t->a)) return false;
      return true;
    case WT_LIST: case WT_MAP:
      /* (len is in the same place in both) */
      if ((*(WListAny **)p)->len != (*(WListAny **)q)->len) return false;
      return w_eq(t->eq, *(void **)p, *(void **)q, 0);
    default: return w_eq(t->eq, *(void **)p, *(void **)q, 0);
  }
}
W_TLS_FN bool w_type_eq_k(void *p, void *q, int64_t i, const WType *t) {
  if (t->kind == WT_BOXED) return w_case_eq(p, q, t);
  if (t->kind == WT_MAP) {
    WMapAny *a = (WMapAny *)p, *b = (WMapAny *)q;
    const WPair *pair = (const WPair *)t->of;
    for (int64_t j = 0; j < a->n; j++)
      if (((uint8_t *)a->live)[j]) {
        /* a key lookup needs a real answer: its own == starts a fresh walk */
        int h = w_eq_hold(); void *w = w_map_get(b, w_nth(a->keys, j, t->a->size), pair); w_eq_resume(h);
        if (!w || !w_type_eq(w_nth(a->vals, j, t->b->size), w, t->b)) return false;
      }
    return true;
  }
  WListAny *a = (WListAny *)p, *b = (WListAny *)q;
  for (; i < a->len; i++) {
    int64_t n = w_eq_n;
    if (!w_type_eq(w_nth(a->data, i, t->a->size), w_nth(b->data, i, t->a->size), t->a)) return false;
    if (w_eq_n != n) { if (i + 1 < a->len) w_eq_push(t->eq, a, b, i + 1); return true; }
  }
  return true;
}

/* The parts of p and q from i on, of the same case. `walk`: the object they
   are is one of w_cmp's, so the rest may go on the stack. */
static int w_parts_cmp(void *p, void *q, const WCase *c, int64_t i, const WType *t, bool walk) {
  for (; i < c->n; i++) {
    const WPart *f = &c->parts[i];
    int64_t m = w_cmp_n;
    int r = w_type_cmp((char *)p + f->at, (char *)q + f->at, f->type);
    if (r) return w_cmp_res(r);
    if (walk && i + 1 < c->n && w_cmp_n != m) { w_cmp_push(t->cmp, p, q, i + 1); return 0; }
  }
  return 0;
}
static int w_case_cmp(void *p, void *q, int64_t i, const WType *t, bool walk) {
  const WCase *c = w_type_case(p, t), *d = w_type_case(q, t);
  if (c != d) return w_cmp_res(c < d ? -1 : 1);
  return w_parts_cmp(p, q, c, i, t, walk);
}
#define W_ORDER(a, b) ((a) < (b) ? -1 : (a) > (b))
W_TLS_FN int w_type_cmp(void *p, void *q, const WType *t) {
  switch (t->kind) {
    case WT_INT: { int64_t x = w_type_int(p, t), y = w_type_int(q, t); return W_ORDER(x, y); }
    case WT_UINT: { uint64_t x = (uint64_t)w_type_int(p, t), y = (uint64_t)w_type_int(q, t); return W_ORDER(x, y); }
    case WT_FLOAT: return Float_cmp(*(double *)p, *(double *)q);
    case WT_FLOAT32: return Float32_cmp(*(float *)p, *(float *)q);
    case WT_BOOL: return Bool_cmp(*(bool *)p, *(bool *)q);
    case WT_UNIT: return 0;
    case WT_STR: case WT_BYTES: return Str_cmp(*(WStr **)p, *(WStr **)q);
    case WT_STRUCT: case WT_SECRET: case WT_BITS: case WT_ENUM: return w_case_cmp(p, q, 0, t, false);
    case WT_ARRAY: case WT_SIMD:
      for (int64_t i = 0; i < t->n; i++) { int r = w_type_cmp(w_nth(p, i, t->a->size), w_nth(q, i, t->a->size), t->a); if (r) return w_cmp_res(r); }
      return 0;
    default: return w_cmp(t->cmp, *(void **)p, *(void **)q, 0);
  }
}
W_TLS_FN int w_type_cmp_k(void *p, void *q, int64_t i, const WType *t) {
  if (t->kind == WT_BOXED) return w_case_cmp(p, q, i, t, true);
  WListAny *a = (WListAny *)p, *b = (WListAny *)q;
  int64_t n = a->len < b->len ? a->len : b->len;
  for (; i < n; i++) {
    int64_t m = w_cmp_n;
    int r = w_type_cmp(w_nth(a->data, i, t->a->size), w_nth(b->data, i, t->a->size), t->a);
    if (r) return w_cmp_res(r);
    if (w_cmp_n != m) { w_cmp_push(t->cmp, a, b, i + 1); return 0; }
  }
  return a->len == b->len ? 0 : w_cmp_res(a->len < b->len ? -1 : 1);
}

W_TLS_FN uint64_t w_type_hash(void *p, const WType *t) {
  switch (t->kind) {
    case WT_INT: case WT_UINT: return UInt_hash_((uint64_t)w_type_int(p, t));
    case WT_BOOL: return Bool_hash(*(bool *)p);
    case WT_STR: case WT_BYTES: return Str_hash(*(WStr **)p);
    case WT_STRUCT: case WT_SECRET: case WT_BITS: case WT_ENUM: return w_hash_outer(t->hash, p);
    case WT_BOXED: return w_hash_outer(t->hash, *(void **)p);
    default: return 0; /* (): no other type is a key */
  }
}
/* o, a key's body, from part i on: an enum's first part is its tag */
W_TLS_FN uint64_t w_type_hash_k(void *o, int64_t i, uint64_t h, const WType *t) {
  const WCase *c = w_type_case(o, t);
  int64_t first = 0;
  if (t->kind == WT_ENUM || t->kind == WT_BOXED) {
    first = 1;
    if (i <= 0) h = w_hash_mix(h, Int_hash(c - (const WCase *)t->of));
  }
  for (int64_t j = i > first ? i - first : 0; j < c->n; j++) {
    const WType *u = c->parts[j].type;
    void *x = (char *)o + c->parts[j].at;
    uint64_t k;
    if (u->hash) {
      k = w_hash(u->hash, u->kind == WT_BOXED ? *(void **)x : x);
      if (w_hash_susp) { w_hash_wait(t->hash, o, j + first, h); return 0; }
    } else k = w_type_hash(x, u);
    h = w_hash_mix(h, k);
  }
  return h;
}

W_RT bool w_list_has(void *l, void *x, const WType *t) {
  WListAny *a = (WListAny *)l;
  for (int64_t i = 0; i < a->len; i++) if (w_type_eq(w_nth(a->data, i, t->size), x, t)) return true;
  return false;
}
/* A sort of items that are t's, as LIMEN_LIST_SORT's. A comparison is told
   the type and the size with the data. */
typedef struct { char *data; int64_t size; const WType *t; } WSortData;
static int w_type_by(const void *data, int64_t i, int64_t j) {
  const WSortData *d = (const WSortData *)data;
  return w_type_cmp(d->data + i * d->size, d->data + j * d->size, d->t);
}
/* what a t starts with: how far in it is goes to *at, and to *next and *then
   the innermost part that comes after it, NULL if none does */
static const WType *w_type_first(const WType *t, int64_t *at, const WType **next, int64_t *then) {
  while (t->kind == WT_STRUCT && ((const WCase *)t->of)->n > 0) {
    const WCase *c = (const WCase *)t->of;
    if (c->n > 1) { *next = c->parts[1].type; *then = *at + c->parts[1].at; }
    *at += c->parts[0].at;
    t = c->parts[0].type;
  }
  return t;
}
static inline bool w_type_text(const WType *t) { return t->kind == WT_STR || t->kind == WT_BYTES; }
/* how far into a t the text is that LIMEN_LIST_SORT calls TEXT, or -1 */
static int64_t w_type_text_at(const WType *t) {
  const WType *next = NULL, *no = NULL;
  int64_t at = 0, then = 0, on = 0;
  t = w_type_first(t, &at, &next, &then);
  if (w_type_text(t)) return at;
  if (!next || !(t->kind == WT_INT || t->kind == WT_UINT || t->kind == WT_FLOAT || t->kind == WT_FLOAT32 || t->kind == WT_BOOL)) return -1;
  next = w_type_first(next, &then, &no, &on);
  return w_type_text(next) ? then : -1;
}
static uint64_t w_type_lead(void *p, const WType *t) {
  switch (t->kind) {
    case WT_INT: return w_lead_int(w_type_int(p, t));
    case WT_UINT: return (uint64_t)w_type_int(p, t);
    case WT_FLOAT: return w_lead_float(*(double *)p);
    case WT_FLOAT32: return w_lead_float((double)*(float *)p);
    case WT_BOOL: return *(bool *)p;
    case WT_ENUM: return (uint64_t)*(int32_t *)((char *)p + t->tag);
    default: return 0;
  }
}
W_RT void *w_list_sort(void *o, const WElem *e, const WType *t) {
  if (t->kind == WT_INT && t->size == 8) return L_Int_sort((L_Int *)o);
  if (t->kind == WT_STR) return L_Str_sort((L_Str *)o);
  WListAny *l = (WListAny *)o;
  int64_t n = l->len, z = e->size, at = 0;
  uint8_t a_o = 1, b_o = 1;
  WSortItem *a = (WSortItem *)w_raw(w_bytes(n, sizeof *a)); W_CL(a, w_raw_drop);
  WSortItem *b = (WSortItem *)w_raw(w_bytes(n, sizeof *b)); W_CL(b, w_raw_drop);
  const WType *next = NULL;
  int64_t then = 0, text = w_type_text_at(t);
  const WType *f = w_type_first(t, &at, &next, &then);
  for (int64_t i = 0; i < n; i++) { a[i].k = w_type_lead(w_nth(l->data, i, z) + at, f); a[i].i = i; }
  WSortData d = { (char *)l->data, z, t };
  w_sort_items(a, b, n, &d, w_type_by, text < 0 ? NULL : (char *)l->data + text, z);
  free(b);
  b = NULL;
  WListAny *c = w_list_new(n, e);
  for (int64_t i = 0; i < n; i++) w_list_take(c, w_nth(l->data, a[i].i, z), 1, e);
  return c;
}

W_RT void Clo_drop(WClo *c) {
  if (!w_rc_dec(&c->rc)) return;
  if (((WHdr *)c - 1)->kids == (void (*)(void *))c->drop) { w_release(c); return; }  /* captures that hold closures */
  if (c->drop) c->drop(c);
  w_free(c);
}
W_RT void Clo_share(WClo *c) { if (w_rc_share(&c->rc) && c->share) w_share(c, (void (*)(void *))c->share); }
W_RT void Clo_show(WBuf *b, WClo *c, bool top) { (void)c; (void)top; buf_puts(b, "<fn>"); }
/* through w_release (its kids are w_dyn_kids), so a long chain of `dyn`
   values is freed without recursing */
W_RT void Dyn_drop(WDyn *d) { if (w_rc_dec(&d->rc)) w_release(d); }
W_RT void Dyn_share(WDyn *d) { if (w_rc_share(&d->rc)) w_share(d, (void (*)(void *))d->vt->h.share); }
static void w_dyn_show_k(WBuf *b, void *o, int64_t top) { WDyn *d = (WDyn *)o; d->vt->h.show(b, d, top != 0); }
W_RT void Dyn_show(WBuf *b, WDyn *d, bool top) { w_show(b, w_dyn_show_k, d, top); }
W_RT void w_dyn_kids(void *o) { WDyn *d = (WDyn *)o; d->vt->h.drop(d); }
W_RT WDyn *w_dyn_make(void *v, const WElem *e, const WVt *vt) {
  WDyn *d = (WDyn *)w_alloc_k(sizeof(WDyn) + (size_t)e->size, WK_PLAIN);
  d->rc = 1; d->vt = vt;
  memcpy(d + 1, v, (size_t)e->size);
  w_set_kids(d, w_dyn_kids);
  return d;
}
W_RT void w_dyn_own(WDyn **d, const WElem *e) {
  if (w_rc_unique(&(*d)->rc)) return;
  if (e->dup) e->dup(*d + 1);
  WDyn *n = w_dyn_make(*d + 1, e, (*d)->vt);
  Dyn_drop(*d);
  *d = n;
}
W_RT WCap *cap_new(int kind) { WCap *c = (WCap *)w_alloc_k(sizeof(WCap), WK_CAP); memset(c, 0, sizeof *c); c->rc = 1; c->kind = kind; c->fd = -1; return c; }
static void w_sock_close_now(WCap *c);
#ifndef LIMEN_ONE
static void w_uring_last(WCap *c);
#else
#define w_uring_last(c) ((void)0)
#endif
W_RT void Cap_release(WCap *c) { if (c->rv) w_rv_release(c); for (int i = 0; i < c->nhosts; i++) free(c->hosts[i]); free(c->hosts); free(c->at); free(c->root); free(c->alpn); if (c->tls) w_tls_release(c); if (c->client) w_tls_client_drop(c->client); if (c->to) w_udp_to_free(c->to); if (c->train) w_udp_train_free(c->train); if (c->kept) w_kept_drop(c->kept); if (c->child) w_child_drop(c->child); if (c->fd >= 0) { w_uring_last(c); w_sock_release_fd(c->fd); } w_free(c); }
W_RT void Cap_drop(WCap *c) { if (w_rc_dec(&c->rc)) Cap_release(c); }
W_RT void Cap_show(WBuf *b, WCap *c, bool top) {
  (void)top;
  static const char *names[] = { "<Root>", "<Net>", "<Fs>", "<Stdout>", "<Clock>", "<Listen>", "<Listener>", "<Conn>", "<Rand>", "<Stdin>", "<Env>", "<Exec>", "<Foreign>", "<Stderr>", "<Revoker>", "<Signals>", "<UdpConn>", "<UdpListener>", "<UdpPeer>", "<Ui>", "<Faults>", "<Process>" };
  buf_puts(b, names[c->kind]);
}
pthread_mutex_t w_rv_lock = PTHREAD_MUTEX_INITIALIZER;
WCap *w_revocable_socks;
W_RT bool w_rv_off(WRevoke *r) {
  for (; r; r = r->parent) if (__atomic_load_n(&r->off, __ATOMIC_ACQUIRE)) return true;
  return false;
}
W_RT bool w_revoked(WCap *c) { return c->rv && w_rv_off(c->rv); }
/* the kinds that hold a descriptor of their own, closed at revoke */
static bool w_is_sock(WCap *c) { return c->kind == CAP_LISTENER || c->kind == CAP_CONN || c->kind == CAP_UDP_CONN || c->kind == CAP_UDP_LISTENER; }
W_RT bool w_rv_under(WRevoke *r, WRevoke *top) {
  for (; r; r = r->parent) if (r == top) return true;
  return false;
}
W_RT void w_rv_drop(WRevoke *r) {
  while (r && w_rc_dec(&r->rc)) { WRevoke *p = r->parent; free(r); r = p; }
}
W_RT void w_rv_release(WCap *c) {
  if (w_is_sock(c)) {
    pthread_mutex_lock(&w_rv_lock);
    if (c->rprev) c->rprev->rnext = c->rnext; else if (w_revocable_socks == c) w_revocable_socks = c->rnext;
    if (c->rnext) c->rnext->rprev = c->rprev;
    pthread_mutex_unlock(&w_rv_lock);
  }
  w_rv_drop(c->rv);
  c->rv = NULL;
}
/* `to` was made from `from`: it keeps from's switch; a socket is closed at
   once if that switch is already off */
W_RT void w_rv_inherit(WCap *to, WCap *from) {
  if (!from->rv) return;
  w_rc_inc(&from->rv->rc);
  to->rv = from->rv;
  if (!w_is_sock(to)) return;
  pthread_mutex_lock(&w_rv_lock);
  to->rnext = w_revocable_socks;
  if (w_revocable_socks) w_revocable_socks->rprev = to;
  w_revocable_socks = to;
  bool off = w_rv_off(to->rv);
  pthread_mutex_unlock(&w_rv_lock);
  if (off) Cap_sock_close(to);
}
W_RT WCap *Cap_copy_kind(WCap *x) {
  WCap *c = cap_new(x->kind);
  c->hosts = (char **)w_raw(sizeof(char *) * (size_t)(x->nhosts + 1));
  for (int i = 0; i < x->nhosts; i++) c->hosts[i] = w_strdup(x->hosts[i]);
  c->nhosts = x->nhosts;
  c->at = x->at ? w_strdup(x->at) : NULL;
  c->root = x->root ? w_strdup(x->root) : NULL;
  c->ro = x->ro;
  c->named = x->named;
  if (x->client) c->client = w_tls_client_dup(x->client);
  if (x->alpn) { c->alpn = (char *)w_raw((size_t)x->nalpn); memcpy(c->alpn, x->alpn, (size_t)x->nalpn); c->nalpn = x->nalpn; }
  return c;
}
/* A Net like n, with the same grants, whose connections go to the address ip
   (as w_net_addresses gives it) instead of asking what their name resolves
   to: the name is what is granted, and what a certificate is for. */
W_RT WCap *w_net_at(WCap *n, WStr *ip) {
  WCap *c = Cap_copy_kind(n);
  w_rv_inherit(c, n);
  free(c->at);
  bool six = ip->len > 2 && ip->data[0] == '[';
  c->at = w_strndup(ip->data + six, (size_t)ip->len - 2 * (size_t)six);
  return c;
}
/* `x.revocable()`: the copy, and through *revoker its switch */
W_RT WCap *Cap_revocable(WCap *x, WCap **revoker) {
  WRevoke *r = (WRevoke *)w_raw(sizeof(WRevoke));
  /* two holders, the copy and the Revoker; counted atomically (negative),
     since tasks on other threads may hold either */
  r->rc = -2; r->off = 0; r->parent = x->rv;
  if (x->rv) w_rc_inc(&x->rv->rc);
  WCap *c = Cap_copy_kind(x);
  c->rv = r;
  WCap *k = cap_new(CAP_REVOKER);
  k->rv = r;
  *revoker = k;
  return c;
}
W_RT bool Cap_is_revoked(WCap *k) { return w_revoked(k); }
W_RT void Cap_revoke(WCap *k) {
  WRevoke *r = k->rv;
  if (!r || __atomic_exchange_n(&r->off, 1, __ATOMIC_ACQ_REL)) return;
  pthread_mutex_lock(&w_rv_lock);
  for (WCap *c = w_revocable_socks; c; c = c->rnext) if (w_rv_under(c->rv, r)) w_sock_close_now(c);   /* with the lock held: it must not wait */
  pthread_mutex_unlock(&w_rv_lock);
}
char **g_hosts;
int g_nhosts;
char *g_fs_root;
bool g_ui, g_ui_files, g_ui_clip, g_ui_recent;
const WUiHooks *w_ui_hooks;
W_RT bool Cap_ui_allows(WCap *c, WStr *what) {
  (void)c;
  return (g_ui && what->len == 6 && memcmp(what->data, "window", 6) == 0) || (g_ui_files && what->len == 5 && memcmp(what->data, "files", 5) == 0)
         || (g_ui_clip && what->len == 9 && memcmp(what->data, "clipboard", 9) == 0) || (g_ui_recent && what->len == 6 && memcmp(what->data, "recent", 6) == 0);
}
bool g_fs_ro;
static bool g_fs_named;   /* `fs=args` */
#ifndef LIMEN_ONE
static void w_named_open(bool ro, const char *within);
#endif
/* the `folder=NAME=DIR` grants */
static WFolder *g_folders;
static int g_nfolders;
/* the folders the user picked while the program runs, only ever added to */
typedef struct WPick { struct WPick *next; char *dir; } WPick;
static WPick *g_picks;
static WPick *w_picks(void) { return __atomic_load_n(&g_picks, __ATOMIC_ACQUIRE); }
/* The granted directory that `root`, a capability's, is in. */
W_RT const char *w_fs_top(const char *root) {
  if (g_fs_root && w_fs_inside(g_fs_root, root)) return g_fs_root;
  for (int i = 0; i < g_nfolders; i++) if (w_fs_inside(g_folders[i].dir, root)) return g_folders[i].dir;
  for (WPick *p = w_picks(); p; p = p->next) if (w_fs_inside(p->dir, root)) return p->dir;
  return g_fs_root ? g_fs_root : "/";
}
/* `root.folder(name)`: refuses everything when no grant has the name. */
W_RT WCap *Cap_root_folder(WCap *root, WStr *name) {
  (void)root;
  WCap *c = cap_new(CAP_FS);
  c->ro = true;
  for (int i = 0; i < g_nfolders; i++) {
    WFolder *f = &g_folders[i];
    if (strlen(f->name) != (size_t)name->len || memcmp(f->name, name->data, (size_t)name->len) != 0) continue;
    c->root = w_strdup(f->dir);
    c->ro = f->ro;
    break;
  }
  return c;
}
/* `ui.folder(path)`: a folder the user picked, by where it is; refuses
   everything for any other. */
W_RT WCap *Cap_ui_folder(WCap *ui, WStr *path) {
  (void)ui;
  WCap *c = cap_new(CAP_FS);
  c->ro = true;
  for (WPick *p = w_picks(); p; p = p->next) {
    if (strlen(p->dir) != (size_t)path->len || memcmp(p->dir, path->data, (size_t)path->len) != 0) continue;
    c->root = w_strdup(p->dir);
    c->ro = false;
    break;
  }
  return c;
}
char **g_listen;
int g_nlisten;
char **g_env;
int g_nenv;
char **g_exec;
int g_nexec;
char **g_foreign;
int g_nforeign;
bool g_no_sandbox;
#ifndef LIMEN_ONE
/* The user picked `dir`, a real path, in a dialog of the helper's: the program
   may reach it from now on. */
static const char *w_folder_picked(const char *token, const char *dir) {
  static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
  if (g_nexec > 0) return "a folder cannot be picked together with an exec grant";   /* what Exec may start is settled by then */
  const char *why = g_no_sandbox ? NULL : w_sandbox_widen(token);
  if (why) return why;
  pthread_mutex_lock(&mu);
  WPick *p = w_picks();
  while (p && strcmp(p->dir, dir) != 0) p = p->next;
  if (!p) {
    w_fs_top_more(dir);
    if (!g_no_sandbox) w_fs_far_more(dir);
    p = (WPick *)w_raw(sizeof *p);
    p->dir = w_strdup(dir);
    p->next = g_picks;
    __atomic_store_n(&g_picks, p, __ATOMIC_RELEASE);
  }
  pthread_mutex_unlock(&mu);
  return NULL;
}
#endif
char **g_args;
int g_nargs;
uint64_t g_rand_state;
bool g_rand_seeded;

/* An Exec grant, `git` or `git status|remote -v`, as an allowlist entry:
   the program, then a newline before each argument prefix, its words
   separated by single spaces (`git\nstatus\nremote -v`). NULL if malformed:
   an empty prefix, or prefixes for `*`. */
W_RT char *w_exec_entry(const char *g) {
  const char *sp = strchr(g, ' ');
  if (!sp) return w_strdup(g);
  size_t pn = (size_t)(sp - g);
  if (pn == 0 || (pn == 1 && g[0] == '*')) return NULL;
  size_t n = strlen(g);
  char *e = (char *)w_raw(n + 2);
  memcpy(e, g, pn);
  size_t o = pn;
  const char *p = sp + 1;
  for (;;) {
    const char *bar = strchr(p, '|');
    const char *end = bar ? bar : p + strlen(p);
    e[o++] = '\n';
    size_t start = o;
    for (const char *c = p; c < end;) {
      while (c < end && *c == ' ') c++;
      const char *w = c;
      while (c < end && *c != ' ') c++;
      if (c > w) { if (o > start) e[o++] = ' '; memcpy(e + o, w, (size_t)(c - w)); o += (size_t)(c - w); }
    }
    if (o == start || memchr(e + start, '\n', o - start)) { free(e); return NULL; }
    if (!bar) break;
    p = bar + 1;
  }
  e[o] = 0;
  return e;
}

/* whether the grants are the binary's own (w_built_grants): its command
   line then has none */
static bool g_built_in;
W_RT void w_usage(const char *m) {
  if (g_built_in) { fprintf(stderr, "%s%s\n", strncmp(m, "limen: ", 7) == 0 ? "" : "limen: ", m); exit(2); }
  fprintf(stderr, "%s\nusage: PROGRAM [--grant KIND=VALUE]... [--seed N] [--no-sandbox] [-- ARGS...]\n", m);
  exit(2);
}
#ifdef LIMEN_TOOL
static void w_limits_of(const char *var);
/* Built with -DLIMEN_TOOL (dev/compiler-c.sh bin), the program is `limen`
   itself, the compiler written in Limen: it reads every argument as its
   own (root.args()), holds every file, variable, program and host (fs=/,
   env=*, exec=*, net=*: `limen repl` hands on what it is granted) without the operating-system sandbox, and finds the
   working directory in PWD, set here from getcwd. git never stops to ask
   for a password, and LIMEN_BIN names this executable, for the programs
   the MCP server runs. That server sets LIMEN_NEW_SESSION for them: a session of its own puts everything this
   process starts in one process group, which the time limit stops whole. */
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif
static void w_tool_shut(void);
static void w_tool_init(int argc, char **argv) {
  const char *session = getenv("LIMEN_NEW_SESSION");
  if (session && strcmp(session, "1") == 0) {
    unsetenv("LIMEN_NEW_SESSION");
    setsid();
  }
  /* what the compiler itself may use, for text somebody else wrote; not
     for what it starts */
  w_limits_of("LIMEN_LIMIT");
  unsetenv("LIMEN_LIMIT");
  g_args = argv + 1;
  g_nargs = argc - 1;
  /* The CLI may style explicit help written to stdout, and `limen repl`
     edits lines typed at a terminal. */
  setenv("LIMEN_STDOUT_TTY", isatty(STDOUT_FILENO) ? "1" : "0", 1);
  setenv("LIMEN_STDIN_TTY", isatty(STDIN_FILENO) ? "1" : "0", 1);
  char *self = NULL;
#ifdef __APPLE__
  char path[PATH_MAX];
  uint32_t n = sizeof path;
  if (_NSGetExecutablePath(path, &n) == 0) self = realpath(path, NULL);
#else
  self = realpath("/proc/self/exe", NULL);
#endif
  if (!self && argc > 0) self = realpath(argv[0], NULL);
  if (self) { setenv("LIMEN_BIN", self, 1); free(self); }
  w_tool_shut();
  g_no_sandbox = true;
  g_fs_root = w_strdup("/");
  g_env = (char **)w_realloc(g_env, sizeof(char *));
  g_env[g_nenv++] = w_strdup("*");
  g_exec = (char **)w_realloc(g_exec, sizeof(char *));
  g_exec[g_nexec++] = w_exec_entry("*");
  g_hosts = (char **)w_realloc(g_hosts, sizeof(char *));
  g_hosts[g_nhosts++] = w_strdup("*");
  char cwd[PATH_MAX];
  if (getcwd(cwd, sizeof cwd)) setenv("PWD", cwd, 1);
  setenv("GIT_TERMINAL_PROMPT", "0", 1);
}
#endif

#ifndef LIMEN_ONE
/* The ports the entries among grants name, those for UDP or those for TCP,
   into ports: for the sandbox, which cannot tell one host from another */
static WPorts w_grant_ports(char **grants, int n, bool udp, int *ports) {
  WPorts out = { 0, 0, ports };
  for (int i = 0; i < n; i++) {
    char h[512]; int p; bool u;
    if (!parse_entry(grants[i], h, sizeof h, &p, &u) || u != udp) continue;
    if (p < 0) out.any = 1; else ports[out.n++] = p;
  }
  return out;
}
#endif
/* One `--grant KIND=VALUE`. */
static void w_grant(const char *g) {
  if (strncmp(g, "net=", 4) == 0 || strncmp(g, "listen=", 7) == 0) {
    /* refused as the CLI refuses it (package.host_grant_error) */
    const char *v = strchr(g, '=') + 1;
    char why[600];
    if (w_entry_error(v, g[0] == 'l', why, sizeof why)) {
      char m[700];
      snprintf(m, sizeof m, "limen: %.*s grant %s", (int)(v - g - 1), g, why);
      w_usage(m);
    }
  }
  if (strncmp(g, "net=", 4) == 0) {
    g_hosts = (char **)w_realloc(g_hosts, sizeof(char *) * (size_t)(g_nhosts + 1));
    g_hosts[g_nhosts++] = w_strdup(g + 4);
  } else if (strncmp(g, "fs=", 3) == 0) {
    char *v = w_strdup(g + 3);
    size_t n = strlen(v);
    if (n > 3 && strcmp(v + n - 3, ":ro") == 0) { v[n - 3] = 0; g_fs_ro = true; }
    /* one fs grant, the last; the files are opened once the arguments are known */
    g_fs_named = strcmp(v, "args") == 0;
    if (g_fs_named) { free(v); g_fs_root = NULL; return; }
    char *r = realpath(v, NULL);
    struct stat st;
    if (!r || stat(r, &st) != 0 || !S_ISDIR(st.st_mode)) w_usage("fs grant: no such directory");
    free(v);
    g_fs_root = r;
  } else if (strncmp(g, "folder=", 7) == 0) {
    const char *eq = strchr(g + 7, '=');
    if (!eq || eq == g + 7) w_usage("folder grant: write folder=NAME=DIR, or folder=NAME=DIR:ro");
    WFolder f = { w_strndup(g + 7, (size_t)(eq - g - 7)), NULL, 0 };
    for (int k = 0; k < g_nfolders; k++) if (strcmp(g_folders[k].name, f.name) == 0) w_usage("folder grant: two have the same name");
    char *v = w_strdup(eq + 1);
    size_t n = strlen(v);
    if (n > 3 && strcmp(v + n - 3, ":ro") == 0) { v[n - 3] = 0; f.ro = 1; }
    f.dir = realpath(v, NULL);
    struct stat st;
    if (!f.dir || stat(f.dir, &st) != 0 || !S_ISDIR(st.st_mode)) w_usage("folder grant: no such directory");
    free(v);
    g_folders = (WFolder *)w_realloc(g_folders, sizeof(WFolder) * (size_t)(g_nfolders + 1));
    g_folders[g_nfolders++] = f;
    w_fs_top_more(f.dir);
  } else if (strncmp(g, "env=", 4) == 0) {
    g_env = (char **)w_realloc(g_env, sizeof(char *) * (size_t)(g_nenv + 1));
    g_env[g_nenv++] = w_strdup(g + 4);
  } else if (strncmp(g, "exec=", 5) == 0) {
    g_exec = (char **)w_realloc(g_exec, sizeof(char *) * (size_t)(g_nexec + 1));
    g_exec[g_nexec] = w_exec_entry(g + 5);
    if (!g_exec[g_nexec++]) w_usage("exec grant: write PROGRAM, or PROGRAM ARGS|ARGS... with no empty prefix and not for *");
  } else if (strncmp(g, "foreign=", 8) == 0) {
    /* one library, or several separated by commas: foreign=z,sqlite3 */
    for (const char *p = g + 8;;) {
      const char *comma = strchr(p, ',');
      size_t n = comma ? (size_t)(comma - p) : strlen(p);
      if (n == 0) w_usage("foreign grant: name C libraries, as in foreign=z or foreign=z,sqlite3");
      g_foreign = (char **)w_realloc(g_foreign, sizeof(char *) * (size_t)(g_nforeign + 1));
      g_foreign[g_nforeign++] = w_strndup(p, n);
      if (!comma) break;
      p = comma + 1;
    }
  } else if (strncmp(g, "listen=", 7) == 0) {
    g_listen = (char **)w_realloc(g_listen, sizeof(char *) * (size_t)(g_nlisten + 1));
    g_listen[g_nlisten++] = w_strdup(g + 7);
  } else if (strcmp(g, "ui=window") == 0) {
    g_ui = true;
  } else if (strcmp(g, "ui=files") == 0) {
    g_ui_files = true;
  } else if (strcmp(g, "ui=clipboard") == 0) {
    g_ui_clip = true;
  } else if (strcmp(g, "ui=recent") == 0) {
    g_ui_files = g_ui_recent = true;
  } else if (strncmp(g, "ui=", 3) == 0) {
    w_usage("ui grant: write ui=window, ui=files, ui=recent or ui=clipboard");
  } else w_usage("unknown grant");
}
#ifndef LIMEN_ONE
/* ---------- limits ----------
   `--limit KIND=VALUE` stops the program when it uses more than it was given.
   Tasks, output and what is written to disk are counted here, before each
   takes effect, so they are exact. Time and memory are looked at every few
   milliseconds by a thread of its own, which nothing in Limen can reach. */
enum { W_LIM_TASKS, W_LIM_OUTPUT, W_LIM_DISK, W_LIM_COUNTED, W_LIM_MEMORY = W_LIM_COUNTED, W_LIM_TIME, W_LIM_N };
static const char *const w_lim_name[W_LIM_N] = { "tasks", "output", "disk", "memory", "time" };
static const char *const w_lim_text[W_LIM_N] = { "had more tasks at a time than %s", "wrote more than %s of output", "wrote more than %s to files", "used more than %s of memory", "ran for more than %s" };
static int64_t w_lim_max[W_LIM_N] = { -1, -1, -1, -1, -1 }, w_lim_used[W_LIM_COUNTED];
static char *w_lim_said[W_LIM_N];
/* The fields of root that `--without` takes from the program */
static const char *const w_without_name[] = { "stdout", "stderr", "stdin", "clock", "rand", "signals" };
static unsigned w_without;
#define W_LIM_STATUS 124   /* as timeout(1) ends */
/* The program has used up limit k. What it printed so far is written, unless
   whoever reads it takes more than a second. */
__attribute__((noreturn, cold, noinline)) static void w_lim_end(const char *m) {
  static int once;
  if (__atomic_exchange_n(&once, 1, __ATOMIC_SEQ_CST)) for (;;) pause();
  signal(SIGALRM, SIG_DFL);
  sigset_t set; sigemptyset(&set); sigaddset(&set, SIGALRM);
  pthread_sigmask(SIG_UNBLOCK, &set, NULL);
  alarm(1);
  if (ftrylockfile(stdout) == 0) fflush(stdout);   /* the lock is recursive */
  ssize_t w = write(2, m, strlen(m)); (void)w;
  _exit(W_LIM_STATUS);
}
__attribute__((noreturn, cold, noinline)) static void w_lim_stop(int k) {
  char m[256], why[120];
  snprintf(why, sizeof why, w_lim_text[k], w_lim_said[k]);
  snprintf(m, sizeof m, "limen: stopped: the program %s (--limit %s=%s)\n", why, w_lim_name[k], w_lim_said[k]);
  w_lim_end(m);
}
/* root.FIELD, asked for: the program ends when it was to be without it */
static void w_lim_field(const char *f) {
  for (int i = 0; i < 6; i++) if ((w_without >> i & 1) && strcmp(f, w_without_name[i]) == 0) {
    char m[160];
    snprintf(m, sizeof m, "limen: stopped: the program asked for root.%s (--without %s)\n", f, f);
    w_lim_end(m);
  }
}
static void w_leave_out(const char *l) {
  char *t = w_strdup(l), *save = NULL;
  int any = 0;
  for (char *e = strtok_r(t, ",", &save); e; e = strtok_r(NULL, ",", &save)) {
    int i = 0;
    while (i < 6 && strcmp(e, w_without_name[i]) != 0) i++;
    if (i == 6) w_usage("without: name some of stdout, stderr, stdin, clock, rand and signals");
    w_without |= 1u << i; any = 1;
  }
  free(t);
  if (!any) w_usage("without: name some of stdout, stderr, stdin, clock, rand and signals");
}
/* n more of counted limit k; negative gives back */
static inline void w_lim_use(int k, int64_t n) {
  if (__builtin_expect(w_lim_max[k] < 0, 1)) return;
  if (__atomic_add_fetch(&w_lim_used[k], n, __ATOMIC_RELAXED) > w_lim_max[k]) w_lim_stop(k);
}
static void w_lim_disk(int64_t n) { w_lim_use(W_LIM_DISK, n); }
static void w_limit(const char *l) {
  static const struct { const char *s; int64_t n; } size[] = { { "KB", 1024 }, { "MB", 1024 * 1024 }, { "GB", 1024 * 1024 * 1024 } }, span[] = { { "ms", 1 }, { "s", 1000 }, { "m", 60000 } };
  const char *eq = strchr(l, '=');
  if (strncmp(l, "without=", 8) == 0) { w_leave_out(l + 8); return; }
  for (int k = 0; eq && k < W_LIM_N; k++) {
    if (strlen(w_lim_name[k]) != (size_t)(eq - l) || strncmp(l, w_lim_name[k], (size_t)(eq - l)) != 0) continue;
    char *end;
    errno = 0;
    long long v = eq[1] >= '0' && eq[1] <= '9' ? strtoll(eq + 1, &end, 10) : -1;
    int64_t by = 0;
    if (v >= 0 && errno == 0) {
      if (k == W_LIM_TASKS) by = *end ? 0 : 1;
      else for (int i = 0; i < 3; i++) if (strcmp(end, k == W_LIM_TIME ? span[i].s : size[i].s) == 0) by = k == W_LIM_TIME ? span[i].n : size[i].n;
    }
    if (by == 0 || v > INT64_MAX / 4 / by) break;
    /* the lowest of several holds */
    if (w_lim_max[k] < 0 || v * by < w_lim_max[k]) { w_lim_max[k] = v * by; w_lim_said[k] = w_strdup(eq + 1); }
    return;
  }
  w_usage("limit: write memory=256MB, time=10s, tasks=1000, output=1MB or disk=10MB");
}
/* The limits in a variable, with commas between. */
static void w_limits_of(const char *var) {
  const char *own = getenv(var);
  if (!own) return;
  char *l = w_strdup(own), *save = NULL;
  for (char *e = strtok_r(l, ",", &save); e; e = strtok_r(NULL, ",", &save)) w_limit(e);
  free(l);
}
#ifdef __APPLE__
#include <mach/mach.h>
#endif
/* What the process holds in memory, swapped or compressed parts and page
   tables too. fd: /proc/self/status, opened before the sandbox. */
static int64_t w_lim_memory(int fd) {
#ifdef __APPLE__
  (void)fd;
  task_vm_info_data_t info;
  mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
  return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &n) == KERN_SUCCESS ? (int64_t)info.phys_footprint : -1;
#else
  char b[4096];
  ssize_t n = pread(fd, b, sizeof b - 1, 0);
  if (n <= 0) return -1;
  b[n] = 0;
  int64_t kb = 0;
  static const char *const parts[] = { "\nVmRSS:", "\nVmPTE:", "\nVmSwap:" };
  for (int i = 0; i < 3; i++) { char *at = strstr(b, parts[i]); if (at) kb += strtoll(at + strlen(parts[i]), NULL, 10); else if (i == 0) return -1; }
  return kb * 1024;
#endif
}
static int w_lim_fd = -1;
static struct timespec w_lim_t0;
static void *w_lim_watch(void *arg) {
  (void)arg;
  for (;;) {
    int64_t wait = 2;
    if (w_lim_max[W_LIM_TIME] >= 0) {
      struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
      int64_t left = w_lim_max[W_LIM_TIME] - ((int64_t)(t.tv_sec - w_lim_t0.tv_sec) * 1000 + (t.tv_nsec - w_lim_t0.tv_nsec) / 1000000);
      if (left <= 0) w_lim_stop(W_LIM_TIME);
      if (w_lim_max[W_LIM_MEMORY] < 0 || left < wait) wait = left;
    }
    if (w_lim_max[W_LIM_MEMORY] >= 0) {
      int64_t m = w_lim_memory(w_lim_fd);
      if (m < 0 || m > w_lim_max[W_LIM_MEMORY]) w_lim_stop(W_LIM_MEMORY);
    }
    struct timespec s = { (time_t)(wait / 1000), (long)(wait % 1000) * 1000000 };
    nanosleep(&s, NULL);
  }
  return NULL;
}
/* before the sandbox shuts */
static void w_lim_ready(void) {
  clock_gettime(CLOCK_MONOTONIC, &w_lim_t0);
  bool any = false;
  for (int k = 0; k < W_LIM_N; k++) any = any || w_lim_max[k] >= 0;
  if (!any) return;
  if (w_lim_max[W_LIM_DISK] >= 0) w_fs_charge = w_lim_disk;
#ifdef __linux__
  if (w_lim_max[W_LIM_MEMORY] >= 0) {
    if ((w_lim_fd = open("/proc/self/status", O_RDONLY | O_CLOEXEC)) < 0 || w_lim_memory(w_lim_fd) < 0) w_usage("limit: memory cannot be measured here (/proc is not there)");
    /* should the machine run out all the same, this is what the system stops */
    int fd = open("/proc/self/oom_score_adj", O_WRONLY | O_CLOEXEC);
    if (fd >= 0) { ssize_t k = write(fd, "1000", 4); (void)k; close(fd); }
  }
#endif
  struct rlimit none = { 0, 0 };
  setrlimit(RLIMIT_CORE, &none);
}
static void w_lim_start(void) {
  if (w_lim_max[W_LIM_TIME] < 0 && w_lim_max[W_LIM_MEMORY] < 0) return;
  pthread_t th;
  sigset_t all, old;
  sigfillset(&all);
  pthread_sigmask(SIG_SETMASK, &all, &old);
  if (pthread_create(&th, NULL, w_lim_watch, NULL) != 0) { fputs("limen: cannot start a thread\n", stderr); exit(1); }
  pthread_sigmask(SIG_SETMASK, &old, NULL);
  pthread_detach(th);
}
#endif
#ifndef LIMEN_ONE
/* ---------- the grants in the binary ----------
   `limen build --grant KIND=VALUE` writes the grants here, one a line, into
   the program it has linked (selfhost/builtin.lmn finds the place by its
   first 16 bytes, and `limen caps PROGRAM` reads it). Such a program has
   those, and its whole command line is its own: `--grant` in it is an
   argument like any other. LIMEN_GRANTS, for whoever runs it, takes grants
   away and never adds one, and LIMEN_LIMIT makes limits lower. Empty in every other program. */
#define W_BUILT_IN_MAX 2032
__attribute__((used, aligned(16))) static const volatile char w_built_in[16 + W_BUILT_IN_MAX] = "\177LIMEN\177GRANTS\177\n";
static bool w_host_covers(const char *g, const char *host);
/* What two entries of a `net` or a `listen` grant both permit, as an entry
   (free it), or NULL for nothing: `*.svc` and `*:443` share `*.svc:443`. */
static char *w_entry_shared(const char *a, const char *b) {
  char ha[512], hb[512], port[16] = ""; int pa, pb; bool ua, ub;
  if (!parse_entry(a, ha, sizeof ha, &pa, &ua) || !parse_entry(b, hb, sizeof hb, &pb, &ub) || ua != ub) return NULL;
  const char *host = w_host_covers(ha, hb) ? hb : w_host_covers(hb, ha) ? ha : NULL;
  if (!host || (pa >= 0 && pb >= 0 && pa != pb)) return NULL;
  if (pa >= 0 || pb >= 0) snprintf(port, sizeof port, ":%d", pa >= 0 ? pa : pb);
  size_t n = strlen(host) + strlen(port) + 5;
  char *e = (char *)w_raw(n);
  snprintf(e, n, "%s%s%s", host, port, ua ? "/udp" : "");
  return e;
}
/* whether entry `a` permits all of what `b` does */
static bool w_entry_covers(const char *a, const char *b) {
  char ha[512], hb[512]; int pa, pb; bool ua, ub;
  return parse_entry(a, ha, sizeof ha, &pa, &ua) && parse_entry(b, hb, sizeof hb, &pb, &ub) && ua == ub && w_host_covers(ha, hb) && (pa < 0 || pa == pb);
}
/* whether what grant `a` permits holds all of what `b` does; `a` may be a kind alone */
static bool w_grant_covers(const char *a, const char *b) {
  if (strcmp(a, b) == 0) return true;
  const char *ea = strchr(a, '='), *eb = strchr(b, '=');
  if (!eb) return false;
  if (!ea) return strlen(a) == (size_t)(eb - b) && strncmp(a, b, strlen(a)) == 0;
  if (ea - a != eb - b || strncmp(a, b, (size_t)(ea - a)) != 0) return false;
  size_t k = (size_t)(ea - a);
#define IS(s) (k == strlen(s) && strncmp(a, s, k) == 0)
  if (IS("net") || IS("listen")) return w_entry_covers(ea + 1, eb + 1);
  if (IS("env")) return strcmp(ea + 1, "*") == 0;
  if (IS("exec")) return strcmp(ea + 1, "*") == 0 || (!strchr(ea + 1, ' ') && strncmp(ea + 1, eb + 1, strlen(ea + 1)) == 0 && eb[1 + strlen(ea + 1)] == ' ');
  if (IS("fs") || IS("folder")) {
    /* the same with `:ro`, or without it on both */
    size_t na = strlen(a), nb = strlen(b);
    return nb == na + 3 && strcmp(b + na, ":ro") == 0 && strncmp(a, b, na) == 0;
  }
#undef IS
  return false;
}
/* The directory of a grant `fs=DIR` or `fs=DIR:ro`, or NULL */
static char *w_grant_dir(const char *g, bool *ro) {
  if (strncmp(g, "fs=", 3) != 0) return NULL;
  char *v = w_strdup(g + 3);
  size_t n = strlen(v);
  *ro = n > 3 && strcmp(v + n - 3, ":ro") == 0;
  if (*ro) v[n - 3] = 0;
  char *r = strcmp(v, "args") == 0 ? NULL : realpath(v, NULL);
  free(v);
  return r;
}
/* Take the grants in the binary; false when it has none. `*within` is the
   directory LIMEN_GRANTS keeps the files of `fs=args` to, if any. */
static bool w_built_grants(char **within) {
  char text[W_BUILT_IN_MAX + 1];
  for (int i = 0; i < W_BUILT_IN_MAX; i++) text[i] = w_built_in[16 + i];
  text[W_BUILT_IN_MAX] = 0;
  if (!text[0]) return false;
  g_built_in = true;
  const char *only = getenv("LIMEN_GRANTS");
  char *keep = only ? w_strdup(only) : NULL, *save = NULL;
  const char *kept[256]; int nk = 0;
  for (char *e = keep ? strtok_r(keep, ",", &save) : NULL; e; e = strtok_r(NULL, ",", &save)) {
    if (nk == 256) w_usage("LIMEN_GRANTS: too many grants");
    kept[nk++] = e;
  }
  char *lines = NULL;
  for (char *g = strtok_r(text, "\n", &lines); g; g = strtok_r(NULL, "\n", &lines)) {
    if (strcmp(g, "none") == 0) continue;
    if (strncmp(g, "limit:", 6) == 0) { w_limit(g + 6); continue; }
    if (!only) { w_grant(g); continue; }
    bool whole = false, args = strcmp(g, "fs=args") == 0 || strcmp(g, "fs=args:ro") == 0;
    for (int i = 0; i < nk; i++) whole = whole || w_grant_covers(kept[i], g);
    if (whole) { w_grant(g); continue; }
    for (int i = 0; i < nk; i++) {
      bool ro, mine;
      char *dir = w_grant_dir(kept[i], &ro);
      if (dir && args) {
        if (*within) w_usage("LIMEN_GRANTS: fs takes one directory");
        *within = dir;
        w_grant(ro ? "fs=args:ro" : g);
        continue;
      }
      char *own = dir ? w_grant_dir(g, &mine) : NULL;
      /* the same directory or one that holds it, by another name or read-only */
      if (own && w_fs_inside(dir, own)) { w_grant(g); g_fs_ro = g_fs_ro || ro; }
      else if (strchr(kept[i], '=') && w_grant_covers(g, kept[i])) w_grant(kept[i]);
      else {
        /* neither holds the other, and yet they may have something in common */
        size_t k = strncmp(g, "net=", 4) == 0 ? 4 : strncmp(g, "listen=", 7) == 0 ? 7 : 0;
        char *both = k > 0 && strncmp(kept[i], g, k) == 0 ? w_entry_shared(g + k, kept[i] + k) : NULL;
        if (both) {
          char m[600];
          snprintf(m, sizeof m, "%.*s%s", (int)k, g, both);
          w_grant(m);
          free(both);
        }
      }
      free(dir); free(own);
    }
  }
  free(keep);
  w_limits_of("LIMEN_LIMIT");
  return true;
}
#endif
#if defined(__linux__) && !defined(LIMEN_ONE) && defined(__has_include)
#if __has_include(<linux/io_uring.h>)
#include <linux/io_uring.h>
#if defined(IORING_SETUP_R_DISABLED) && defined(__NR_io_uring_register)
#define W_UR   /* answers sent in batches, see w_uring_queue */
static void w_uring_init(void);
#endif
#endif
#endif
#ifndef LIMEN_ONE
/* Restrict the process to the grants (limen_sandbox.h). `becomes`: the one
   program it then replaces itself with, or NULL */
static void w_shut_in(const char *becomes) {
  int *ports = (int *)w_raw(sizeof(int) * (size_t)(2 * (g_nhosts + g_nlisten) + 1));
  WPorts tcp_out = w_grant_ports(g_hosts, g_nhosts, false, ports), udp_out = w_grant_ports(g_hosts, g_nhosts, true, ports + g_nhosts);
  WPorts tcp_in = w_grant_ports(g_listen, g_nlisten, false, ports + 2 * g_nhosts), udp_in = w_grant_ports(g_listen, g_nlisten, true, ports + 2 * g_nhosts + g_nlisten);
  /* a program that Exec starts is in the same sandbox, and reaches hosts
     of its own (`aws eks get-token`) */
  if (g_nexec > 0) tcp_out.any = tcp_in.any = 1;
  /* a listener answers whoever it heard from */
  if (udp_in.any || udp_in.n > 0) udp_out.any = 1;
  /* the programs Exec may start, for the sandbox: each entry's name */
  WBuf pb; buf_init(&pb);
  for (int i = 0; i < g_nexec; i++) {
    const char *nl = strchr(g_exec[i], '\n');
    if (i > 0) buf_puts(&pb, "\n");
    buf_putn(&pb, g_exec[i], nl ? (int64_t)(nl - g_exec[i]) : (int64_t)strlen(g_exec[i]));
  }
  buf_putn(&pb, "", 1);
  WSandboxSpec sb = { g_fs_root, g_fs_root ? (int)g_fs_ro : 0, g_nhosts > 0 || g_nlisten > 0, g_nexec > 0, pb.p, tcp_out, tcp_in, udp_out, udp_in, g_ui && w_ui_hooks, g_folders, g_nfolders, g_ui_files && w_ui_hooks && g_nexec == 0, becomes };
  char err[512];
  if (w_sandbox_enter(&sb, err, sizeof err) < 0) {
    fprintf(stderr, g_built_in ? "limen: %s\n" : "limen: %s (run with --no-sandbox to go without it)\n", err);
    exit(1);
  }
#if defined(__linux__) && !defined(LIMEN_TOOL) && !defined(LIMEN_VM)
  /* only C code can reach what the kernel leaves open: Limen's own checks
     hold on every kernel */
  if (g_nforeign > 0 && w_sandbox_gaps(&sb, err, sizeof err)) fprintf(stderr, "limen: warning: this kernel does not hold C code to every grant: it can %s\n", err);
#endif
  free(pb.p);
  free(ports);
}
#endif
#ifdef LIMEN_TOOL
/* LIMEN_SHUT has the compiler itself in the sandbox, for text somebody else
   wrote (`limen mcp`): one a line, `read=PATH` and `write=PATH`, `exec` for
   starting programs, `become=PROGRAM` for the one it replaces itself with,
   and grants as `--grant` takes them. Only the kernel holds it to them, and
   what it starts: Limen's own checks come after, with all of it granted. */
static void w_tool_shut(void) {
  const char *given = getenv("LIMEN_SHUT");
  if (!given) return;
  char *text = w_strdup(given), *save = NULL, *becomes = NULL;
  unsetenv("LIMEN_SHUT");
  WFolder *dirs = NULL; int n = 0;
  for (char *l = strtok_r(text, "\n", &save); l; l = strtok_r(NULL, "\n", &save)) {
    bool ro = strncmp(l, "read=", 5) == 0;
    if (ro || strncmp(l, "write=", 6) == 0) {
      char *dir = realpath(strchr(l, '=') + 1, NULL);
      if (!dir) continue;   /* what is not there cannot be read either */
      dirs = (WFolder *)w_realloc(dirs, sizeof(WFolder) * (size_t)(n + 1));
      dirs[n++] = (WFolder){ NULL, dir, ro };
    } else if (strcmp(l, "exec") == 0) w_grant("exec=*");
    else if (strncmp(l, "become=", 7) == 0) becomes = w_strdup(l + 7);
    else w_grant(l);
  }
  g_folders = (WFolder *)w_realloc(g_folders, sizeof(WFolder) * (size_t)(g_nfolders + n + 1));
  if (n) memcpy(g_folders + g_nfolders, dirs, sizeof(WFolder) * (size_t)n);
  g_nfolders += n;
  w_shut_in(becomes);
  for (int i = 0; i < n; i++) free(dirs[i].dir);
  free(dirs); free(becomes); free(text);
  g_nfolders = g_nexec = g_nhosts = g_nlisten = g_nenv = 0;
  g_fs_ro = false;
}
#endif
W_RT void w_init(int argc, char **argv) {
#if LIMEN_IOS
  g_no_sandbox = true;   /* iOS shuts in every app itself, and has no profiles for one's own */
#endif
#ifndef LIMEN_ONE   /* WebAssembly has no sockets, no descriptor limit and no sandbox to enter */
  if (w_ui_hooks && argc > 0 && strncmp(argv[0], W_UI_HELP, strlen(W_UI_HELP)) == 0) w_ui_hooks->help(argv[0], w_fs_far_allow);
  /* nobody starts an app with arguments: its Info.plist has its grants */
  if (w_ui_hooks && w_ui_hooks->args) {
    char **own = w_ui_hooks->args(&argc, argv);
    g_built_in = own != argv;
    argv = own;
  }
  signal(SIGPIPE, SIG_IGN);   /* a peer closing a socket is an error value, not a crash */
  {
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) == 0) {
      rlim_t want = rl.rlim_max < (rlim_t)65536 ? rl.rlim_max : (rlim_t)65536;
      if (rl.rlim_cur < want) { rl.rlim_cur = want; setrlimit(RLIMIT_NOFILE, &rl); }
    }
  }
#endif
  w_seed_hash();
#ifdef LIMEN_TOOL
  w_tool_init(argc, argv);
  argc = 0;
#endif
#ifndef LIMEN_ONE
  char *within = NULL;
  if (argc > 0 && w_built_grants(&within)) {
    g_args = argv + 1;
    g_nargs = argc - 1;
    argc = 0;
  }
#endif
  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--") == 0) { g_args = argv + i + 1; g_nargs = argc - i - 1; break; }
    if (strcmp(argv[i], "--seed") == 0 && i + 1 < argc) { g_rand_state = (uint64_t)strtoll(argv[++i], NULL, 10); g_rand_seeded = true; continue; }
    if (strcmp(argv[i], "--no-sandbox") == 0) { g_no_sandbox = true; continue; }
#ifndef LIMEN_ONE
    if (strcmp(argv[i], "--limit") == 0 && i + 1 < argc) { w_limit(argv[++i]); continue; }
    if (strcmp(argv[i], "--without") == 0 && i + 1 < argc) { w_leave_out(argv[++i]); continue; }
#endif
    if (strcmp(argv[i], "--grant") != 0 || i + 1 >= argc) w_usage("unknown argument");
    w_grant(argv[++i]);
  }
  /* restrict the whole process to the grants (limen_sandbox.h), before any
     thread starts; --no-sandbox turns it off, for debugging */
#ifndef LIMEN_ONE
  if (g_fs_named) w_named_open(g_fs_ro, within);
  free(within);
  w_lim_ready();
  if (g_ui_files && w_ui_hooks) {
    int far = g_no_sandbox || g_nexec > 0 ? -1 : w_fs_far_open();
    w_ui_hooks->files(w_folder_picked, far, g_ui_recent);
    if (far >= 0) close(far);
  }
  if (g_ui && w_ui_hooks) w_ui_hooks->connect(!g_no_sandbox);   /* the display, which the sandbox puts out of reach */
#ifdef W_UR
  w_uring_init();   /* before the sandbox, which refuses new rings */
#endif
  if (!g_no_sandbox) w_shut_in(NULL);
  w_lim_start();
#endif
}
W_RT WCap *w_root(void) { return cap_new(CAP_ROOT); }
static void w_vfs_start(void);
/* A test that is skipped while nothing it is made of changes (`limen test`,
   selfhost/unchanged.lmn) has to come out the same every time it runs. `PROGRAM
   alone N` runs test N and then says `limen: alone` on stderr if it passed
   and had nothing but itself to go by: what could make another run of it
   come out otherwise says so here (w_from_outside) as it is used. That is a
   capability that is neither in memory nor seeded, tasks on more threads
   than one, the system's random numbers and time zones, OpenSSL, SQLite,
   and what the process itself uses. */
static int w_alone, w_outside;
W_RT void w_from_outside(void) { __atomic_store_n(&w_outside, 1, __ATOMIC_RELAXED); }
W_RT int w_alone_arg(int argc, char **argv) { return w_alone = argc > 1 && strcmp(argv[1], "alone") == 0; }
W_RT void w_alone_say(void) {
  if (w_alone && !__atomic_load_n(&w_outside, __ATOMIC_RELAXED)) fputs("limen: alone\n", stderr);
}
static bool w_field_alone(const char *f) {
  return strncmp(f, "virtual ", 8) == 0 || strcmp(f, "faults") == 0 || (strcmp(f, "rand") == 0 && g_rand_seeded) || (strcmp(f, "clock") == 0 && w_virtual);
}
W_RT WCap *Cap_root_field(WCap *root, const char *f) {
  (void)root;
  if (w_alone && !w_field_alone(f)) w_from_outside();
#ifndef LIMEN_ONE
  if (__builtin_expect(w_without != 0, 0)) w_lim_field(f);
#endif
  /* a test's `virtual Fs`: files in memory (w_vfs_on) */
  if (strcmp(f, "virtual fs") == 0) {
    WCap *c = cap_new(CAP_FS);
    c->root = w_strdup("/");
    w_vfs_start();
    return c;
  }
#ifndef LIMEN_ONE
  /* a test's `virtual Net` and `virtual Listen`: every address of a network
     of its own (w_mem_net). A test has no other Net or Listen, so all of
     its connections are on it. */
  if (strcmp(f, "virtual net") == 0 || strcmp(f, "virtual listen") == 0) {
    WCap *c = cap_new(f[8] == 'n' ? CAP_NET : CAP_LISTEN);
    c->hosts = (char **)w_raw(sizeof(char *) * 2);
    c->hosts[0] = w_strdup("*"); c->hosts[1] = w_strdup("*/udp");
    c->nhosts = 2;
    w_mem_net = true;
    return c;
  }
#endif
  if (strcmp(f, "net") == 0) {
    WCap *c = cap_new(CAP_NET);
    c->hosts = (char **)w_raw(sizeof(char *) * (size_t)(g_nhosts + 1));
    for (int i = 0; i < g_nhosts; i++) c->hosts[i] = w_strdup(g_hosts[i]);
    c->nhosts = g_nhosts;
    return c;
  }
  if (strcmp(f, "fs") == 0) {
    WCap *c = cap_new(CAP_FS);
    c->root = g_fs_root ? w_strdup(g_fs_root) : NULL;
    c->named = g_fs_named;
    c->ro = g_fs_root || g_fs_named ? g_fs_ro : true;
    return c;
  }
  if (strcmp(f, "stdout") == 0) return cap_new(CAP_STDOUT);
  if (strcmp(f, "stderr") == 0) return cap_new(CAP_STDERR);
  if (strcmp(f, "listen") == 0) {
    WCap *c = cap_new(CAP_LISTEN);
    c->hosts = (char **)w_raw(sizeof(char *) * (size_t)(g_nlisten + 1));
    for (int i = 0; i < g_nlisten; i++) c->hosts[i] = w_strdup(g_listen[i]);
    c->nhosts = g_nlisten;
    return c;
  }
  if (strcmp(f, "exec") == 0) {
    WCap *c = cap_new(CAP_EXEC);
    c->hosts = (char **)w_raw(sizeof(char *) * (size_t)(g_nexec + 1));
    for (int i = 0; i < g_nexec; i++) c->hosts[i] = w_strdup(g_exec[i]);
    c->nhosts = g_nexec;
    return c;
  }
  if (strcmp(f, "foreign") == 0) {
    WCap *c = cap_new(CAP_FOREIGN);
    c->hosts = (char **)w_raw(sizeof(char *) * (size_t)(g_nforeign + 1));
    for (int i = 0; i < g_nforeign; i++) c->hosts[i] = w_strdup(g_foreign[i]);
    c->nhosts = g_nforeign;
    return c;
  }
  if (strcmp(f, "rand") == 0) return cap_new(CAP_RAND);
  if (strcmp(f, "faults") == 0) return cap_new(CAP_FAULTS);   /* only a test asks: Root has no such field */
  if (strcmp(f, "stdin") == 0) return cap_new(CAP_STDIN);
  if (strcmp(f, "ui") == 0) return cap_new(CAP_UI);
  if (strcmp(f, "signals") == 0) return cap_new(CAP_SIGNALS);
  if (strcmp(f, "env") == 0) {
    WCap *c = cap_new(CAP_ENV);
    c->hosts = (char **)w_raw(sizeof(char *) * (size_t)(g_nenv + 1));
    for (int i = 0; i < g_nenv; i++) c->hosts[i] = w_strdup(g_env[i]);
    c->nhosts = g_nenv;
    return c;
  }
  /* every timed wait names the clock, on every processor: one that is never
     counted costs them nothing */
  static WCap clock = { .kind = CAP_CLOCK, .fd = -1 };
  return &clock;
}
W_RT uint64_t w_rand_next(void) { W_ORD(return w_ord_rand()); return lc_mix64(__atomic_add_fetch(&g_rand_state, LC_GOLDEN, __ATOMIC_RELAXED)); }
/* `n` bytes from the operating system's secure generator. */
W_RT void w_os_random(unsigned char *p, int64_t n, const char *where) {
  W_ORD(for (int64_t i = 0; i < n; i++) p[i] = (unsigned char)(w_ord_rand() >> 32); return);
  w_from_outside();
  if (lc_os_random(p, (size_t)n) != 0) w_panic_c("rand: cannot read the system's secure random generator", where);
}
__thread unsigned char w_rand_buf[W_RAND_BUF];
__thread int w_rand_left;
W_TLS_FN uint64_t w_rand_u64(const char *where) {
  if (g_rand_seeded) return w_rand_next();
  W_ORD(return w_ord_rand());
  if (w_rand_left < 8) { w_os_random(w_rand_buf, W_RAND_BUF, where); w_rand_left = W_RAND_BUF; }
  uint64_t z;
  memcpy(&z, w_rand_buf + (W_RAND_BUF - w_rand_left), 8);
  w_rand_left -= 8;
  return z;
}
W_RT int64_t Cap_rand_int(int64_t lo, int64_t hi, const char *where) {
  if (hi <= lo) {
    char m[96];
    snprintf(m, sizeof m, "rand.int: empty range %lld..%lld", (long long)lo, (long long)hi);
    w_panic_c(m, where);
  }
  uint64_t span = (uint64_t)hi - (uint64_t)lo;
  if (g_rand_seeded) return (int64_t)((uint64_t)lo + w_rand_next() % span);
  /* the draws below 2^64 mod span would make the low values likelier */
  uint64_t skip = lc_rand_skip(span), z;
  do z = w_rand_u64(where); while (z < skip);
  return (int64_t)((uint64_t)lo + z % span);
}
W_RT double Cap_rand_float(void) { return lc_rand_unit(w_rand_u64("rand.float")); }
/* Rand.bytes: `n` bytes from the operating system's secure generator, for
   keys, tokens and UUIDs. With --seed they come from splitmix64 instead, so
   a seeded run repeats: each output gives eight bytes, low byte first, the
   last output's unused bytes dropped, as in the interpreter. */
W_RT WStr *Cap_rand_bytes(int64_t n, const char *where) {
  if (n < 0) { char m[96]; snprintf(m, sizeof m, "rand.bytes: negative length %lld", (long long)n); w_panic_c(m, where); }
  WStr *s = Str_new(n);
  unsigned char *p = (unsigned char *)s->data;
  if (g_rand_seeded) {
    for (int64_t i = 0; i < n; i += 8) lc_rand_le(w_rand_next(), p + i, (size_t)(n - i < 8 ? n - i : 8));
    return s;
  }
  w_os_random(p, n, where);
  return s;
}
W_RT L_Str *Cap_args(void) {
  L_Str *out = L_Str_new(g_nargs);
  for (int i = 0; i < g_nargs; i++) L_Str_push(&out, Str_from(g_args[i], (int64_t)strlen(g_args[i])));
  return out;
}
W_RT WStr *Cap_env_get(WCap *env, WStr *name, bool *ok) {
  char *n = w_strndup(name->data, (size_t)name->len);
  bool allowed = false;
  for (int i = 0; i < env->nhosts; i++) if (strcmp(env->hosts[i], "*") == 0 || strcmp(env->hosts[i], n) == 0) allowed = true;
  if (w_revoked(env)) allowed = false;
  const char *v = allowed ? getenv(n) : NULL;
  free(n);
  if (!v) { *ok = false; return NULL; }
  *ok = true;
  return Str_from(v, (int64_t)strlen(v));
}
W_RT WIo io_ok(WStr *v) { WIo r = { 0, v, NULL, NULL }; return r; }
W_RT WIo io_ok_ptr(void *p) { WIo r = { 0, NULL, NULL, p }; return r; }
W_RT WIo io_err(int kind, const char *m) { WIo r = { kind, NULL, Str_from(m, (int64_t)strlen(m)), NULL }; return r; }

W_RT void lower_ascii(char *s) { for (; *s; s++) if (*s >= 'A' && *s <= 'Z') *s = (char)(*s + 32); }

/* A grant's port: 1 to 5 decimal digits, at most 65535; -1 otherwise. */
static int grant_port(const char *p, size_t n) {
  if (n == 0 || n > 5) return -1;
  int v = 0;
  for (size_t i = 0; i < n; i++) {
    if (p[i] < '0' || p[i] > '9') return -1;
    v = v * 10 + (p[i] - '0');
  }
  return v <= 65535 ? v : -1;
}

/* The length of e without the "/udp" that makes it an entry for UDP, and
   whether it has one. */
static size_t w_entry_len(const char *e, bool *udp) {
  size_t n = strlen(e);
  *udp = n >= 4 && strcmp(e + n - 4, "/udp") == 0;
  return *udp ? n - 4 : n;
}
/* Whether a host with a `*` in it is one an entry may have: `*` alone, or
   `*.` before the end of a name (`*.svc`, `*.example.com`). The end is made
   of labels of letters, digits and `-`; its last one starts with a letter,
   as an IPv4 address's cannot, so no address ends in it. */
static bool w_star_ok(const char *h) {
  if (strcmp(h, "*") == 0) return true;
  if (h[0] != '*' || h[1] != '.') return false;
  const char *label = h + 2;
  for (const char *c = label;; c++) {
    if (*c == '.' || *c == 0) {
      if (c == label) return false;
      if (*c == 0) return *label >= 'a';
      label = c + 1;
    } else if (!((*c >= 'a' && *c <= 'z') || (*c >= '0' && *c <= '9') || *c == '-')) return false;
  }
}
/* The bytes of an IP address written in full, 4 or 16 of them, into out, and
   how many; 0 for anything else. `10.42.1`, `010.42.0.1` and `0x0a.42.0.1`
   are names here, whatever a resolver makes of them, and so is an IPv4
   address inside an IPv6 one (`::ffff:10.42.0.1`): a range of either family
   says nothing of it. */
static int w_ip_bytes(const char *h, unsigned char *out) {
  if (strchr(h, ':')) {
    char t[64];
    size_t n = strlen(h);
    if (h[0] == '[' && h[n - 1] == ']') { h++; n -= 2; }
    if (n >= sizeof t) return 0;
    memcpy(t, h, n);
    t[n] = 0;
    if (inet_pton(AF_INET6, t, out) != 1) return 0;
    static const unsigned char mapped[12] = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    return memcmp(out, mapped, 12) == 0 ? 0 : 16;
  }
  for (int i = 0; i < 4; i++) {
    const char *d = h;
    int v = 0;
    while (*h >= '0' && *h <= '9' && h - d < 3) v = v * 10 + (*h++ - '0');
    if (h == d || v > 255 || (*d == '0' && h - d > 1) || *h != (i < 3 ? '.' : 0)) return 0;
    out[i] = (unsigned char)v;
    h++;
  }
  return 4;
}
/* Whether two addresses of n bytes agree in their first bits. */
static bool w_same_bits(const unsigned char *a, const unsigned char *b, int bits) {
  int k = bits / 8, left = bits % 8;
  return memcmp(a, b, (size_t)k) == 0 && (left == 0 || ((a[k] ^ b[k]) >> (8 - left)) == 0);
}
/* A range of addresses, `10.42.0.0/16` or `[fd00::/48]`: the bytes of its
   first one into out, how many bits all of them share into *bits, and how
   many bytes; 0 for a host that is not one. */
static int w_range_bytes(const char *h, unsigned char *out, int *bits) {
  const char *slash = strchr(h, '/');
  char t[64];
  if (!slash || (size_t)(slash - h) >= sizeof t) return 0;
  if (h[0] == '[') h++;
  memcpy(t, h, (size_t)(slash - h));
  t[slash - h] = 0;
  *bits = atoi(slash + 1);
  return w_ip_bytes(t, out);
}
/* What is wrong with an entry (w_parse_entry). */
enum { W_ENTRY_OK, W_ENTRY_FORM, W_ENTRY_PORT, W_ENTRY_STAR, W_ENTRY_RANGE, W_ENTRY_BITS };
/* An entry with a `/` and a digit after it, e, for a range of addresses:
   ADDRESS/BITS, in brackets or not for IPv6, and maybe a port. */
static int w_parse_range(const char *e, char *host, size_t hn, int *port) {
  const char *slash = strchr(e, '/'), *c = slash + 1;
  bool open = e[0] == '[';
  char t[64];
  size_t n = (size_t)(slash - e) - open;
  if (n >= sizeof t) return W_ENTRY_RANGE;
  memcpy(t, e + open, n);
  t[n] = 0;
  bool v6 = strchr(t, ':') != NULL;
  unsigned char a[16];
  int bits = 0, bytes = (open && !v6) || (v6 && strpbrk(t, ".[")) ? 0 : w_ip_bytes(t, a);
  const char *d = c;
  while (*c >= '0' && *c <= '9' && c - d < 3) bits = bits * 10 + (*c++ - '0');
  if (!bytes || (*d == '0' && c - d > 1) || bits > bytes * 8) return W_ENTRY_RANGE;
  if (open && *c++ != ']') return W_ENTRY_RANGE;
  if (*c && *c != ':') return W_ENTRY_RANGE;
  if (*c && (*port = grant_port(c + 1, strlen(c + 1))) < 0) return W_ENTRY_PORT;
  /* the bits after the first ones are the address's own: none here */
  for (int i = bits; i < bytes * 8; i++) if (a[i / 8] >> (7 - i % 8) & 1) return W_ENTRY_BITS;
  snprintf(host, hn, v6 ? "[%s/%d]" : "%s/%d", t, bits);
  lower_ascii(host);
  return W_ENTRY_OK;
}
/* Parse "host", "*.end", "*" or "address/bits", with ":port" after it or
   not, into host and port (-1 = any), and whether the entry is for UDP
   ("/udp" after it) or TCP. The port
   is what follows the last `:`; a host with a `:` in it is an IPv6 address
   and is kept in brackets, as the requests' hosts are, so `fd00::1:443` and
   `[fd00::1]:443` are the same entry, and `[fd00::1]` and `fd00::abcd` have
   no port. A port is a decimal number from 0 to 65535, digits alone; an
   entry with anything else there (`-1`, `0x1bb`, ` 443`, nothing), another
   `/`, or a `*` elsewhere grants nothing, and what is wrong is returned. */
static int w_parse_entry(const char *entry, char *host, size_t hn, int *port, bool *udp) {
  size_t n = w_entry_len(entry, udp);
  size_t hl = n;
  *port = -1;
  host[0] = 0;
  if (n >= hn || n >= 512 || (n == 0 && *udp)) return W_ENTRY_FORM;
  char e[512];
  snprintf(e, sizeof e, "%.*s", (int)n, entry);
  const char *slash = strchr(e, '/');
  if (slash) return slash[1] >= '0' && slash[1] <= '9' ? w_parse_range(e, host, hn, port) : W_ENTRY_FORM;
  if (n > 0 && e[0] == '[') {
    const char *rb = strchr(e, ']');
    if (!rb) return W_ENTRY_PORT;
    size_t k = (size_t)(rb - e);
    if (k + 1 < n) {
      if (e[k + 1] != ':') return W_ENTRY_PORT;
      int p = grant_port(e + k + 2, n - k - 2);
      if (p < 0) return W_ENTRY_PORT;
      *port = p;
      hl = k + 1;
    }
  } else {
    const char *c = strrchr(e, ':');
    if (c) {
      const char *t = c + 1;
      size_t tn = strlen(t);
      int p = grant_port(t, tn);
      if (p >= 0) { *port = p; hl = (size_t)(c - e); }
      else {
        /* an IPv6 address's last group, not a port */
        bool hex = tn > 0 && tn <= 4, digits = true;
        for (size_t i = 0; i < tn; i++) {
          char ch = t[i];
          if (!((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F'))) hex = false;
          if (ch < '0' || ch > '9') digits = false;
        }
        if (!(hex && !digits && memchr(e, ':', (size_t)(c - e)))) return W_ENTRY_PORT;
      }
    }
  }
  if (hl > 0 && e[0] != '[' && memchr(e, ':', hl)) snprintf(host, hn, "[%.*s]", (int)hl, e);
  else snprintf(host, hn, "%.*s", (int)hl, e);
  lower_ascii(host);
  return strchr(host, '*') && !w_star_ok(host) ? W_ENTRY_STAR : W_ENTRY_OK;
}
W_RT bool parse_entry(const char *entry, char *host, size_t hn, int *port, bool *udp) {
  return w_parse_entry(entry, host, hn, port, udp) == W_ENTRY_OK;
}
/* Why e is refused as a net grant, or as a listen one, in m; false if it is
   not. The compiler says the same (package.host_grant_error). */
W_RT bool w_entry_error(const char *e, bool listen, char *m, size_t mn) {
  char h[512]; int p; bool udp;
  switch (w_parse_entry(e, h, sizeof h, &p, &udp)) {
    case W_ENTRY_OK:
      if (!listen || strncmp(h, "*.", 2) != 0) return false;
      snprintf(m, mn, "`%s`: a program listens on an address, or on any with *, not on the end of a name", e);
      return true;
    case W_ENTRY_FORM: snprintf(m, mn, "`%s`: write HOST, HOST:PORT or *, with /udp after it for UDP", e); return true;
    case W_ENTRY_STAR: snprintf(m, mn, "`%s`: `*` stands alone, or for the start of a name, as in *.example.com", e); return true;
    case W_ENTRY_RANGE: snprintf(m, mn, "`%s`: a range of addresses is written 10.42.0.0/16 or [fd00::/48], with :PORT after it for one port", e); return true;
    case W_ENTRY_BITS: snprintf(m, mn, "`%s`: a range starts at its first address, with only zeros after the bits that the number counts", e); return true;
    default: snprintf(m, mn, "`%s`: a port is a decimal number from 0 to 65535", e); return true;
  }
}
/* Whether an entry's host g covers host, which may be an entry's too
   (Cap_net_only): `*` is every host, `*.svc` every name with something
   before `.svc`, `*.shop.svc` included, and `10.42.0.0/16` every address in
   it, written as one, and every range in it. */
static bool w_host_covers(const char *g, const char *host) {
  if (strcmp(g, "*") == 0 || strcmp(g, host) == 0) return true;
  if (g[0] != '*') {
    unsigned char a[16], b[16];
    int bits, inner;
    int n = w_range_bytes(g, a, &bits);
    if (!n) return false;
    if (strchr(host, '/')) return w_range_bytes(host, b, &inner) == n && inner >= bits && w_same_bits(a, b, bits);
    return w_ip_bytes(host, b) == n && w_same_bits(a, b, bits);
  }
  size_t n = strlen(g + 1), hn = strlen(host);
  return hn > n && host[0] != '.' && strcmp(host + hn - n, g + 1) == 0;
}
/* Whether an entry covers host:port (or, with port -1, every port of host),
   over UDP or over TCP. */
static bool w_permits(WCap *n, const char *host, int port, bool udp) {
  for (int i = 0; i < n->nhosts; i++) {
    char h[512]; int p; bool u;
    if (!parse_entry(n->hosts[i], h, sizeof h, &p, &u) || u != udp) continue;
    if ((p < 0 || p == port) && w_host_covers(h, host)) return true;
  }
  return false;
}
W_RT bool net_permits(WCap *n, const char *host, int port) { return w_permits(n, host, port, false); }
W_RT bool net_permits_udp(WCap *n, const char *host, int port) { return w_permits(n, host, port, true); }
/* ALPN's wire form of protos (`offering`): each name after a byte with its
   length, malloc'd, its length in *n; NULL with *err set when a name is
   empty or longer than 255 bytes or the whole is longer than 65535 bytes,
   and NULL with *n 0 and no error for an empty list. The interpreter has
   the same messages (Tls.alpn_wire). */
W_RT char *w_alpn_wire(L_Str *protos, int *n, const char **err) {
  *n = 0; *err = NULL;
  int64_t total = 0;
  for (int64_t i = 0; i < protos->len; i++) {
    int64_t l = protos->data[i]->len;
    if (l < 1 || l > 255) { *err = "tls: a protocol name must be 1 to 255 bytes"; return NULL; }
    total += 1 + l;
  }
  if (total > 65535) { *err = "tls: the protocol names are longer than 65535 bytes in all"; return NULL; }
  if (total == 0) return NULL;
  char *w = (char *)w_raw((size_t)total);
  int64_t at = 0;
  for (int64_t i = 0; i < protos->len; i++) {
    WStr *p = protos->data[i];
    w[at++] = (char)(unsigned char)p->len;
    memcpy(w + at, p->data, (size_t)p->len);
    at += p->len;
  }
  *n = (int)total;
  return w;
}
/* `listen.offering(protos)`: the same Listen (allowlist, switch) whose TLS
   listeners agree on the first of protos that a client offers (ALPN); an
   empty list offers none. It replaces what the Listen offered. */
W_RT WIo Cap_listen_offering(WCap *l, L_Str *protos) {
  if (w_revoked(l)) return io_err(1, "listen: revoked");
  int n; const char *err;
  char *w = w_alpn_wire(protos, &n, &err);
  if (err) return io_err(2, err);
  WCap *c = Cap_copy_kind(l);
  free(c->alpn);
  c->alpn = w; c->nalpn = n;
  w_rv_inherit(c, l);
  return io_ok_ptr(c);
}
W_RT WCap *Cap_net_only(WCap *n, WStr *req_s) {
  char *req = w_strndup(req_s->data, (size_t)req_s->len);
  /* with no port, only an entry with none covers it */
  char h[512]; int p; bool udp;
  bool covered = parse_entry(req, h, sizeof h, &p, &udp) && w_permits(n, h, p, udp);
  WCap *c = cap_new(CAP_NET);
  w_rv_inherit(c, n);
  if (n->client) c->client = w_tls_client_dup(n->client);   /* it keeps the trust */
  c->at = n->at ? w_strdup(n->at) : NULL;
  c->hosts = (char **)w_raw(sizeof(char *));
  if (covered) { c->hosts[0] = req; c->nhosts = 1; } else free(req);
  return c;
}

/* Strict URL check, so the host we allow is the host we connect to:
   http or https only; no userinfo (`@`); host made of [A-Za-z0-9.-];
   port plain digits in 1..65535; no spaces or control characters anywhere. */
W_RT int parse_url(const char *u, char *host, size_t hn, int *port, int *is_https, const char **path, char *err, size_t en) {
  for (const unsigned char *k = (const unsigned char *)u; *k; k++)
    if (*k <= 0x20 || *k >= 0x7f) { snprintf(err, en, "URL contains spaces or non-ASCII characters"); return 0; }
  const char *c = strstr(u, "://");
  if (!c) { snprintf(err, en, "URL has no scheme"); return 0; }
  size_t sl = (size_t)(c - u);
  int https;
  if (sl == 4 && strncasecmp(u, "http", 4) == 0) https = 0;
  else if (sl == 5 && strncasecmp(u, "https", 5) == 0) https = 1;
  else { snprintf(err, en, "scheme `%.*s` is not allowed, only http and https", (int)(sl > 32 ? 32 : sl), u); return 0; }
  const char *auth = c + 3;
  size_t alen = strcspn(auth, "/?#");
  const char *colon = NULL;
  size_t from = 0;
  if (alen > 0 && auth[0] == '[') {   /* [ipv6], kept with its brackets */
    const char *rb = memchr(auth, ']', alen);
    char inner[64]; struct in6_addr probe;
    size_t il = rb ? (size_t)(rb - auth - 1) : 0;
    if (!rb || il == 0 || il >= sizeof inner) { snprintf(err, en, "malformed IPv6 address in URL"); return 0; }
    memcpy(inner, auth + 1, il); inner[il] = 0;
    if (inet_pton(AF_INET6, inner, &probe) != 1) { snprintf(err, en, "malformed IPv6 address in URL"); return 0; }
    from = il + 2;
    if (from < alen && auth[from] != ':') { snprintf(err, en, "malformed host in URL"); return 0; }
  }
  for (size_t i = from; i < alen; i++) {
    char ch = auth[i];
    if (ch == ':') { if (colon) { snprintf(err, en, "malformed host in URL"); return 0; } colon = auth + i; }
    else if (!((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '.' || ch == '-')) {
      snprintf(err, en, "URL host may only contain letters, digits, `.` and `-`"); return 0;
    }
  }
  size_t hl = colon ? (size_t)(colon - auth) : alen;
  if (hl == 0) { snprintf(err, en, "URL has no host"); return 0; }
  if (hl >= hn) { snprintf(err, en, "URL host is too long"); return 0; }
  *port = https ? 443 : 80;
  if (colon) {
    const char *ps = colon + 1, *pe = auth + alen;
    if (ps == pe || pe - ps > 5) { snprintf(err, en, "bad port in URL"); return 0; }
    int p = 0;
    for (const char *k = ps; k < pe; k++) p = p * 10 + (*k - '0');   /* digits only: checked above, ':' excluded */
    for (const char *k = ps; k < pe; k++) if (*k < '0' || *k > '9') { snprintf(err, en, "bad port in URL"); return 0; }
    if (p < 1 || p > 65535) { snprintf(err, en, "bad port in URL"); return 0; }
    *port = p;
  }
  memcpy(host, auth, hl); host[hl] = 0; lower_ascii(host);
  *is_https = https;
  *path = auth + alen;
  return 1;
}

W_RT WStr *read_fd(int fd) {
  WBuf b; buf_init(&b);
  char *tmp = (char *)w_raw(65536);   /* on the heap: task stacks are small */
  ssize_t n;
  while ((n = read(fd, tmp, 65536)) > 0) buf_putn(&b, tmp, n);
  free(tmp);
  return buf_take(&b);
}
/* What is left to read of a file, read into place when its size is known
   (that of a file in /proc is 0, and one may grow or shrink meanwhile). */
static WStr *read_file(int fd, const struct stat *st) {
  if (!S_ISREG(st->st_mode) || st->st_size <= 0) return read_fd(fd);
  WStr *s = Str_new_cap(0, (int64_t)st->st_size + 1);
  for (;;) {
    if (s->len == s->cap) {
      char t[256];
      ssize_t n = read(fd, t, sizeof t);
      if (n <= 0) break;          /* the end, as a rule */
      WStr *a = Str_from(t, n), *b = read_fd(fd);
      s = Str_append(Str_append(s, a), b);
      Str_drop(a); Str_drop(b);
      break;
    }
    ssize_t n = read(fd, s->data + s->len, (size_t)(s->cap - s->len));
    if (n <= 0) break;
    s->len += n;
    /* one byte more was asked for than the file had: this was its end */
    if (s->len == st->st_size) break;
  }
  s->data[s->len] = 0;
  return s;
}
/* An error of the system, as its text. */
W_RT WIo w_sys_io(int err);
W_RT WIo w_sys_io(int err) { return io_err(w_io_kind(err), strerror(err)); }
W_RT WIo w_fs_fail(WFsErr *e);
W_RT WIo w_fs_fail(WFsErr *e) { return io_err(e->kind, e->msg); }
/* ---------- a test's files in memory ----------
   A test that takes `fs: virtual Fs` has files of its own, a tree in this
   process with "/" as the granted directory. Each Cap_fs_ function hands
   its work to the w_vfs_ one below once it has checked the capability; the
   path rules and the messages are limen_sandbox.h's (test-virtual-fs runs
   both and compares). There are no links, since an Fs cannot make one. */
typedef struct WVNode {
  char *name; bool dir;
  int64_t mtime;                       /* on the test's clock */
  char *data; size_t len, cap;         /* a file's bytes */
  struct WVNode **kids; int nkids, ckids;   /* a directory's entries, by name */
} WVNode;
static bool w_vfs_on;
#ifndef LIMEN_ONE
static void w_ord_files(WCap *fs, const char *op, WStr *rel, WStr *to);
static void w_ord_faults(void);
#endif
static WVNode w_vfs_root = { .dir = true };
/* a test's tasks may run on several threads, unless it is on virtual time */
static pthread_mutex_t w_vfs_mu = PTHREAD_MUTEX_INITIALIZER;
/* Where a path leads: its directory and name there, and the entry if there is one */
typedef struct { WVNode *dir, *node; const char *name; char *norm; bool is_root; } WVAt;

static void w_vfs_start(void) {
  if (!w_vfs_on) w_vfs_root.mtime = Cap_now_ms();
  w_vfs_on = true;
}
/* What `Faults` asked for, under w_vfs_mu */
typedef struct { char *op, *path, *say; } WVFault;   /* op or path "*": any */
static WVFault *w_vf;
static int w_nvf;
static int64_t w_vf_count, w_vf_at;          /* operations so far, and the one to fail (0: none) */
static char *w_vf_at_say;
static int64_t w_vfs_space = INT64_MAX;      /* bytes free on the disk */
static void w_vfs_freed(size_t n) { if (w_vfs_space != INT64_MAX) w_vfs_space += (int64_t)n; }
static bool w_vf_on(WCap *fs, const char *path, WStr *rel) {   /* is `rel` of fs this path? */
  WFsErr e;
  char *norm = rel ? w_fs_norm(rel->data, (size_t)rel->len, &e) : NULL;
  if (!norm) return false;
  const char *root = fs->root + 1;   /* "/a/b" is the directory `a/b` */
  size_t n = strlen(root);
  bool same = n == 0 ? strcmp(path, norm) == 0
    : strncmp(path, root, n) == 0 && (norm[0] ? path[n] == '/' && strcmp(path + n + 1, norm) == 0 : path[n] == 0);
  free(norm);
  return same;
}
/* Every operation starts here: does the test want this one to fail? Then
   *r is the error it returns. `to` is a second path, or NULL. */
static bool w_vfs_fault(WCap *fs, const char *op, WStr *rel, WStr *to, WIo *r) {
  const char *say = NULL;
  W_ORD(w_ord_files(fs, op, rel, to));
  pthread_mutex_lock(&w_vfs_mu);
  if (++w_vf_count == w_vf_at) say = w_vf_at_say;
  for (int i = 0; i < w_nvf && !say; i++)
    if ((strcmp(w_vf[i].op, "*") == 0 || strcmp(w_vf[i].op, op) == 0)
        && (strcmp(w_vf[i].path, "*") == 0 || w_vf_on(fs, w_vf[i].path, rel) || w_vf_on(fs, w_vf[i].path, to))) say = w_vf[i].say;
  if (say) *r = io_err(2, say);
  pthread_mutex_unlock(&w_vfs_mu);
  return say != NULL;
}
W_RT void Cap_faults_disk_space(int64_t bytes, const char *where) {
  W_ORD(w_ord_faults());
  if (bytes < 0) w_panic_c("faults.disk_space: a disk cannot have less than 0 bytes free", where);
  pthread_mutex_lock(&w_vfs_mu);
  w_vfs_space = bytes;
  pthread_mutex_unlock(&w_vfs_mu);
}
W_RT void Cap_faults_fs(WStr *op, WStr *path, WStr *message, const char *where) {
  W_ORD(w_ord_faults());
  static const char *ops[] = { "*", "read", "read_at", "write", "append", "list", "remove", "make_dir", "rename", "copy", "touch", "set_executable", "read_link", "info", "exists", "is_dir" };
  bool known = false;
  for (size_t i = 0; i < sizeof ops / sizeof *ops; i++) known = known || strcmp(ops[i], op->data) == 0;
  char m[400];
  if (!known) { snprintf(m, sizeof m, "faults.fs: `Fs` has no operation `%.100s` that can fail", op->data); w_panic_c(m, where); }
  WFsErr e;
  bool any = strcmp(path->data, "*") == 0;
  char *norm = any ? w_strdup("*") : w_fs_norm(path->data, (size_t)path->len, &e);
  if (!norm) { snprintf(m, sizeof m, "faults.%.300s", e.msg); w_panic_c(m, where); }
  pthread_mutex_lock(&w_vfs_mu);
  w_vf = (WVFault *)w_realloc(w_vf, sizeof(WVFault) * (size_t)(w_nvf + 1));
  memmove(w_vf + 1, w_vf, sizeof(WVFault) * (size_t)w_nvf++);   /* the newest is looked at first */
  w_vf[0] = (WVFault){ w_strdup(op->data), norm, w_strdup(message->data) };
  pthread_mutex_unlock(&w_vfs_mu);
}
W_RT void Cap_faults_fs_at(int64_t n, WStr *message, const char *where) {
  W_ORD(w_ord_faults());
  if (n < 1) w_panic_c("faults.fs_at: the next operation is number 1", where);
  pthread_mutex_lock(&w_vfs_mu);
  free(w_vf_at_say);
  w_vf_at_say = w_strdup(message->data);
  w_vf_at = w_vf_count + n;
  pthread_mutex_unlock(&w_vfs_mu);
}
W_RT int64_t Cap_faults_fs_count(void) {
  W_ORD(w_ord_faults());
  pthread_mutex_lock(&w_vfs_mu);
  int64_t n = w_vf_count;
  pthread_mutex_unlock(&w_vfs_mu);
  return n;
}
static void w_vfs_clear(void) {
  pthread_mutex_lock(&w_vfs_mu);
  for (int i = 0; i < w_nvf; i++) { free(w_vf[i].op); free(w_vf[i].path); free(w_vf[i].say); }
  free(w_vf); free(w_vf_at_say);
  w_vf = NULL; w_nvf = 0; w_vf_at_say = NULL; w_vf_at = 0;
  w_vfs_space = INT64_MAX;
  pthread_mutex_unlock(&w_vfs_mu);
}
#ifndef LIMEN_ONE
static void w_vfs_forget(WVNode *d) {
  for (int i = 0; i < d->nkids; i++) { w_vfs_forget(d->kids[i]); free(d->kids[i]->name); free(d->kids[i]); }
  free(d->kids); free(d->data);
}
/* No files, as when the test began. */
static void w_vfs_reset(void) {
  w_vfs_clear();
  w_vf_count = 0;
  w_vfs_forget(&w_vfs_root);
  w_vfs_root = (WVNode){ .dir = true };
  w_vfs_on = false;
}
#endif
/* The entry `name` of d; without one, NULL and in *at where it would go. */
static WVNode *w_vfs_kid(WVNode *d, const char *name, int *at) {
  int lo = 0, hi = d->nkids;
  while (lo < hi) {
    int mid = (lo + hi) / 2, c = strcmp(d->kids[mid]->name, name);
    if (c == 0) { *at = mid; return d->kids[mid]; }
    if (c < 0) lo = mid + 1; else hi = mid;
  }
  *at = lo;
  return NULL;
}
static void w_vfs_add(WVNode *d, WVNode *n) {
  int at;
  w_vfs_kid(d, n->name, &at);
  if (d->nkids == d->ckids) { d->ckids = d->ckids ? d->ckids * 2 : 8; d->kids = (WVNode **)w_realloc(d->kids, sizeof(WVNode *) * (size_t)d->ckids); }
  memmove(d->kids + at + 1, d->kids + at, sizeof(WVNode *) * (size_t)(d->nkids - at));
  d->kids[at] = n; d->nkids++;
  d->mtime = Cap_now_ms();
}
static void w_vfs_take(WVNode *d, WVNode *n) {
  int at;
  if (!w_vfs_kid(d, n->name, &at)) return;
  memmove(d->kids + at, d->kids + at + 1, sizeof(WVNode *) * (size_t)(--d->nkids - at));
  d->mtime = Cap_now_ms();
}
static WVNode *w_vfs_make(WVNode *d, const char *name, bool dir) {
  WVNode *n = (WVNode *)w_raw(sizeof(WVNode));
  memset(n, 0, sizeof *n);
  n->name = w_strdup(name); n->dir = dir; n->mtime = Cap_now_ms();
  w_vfs_add(d, n);
  return n;
}
/* only a file or an empty directory is ever freed */
static void w_vfs_free(WVNode *n) { w_vfs_freed(n->len); free(n->name); free(n->data); free(n->kids); free(n); }
/* Add to a file, or as much as the disk has room for: false if that is not all. */
static bool w_vfs_put(WVNode *n, const char *data, size_t len) {
  bool all = w_vfs_space == INT64_MAX || (int64_t)len <= w_vfs_space;
  if (!all) len = (size_t)w_vfs_space;
  if (w_vfs_space != INT64_MAX) w_vfs_space -= (int64_t)len;
  if (n->len + len > n->cap) { n->cap = n->cap * 2 > n->len + len ? n->cap * 2 : n->len + len; n->data = (char *)w_realloc(n->data, n->cap); }
  if (len) memcpy(n->data + n->len, data, len);
  n->len += len;
  return all;
}
/* Walk `rel` from fs's directory, as w_fs_at does on a disk: 0, or -1 with
   e set. The caller frees at->norm. */
static int w_vfs_at(WCap *fs, WStr *rel, int how, WVAt *at, WFsErr *e) {
  memset(at, 0, sizeof *at);
  size_t len = (size_t)rel->len;
  if (!(at->norm = w_fs_norm(rel->data, len, e))) return -1;
  WVNode *d = &w_vfs_root;
  int k;
  for (char *p = fs->root + 1; d && *p;) {   /* the directory it holds, maybe gone by now */
    size_t n = strcspn(p, "/");
    char *name = w_strndup(p, n);
    d = w_vfs_kid(d, name, &k);
    if (d && !d->dir) d = NULL;
    free(name);
    p += n + (p[n] == '/');
  }
  at->is_root = at->norm[0] == 0;
  if (!d) { w_fs_missing(e, how, rel->data, len); goto bad; }
  if (at->is_root) { at->node = d; at->name = "."; return 0; }
  for (char *p = at->norm;;) {
    size_t n = strcspn(p, "/");
    bool last = p[n] == 0;
    if (n > NAME_MAX) { w_fs_sys(e, rel->data, len, ENAMETOOLONG); goto bad; }
    p[n] = 0;
    WVNode *x = w_vfs_kid(d, p, &k);
    if (last) {
      if (!x && (how & W_FS_EXIST)) { w_fs_missing(e, 0, rel->data, len); goto bad; }
      at->dir = d; at->node = x; at->name = p;
      return 0;
    }
    if (!x || !x->dir) { w_fs_missing(e, how, rel->data, len); goto bad; }
    d = x;
    p += n + 1;
  }
bad:
  free(at->norm);
  at->norm = NULL;
  return -1;
}
/* An open that the system refuses is told with the whole path. */
static void w_vfs_is_dir(WCap *fs, WStr *rel, WFsErr *e) {
  char *norm = w_fs_norm(rel->data, (size_t)rel->len, e);
  e->kind = 2;
  snprintf(e->msg, sizeof e->msg, "%s%s%s: %s", fs->root, norm && norm[0] && fs->root[1] ? "/" : "", norm ? norm : "", strerror(EISDIR));
  free(norm);
}
static WVNode *w_vfs_file(WCap *fs, WStr *rel, WFsErr *e) {
  WVAt at;
  if (w_vfs_at(fs, rel, W_FS_FOLLOW, &at, e) != 0) return NULL;
  free(at.norm);
  if (!at.node) w_fs_missing(e, 0, rel->data, (size_t)rel->len);
  else if (at.node->dir) w_vfs_is_dir(fs, rel, e);
  else return at.node;
  return NULL;
}
static WIo w_vfs_read(WCap *fs, WStr *rel, int64_t off, int64_t n) {
  WFsErr e;
  pthread_mutex_lock(&w_vfs_mu);
  WVNode *f = w_vfs_file(fs, rel, &e);
  WStr *s = NULL;
  if (f) {
    int64_t left = off < (int64_t)f->len ? (int64_t)f->len - off : 0;
    s = Str_from(left ? f->data + off : "", n < left ? n : left);
  }
  pthread_mutex_unlock(&w_vfs_mu);
  return s ? io_ok(s) : w_fs_fail(&e);
}
/* write (mode W_FS_WRITE), append (W_FS_APPEND) and, with no data, touch */
static WIo w_vfs_write(WCap *fs, WStr *rel, WStr *data, int mode) {
  WFsErr e; WVAt at;
  pthread_mutex_lock(&w_vfs_mu);
  int bad = w_vfs_at(fs, rel, W_FS_FOLLOW | W_FS_CREATE, &at, &e);
  if (!bad) {
    WVNode *f = at.node;
    if (f && f->dir && data) { w_vfs_is_dir(fs, rel, &e); bad = 1; }
    else {
      if (!f) f = w_vfs_make(at.dir, at.name, false);
      if (data && mode == W_FS_WRITE) { w_vfs_freed(f->len); f->len = 0; }
      if (data && !w_vfs_put(f, data->data, (size_t)data->len)) { bad = 1; w_fs_sys(&e, rel->data, (size_t)rel->len, ENOSPC); }
      f->mtime = Cap_now_ms();
    }
    free(at.norm);
  }
  pthread_mutex_unlock(&w_vfs_mu);
  return bad ? w_fs_fail(&e) : io_ok(NULL);
}
static WIo w_vfs_list(WCap *fs, WStr *rel) {
  WFsErr e; WVAt at;
  L_Str *out = NULL;
  pthread_mutex_lock(&w_vfs_mu);
  if (w_vfs_at(fs, rel, W_FS_FOLLOW | W_FS_EXIST, &at, &e) == 0) {
    if (!at.node->dir) { e.kind = 2; snprintf(e.msg, sizeof e.msg, "fs: `%.*s` is not a directory", (int)rel->len, rel->data); }
    else {
      out = L_Str_new(at.node->nkids);
      for (int i = 0; i < at.node->nkids; i++) L_Str_push(&out, Str_from(at.node->kids[i]->name, (int64_t)strlen(at.node->kids[i]->name)));
    }
    free(at.norm);
  }
  pthread_mutex_unlock(&w_vfs_mu);
  return out ? io_ok_ptr(out) : w_fs_fail(&e);
}
/* What a path names: 0, or -1 with e set. A directory's size is 0. */
static int w_vfs_stat(WCap *fs, WStr *rel, WFileInfo *i, WFsErr *e) {
  WVAt at;
  pthread_mutex_lock(&w_vfs_mu);
  int bad = w_vfs_at(fs, rel, W_FS_FOLLOW | W_FS_EXIST, &at, e);
  if (!bad) {
    i->size = (int64_t)at.node->len; i->mtime_ms = at.node->mtime;
    i->is_dir = at.node->dir; i->is_file = !at.node->dir;
    free(at.norm);
  }
  pthread_mutex_unlock(&w_vfs_mu);
  return bad;
}
static WIo w_vfs_remove(WCap *fs, WStr *rel) {
  WFsErr e; WVAt at;
  pthread_mutex_lock(&w_vfs_mu);
  int bad = w_vfs_at(fs, rel, W_FS_FOLLOW | W_FS_EXIST, &at, &e);
  if (!bad) {
    if (at.is_root) { bad = 1; e.kind = 1; snprintf(e.msg, sizeof e.msg, "fs: cannot remove the granted directory itself"); }
    else if (at.node->nkids) { bad = 1; w_fs_sys(&e, rel->data, (size_t)rel->len, ENOTEMPTY); }
    else { w_vfs_take(at.dir, at.node); w_vfs_free(at.node); }
    free(at.norm);
  }
  pthread_mutex_unlock(&w_vfs_mu);
  return bad ? w_fs_fail(&e) : io_ok(NULL);
}
static WIo w_vfs_make_dir(WCap *fs, WStr *rel) {
  WFsErr e; WVAt at;
  pthread_mutex_lock(&w_vfs_mu);
  int bad = w_vfs_at(fs, rel, W_FS_FOLLOW | W_FS_CREATE, &at, &e);
  if (!bad) {
    if (at.node) { bad = 1; w_fs_sys(&e, rel->data, (size_t)rel->len, EEXIST); }
    else w_vfs_make(at.dir, at.name, true);
    free(at.norm);
  }
  pthread_mutex_unlock(&w_vfs_mu);
  return bad ? w_fs_fail(&e) : io_ok(NULL);
}
static bool w_vfs_holds(WVNode *d, WVNode *n) {   /* is n d, or somewhere in it? */
  if (d == n) return true;
  for (int i = 0; i < d->nkids; i++) if (d->kids[i]->dir && w_vfs_holds(d->kids[i], n)) return true;
  return false;
}
static WIo w_vfs_rename(WCap *fs, WStr *from, WStr *to) {
  WFsErr e; WVAt a, b;
  pthread_mutex_lock(&w_vfs_mu);
  int bad = w_vfs_at(fs, from, W_FS_FOLLOW | W_FS_EXIST, &a, &e);
  if (!bad) {
    bad = w_vfs_at(fs, to, W_FS_FOLLOW | W_FS_CREATE, &b, &e);
    if (!bad) {
      WVNode *x = a.node, *old = b.node;
      if (a.is_root || b.is_root) { bad = 1; e.kind = 1; snprintf(e.msg, sizeof e.msg, "fs: cannot rename the granted directory itself"); }
      else if (x != old) {
        /* as rename(2), in the order the system looks: only Linux asks
           first whether what is replaced holds what is moved */
        int err = x->dir && w_vfs_holds(x, b.dir) ? EINVAL
#ifndef __APPLE__
          : old && old->dir && w_vfs_holds(old, a.dir) ? ENOTEMPTY
#endif
          : old && x->dir && !old->dir ? ENOTDIR
          : old && !x->dir && old->dir ? EISDIR
          : old && old->nkids ? ENOTEMPTY : 0;
        if (err) { bad = 1; w_fs_sys(&e, from->data, (size_t)from->len, err); }
        else {
          if (old) { w_vfs_take(b.dir, old); w_vfs_free(old); }
          w_vfs_take(a.dir, x);
          free(x->name);
          x->name = w_strdup(b.name);
          w_vfs_add(b.dir, x);
        }
      }
      free(b.norm);
    }
    free(a.norm);
  }
  pthread_mutex_unlock(&w_vfs_mu);
  return bad ? w_fs_fail(&e) : io_ok(NULL);
}
static WIo w_vfs_copy(WCap *fs, WStr *from, WStr *to) {
  WFsErr e; WVAt b;
  pthread_mutex_lock(&w_vfs_mu);
  WVNode *f = w_vfs_file(fs, from, &e);
  int bad = !f || w_vfs_at(fs, to, W_FS_FOLLOW | W_FS_CREATE, &b, &e) != 0;
  if (!bad) {
    if (b.is_root) { bad = 1; e.kind = 1; snprintf(e.msg, sizeof e.msg, "fs: cannot copy over the granted directory itself"); }
    else if (b.node && b.node->dir) { bad = 1; w_fs_sys(&e, to->data, (size_t)to->len, EISDIR); }
    /* it is written beside `to` first, so a full disk leaves `to` as it was */
    else if (w_vfs_space != INT64_MAX && (int64_t)f->len > w_vfs_space) { bad = 1; w_fs_sys(&e, to->data, (size_t)to->len, ENOSPC); }
    else {
      WVNode *n = b.node ? b.node : w_vfs_make(b.dir, b.name, false);
      if (n != f) { w_vfs_freed(n->len); n->len = 0; w_vfs_put(n, f->data, f->len); }
      n->mtime = b.dir->mtime = Cap_now_ms();
    }
    free(b.norm);
  }
  pthread_mutex_unlock(&w_vfs_mu);
  return bad ? w_fs_fail(&e) : io_ok(NULL);
}
/* The operations that need no more than the entry: set_executable (nothing
   an Fs can do shows the bits), read_link (there are no links) and
   full_path (nothing outside the test could open it). */
static WIo w_vfs_entry(WCap *fs, WStr *rel, int how, const char *refuse) {
  WFsErr e; WVAt at;
  pthread_mutex_lock(&w_vfs_mu);
  int bad = w_vfs_at(fs, rel, how, &at, &e);
  if (!bad) free(at.norm);
  pthread_mutex_unlock(&w_vfs_mu);
  if (!bad && refuse) { bad = 1; e.kind = 2; snprintf(e.msg, sizeof e.msg, "fs: `%.*s` %s", (int)rel->len, rel->data, refuse); }
  return bad ? w_fs_fail(&e) : io_ok(NULL);
}
/* ---------- Fs.cached ----------
   The texts of files that were read, so that the next read of one asks the
   system only whether the file is still the same: its device, inode, size,
   modified and changed times. Every write, rename over it and change of its
   permissions sets the changed time, which no program can set itself.
   That time moves in steps (a few ms; whole seconds on some file systems),
   so a file changed only just now is read again rather than kept: a second
   change in the same step would not show.
   The files are spread over parts with a lock each, held only to look. */
#ifdef __APPLE__
#define W_KEPT_NS(st, w) ((int64_t)(st)->st_##w##timespec.tv_sec * 1000000000 + (st)->st_##w##timespec.tv_nsec)
#else
#define W_KEPT_NS(st, w) ((int64_t)(st)->st_##w##tim.tv_sec * 1000000000 + (st)->st_##w##tim.tv_nsec)
#endif
#define W_KEPT_PARTS 64
#define W_KEPT_PATH 512
typedef struct WKeptId { uint64_t dev, ino; int64_t size, mtime, ctime; } WKeptId;
typedef struct WKeptFile {
  struct WKeptFile *next;
  uint64_t hash;
  WKeptId id;
  WStr *text;
  int used;                    /* read since w_kept_room last passed */
  size_t len, nroot, nrel;     /* of the path below, and of the two names it is found by */
  char names[];                /* path, 0, root, rel */
} WKeptFile;
typedef struct WKept {
  int64_t rc, max, held;       /* bytes: at most, and now */
  unsigned hand;               /* the part w_kept_room looks at next */
  struct { pthread_mutex_t mu; WKeptFile *files; } parts[W_KEPT_PARTS];
} WKept;
static WKeptId w_kept_id(const struct stat *st) {
  return (WKeptId){ (uint64_t)st->st_dev, (uint64_t)st->st_ino, (int64_t)st->st_size, W_KEPT_NS(st, m), W_KEPT_NS(st, c) };
}
static bool w_kept_same(WKeptId a, WKeptId b) {
  return a.dev == b.dev && a.ino == b.ino && a.size == b.size && a.mtime == b.mtime && a.ctime == b.ctime;
}
static int64_t w_kept_cost(const WKeptFile *f) { return f->text->len + (int64_t)(sizeof *f + sizeof(WStr) + f->len + f->nroot + f->nrel); }
static void w_kept_forget(WKept *k, WKeptFile **at) {
  WKeptFile *f = *at;
  *at = f->next;
  __atomic_fetch_sub(&k->held, w_kept_cost(f), __ATOMIC_RELAXED);
  Str_drop(f->text);
  free(f);
}
W_RT void w_kept_drop(WKept *k) {
  if (!w_rc_dec(&k->rc)) return;
  for (int i = 0; i < W_KEPT_PARTS; i++) {
    while (k->parts[i].files) w_kept_forget(k, &k->parts[i].files);
    pthread_mutex_destroy(&k->parts[i].mu);
  }
  free(k);
}
static uint64_t w_kept_hash(WCap *fs, WStr *rel) {
  return w_hash_mix(Str_hash(rel), w_siphash13((const unsigned char *)fs->root, strlen(fs->root)));
}
static WKeptFile **w_kept_find(WKept *k, uint64_t h, WCap *fs, WStr *rel) {
  WKeptFile **at = &k->parts[h % W_KEPT_PARTS].files;
  size_t rn = strlen(fs->root), n = (size_t)rel->len;
  for (; *at; at = &(*at)->next) {
    WKeptFile *f = *at;
    const char *root = f->names + f->len + 1;
    if (f->hash == h && f->nroot == rn && f->nrel == n && !memcmp(root, fs->root, rn) && !memcmp(root + rn, rel->data, n)) return at;
  }
  return at;
}
/* The text of a file that is kept and still the same, or NULL. */
static WStr *w_kept_get(WCap *fs, WStr *rel, uint64_t h) {
  WKept *k = fs->kept;
  char path[W_KEPT_PATH];
  WKeptId id;
  pthread_mutex_t *mu = &k->parts[h % W_KEPT_PARTS].mu;
  pthread_mutex_lock(mu);
  WKeptFile *f = *w_kept_find(k, h, fs, rel);
  WStr *s = NULL;
  if (f) {
    if (!f->used) f->used = 1;
    memcpy(path, f->names, f->len + 1);
    id = f->id;
    s = Str_dup(f->text);
  }
  pthread_mutex_unlock(mu);
  if (!s) return NULL;
  struct stat st;
  int tfd = w_fs_top_fd(w_fs_top(fs->root));
  if (tfd >= 0 && fstatat(tfd, path, &st, AT_SYMLINK_NOFOLLOW) == 0 && w_kept_same(id, w_kept_id(&st))) return s;
  Str_drop(s);
  return NULL;
}
/* Makes room for n bytes: a file not read since the last pass goes first. */
static bool w_kept_room(WKept *k, int64_t n) {
  if (n > k->max) return false;
  for (int i = 0; i <= 2 * W_KEPT_PARTS; i++) {
    if (__atomic_load_n(&k->held, __ATOMIC_RELAXED) + n <= k->max) return true;
    unsigned p = __atomic_fetch_add(&k->hand, 1, __ATOMIC_RELAXED) % W_KEPT_PARTS;
    pthread_mutex_lock(&k->parts[p].mu);
    for (WKeptFile **at = &k->parts[p].files; *at;) {
      if ((*at)->used) { (*at)->used = 0; at = &(*at)->next; }
      else w_kept_forget(k, at);
    }
    pthread_mutex_unlock(&k->parts[p].mu);
  }
  return false;
}
/* `now`: from before the file was read, and after st was taken. */
static void w_kept_put(WCap *fs, WStr *rel, uint64_t h, const char *path, const struct stat *st, int64_t now, WStr *s) {
  WKept *k = fs->kept;
  WKeptId id = w_kept_id(st);
  int64_t step = id.ctime % 1000000000 ? 100000000 : 3000000000;
  if (!S_ISREG(st->st_mode) || s->len != id.size || now - id.ctime < step) return;
  size_t len = strlen(path), rn = strlen(fs->root), n = (size_t)rel->len;
  WKeptFile *f = (WKeptFile *)w_raw(sizeof *f + len + 1 + rn + n);
  f->hash = h; f->id = id; f->text = s; f->used = 1;
  f->len = len; f->nroot = rn; f->nrel = n;
  memcpy(f->names, path, len + 1);
  memcpy(f->names + len + 1, fs->root, rn);
  memcpy(f->names + len + 1 + rn, rel->data, n);
  int64_t cost = w_kept_cost(f);
  if (!w_kept_room(k, cost)) { free(f); return; }
  Str_share(s);
  Str_dup(s);
  pthread_mutex_t *mu = &k->parts[h % W_KEPT_PARTS].mu;
  pthread_mutex_lock(mu);
  WKeptFile **at = w_kept_find(k, h, fs, rel);
  if (*at) w_kept_forget(k, at);
  f->next = k->parts[h % W_KEPT_PARTS].files;
  k->parts[h % W_KEPT_PARTS].files = f;
  __atomic_fetch_add(&k->held, cost, __ATOMIC_RELAXED);
  pthread_mutex_unlock(mu);
}
static void w_kept_inherit(WCap *c, WCap *fs) {
  if (fs->kept) { w_rc_inc(&fs->kept->rc); c->kept = fs->kept; }
}
/* ---------- the files the command line names ----------
   `fs=args` grants the files that are arguments of the program, and nothing
   else: an Fs with no root, whose paths are the arguments' own texts. They
   are opened when the program starts, before the sandbox is entered, so the
   sandbox needs to let no path through; an operation works on the open file
   (pread, pwrite), which a file put in its place later does not change. A
   directory is never one of them: `.` is a common argument. */
typedef struct WNamed { const char *text; size_t len; int fd; int err; bool plain; } WNamed;   /* fd < 0: err says why; plain: a regular file */
static WNamed *g_named;
static int g_nnamed;
#ifndef LIMEN_ONE
/* `within`: only files in that directory (LIMEN_GRANTS), or NULL */
static void w_named_open(bool ro, const char *within) {
  g_named = (WNamed *)w_raw(sizeof(WNamed) * (size_t)(g_nargs + 1));
  for (int i = 0; i < g_nargs; i++) {
    WNamed a = { g_args[i], strlen(g_args[i]), -1, 0, false };
    struct stat st;
    if (a.len == 0 || stat(a.text, &st) != 0) a.err = a.len ? errno : ENOENT;
    else if (S_ISDIR(st.st_mode)) a.err = EISDIR;
    else {
      /* (a pipe opened for writing as well would never end) */
      bool rw = !ro && !S_ISFIFO(st.st_mode);
      a.fd = open(a.text, (rw ? O_RDWR : O_RDONLY) | O_CLOEXEC | O_NOCTTY);
      if (a.fd < 0 && rw) a.fd = open(a.text, O_RDONLY | O_CLOEXEC | O_NOCTTY);
      if (a.fd < 0) a.err = errno;
      else if (fstat(a.fd, &st) != 0 || S_ISDIR(st.st_mode)) { close(a.fd); a.fd = -1; a.err = EISDIR; }
      a.plain = a.fd >= 0 && S_ISREG(st.st_mode);
      if (a.fd >= 0 && within) {
        struct stat at;
        char *real = realpath(a.text, NULL);
        if (!real || !w_fs_inside(within, real) || stat(real, &at) != 0 || at.st_dev != st.st_dev || at.st_ino != st.st_ino) { close(a.fd); a.fd = -1; a.err = EPERM; }
        free(real);
      }
    }
    g_named[g_nnamed++] = a;
  }
}
#endif
static WNamed *w_named(WStr *rel) {
  for (int i = 0; i < g_nnamed; i++) if (g_named[i].len == (size_t)rel->len && memcmp(g_named[i].text, rel->data, g_named[i].len) == 0) return &g_named[i];
  return NULL;
}
static WIo w_named_err(int kind, WStr *rel, const char *why) {
  char m[1300];
  snprintf(m, sizeof m, "fs: `%.*s`%s", (int)(rel->len < 1000 ? rel->len : 1000), rel->data, why);
  return io_err(kind, m);
}
static WIo w_named_sys(WStr *rel, int err) {
  char m[200];
  if (err == ENOENT) return w_named_err(W_IO_NOT_FOUND, rel, " does not exist");
  snprintf(m, sizeof m, ": %s", strerror(err));
  return w_named_err(w_io_kind(err), rel, m);
}
/* The file `rel` names, open; NULL with *r saying why not. */
static WNamed *w_named_file(WStr *rel, WIo *r) {
  WNamed *a = w_named(rel);
  if (!a) { *r = w_named_err(1, rel, " is not a file the command line names"); return NULL; }
  if (a->fd >= 0) return a;
  if (a->err == EISDIR) *r = w_named_err(1, rel, " is a directory: only the files the command line names are granted");
  else if (a->err == EPERM) *r = w_named_err(1, rel, " is not granted");
  else *r = w_named_sys(rel, a->err);
  return NULL;
}
/* The refusal of what an Fs with no root cannot do. */
static WIo w_named_no(WCap *fs, WStr *rel) {
  if (!fs->named) return io_err(1, g_built_in ? "fs: not granted" : W_FS_NOT_GRANTED);
  return w_named_err(1, rel, ": the files the command line names can be read and written, and nothing else");
}
/* The whole file (off < 0), or up to n bytes from off. */
static WIo w_named_read(WStr *rel, int64_t off, int64_t n) {
  WIo r = { 0 };
  WNamed *a = w_named_file(rel, &r);
  if (!a) return r;
  struct stat st;
  if (fstat(a->fd, &st) != 0) return w_named_sys(rel, errno);
  if (!a->plain && off < 0) return io_ok(read_fd(a->fd));   /* a pipe or a terminal: what is left of it */
  bool whole = off < 0;
  if (whole) { off = 0; n = (int64_t)st.st_size + 1; }
  WStr *s = Str_new_cap(0, n);
  for (;;) {
    if (s->len == n) {
      if (!whole) break;
      /* it has grown since */
      WStr *more = Str_new(65536);
      ssize_t k = pread(a->fd, more->data, 65536, (off_t)s->len);
      if (k < 0 && errno == EINTR) { Str_drop(more); continue; }
      if (k <= 0) { int err = errno; Str_drop(more); if (k == 0) break; Str_drop(s); return w_named_sys(rel, err); }
      more->len = k; more->data[k] = 0;
      s = Str_append(s, more);
      Str_drop(more);
      n = s->len;
      continue;
    }
    ssize_t k = pread(a->fd, s->data + s->len, (size_t)(n - s->len), (off_t)(off + s->len));
    if (k < 0 && errno == EINTR) continue;
    if (k < 0) { int err = errno; Str_drop(s); return w_named_sys(rel, err); }
    if (k == 0) break;
    s->len += k;
    if (whole && s->len == (int64_t)st.st_size) break;
  }
  s->data[s->len] = 0;
  return io_ok(s);
}
static WIo w_named_write(WStr *rel, WStr *data, int mode) {
  WIo r = { 0 };
  WNamed *a = w_named_file(rel, &r);
  if (!a) return r;
  int flags = fcntl(a->fd, F_GETFL);
  if (flags < 0 || (flags & O_ACCMODE) == O_RDONLY) return w_named_sys(rel, EACCES);
  int err = 0;
#ifndef LIMEN_ONE
  if (a->plain) w_lim_use(W_LIM_DISK, data->len);
#endif
  if (!a->plain) err = w_fs_write_all(a->fd, data->data, (size_t)data->len);
  else {
    struct stat st = { 0 };
    if (mode == W_FS_WRITE ? ftruncate(a->fd, 0) != 0 : fstat(a->fd, &st) != 0) return w_named_sys(rel, errno);
    int64_t at = mode == W_FS_WRITE ? 0 : (int64_t)st.st_size;
    for (int64_t done = 0; done < data->len && !err;) {
      ssize_t k = pwrite(a->fd, data->data + done, (size_t)(data->len - done), (off_t)(at + done));
      if (k < 0 && errno == EINTR) continue;
      if (k <= 0) err = k < 0 ? errno : EIO; else done += k;
    }
  }
  return err ? w_named_sys(rel, err) : io_ok(NULL);
}
static WIo w_named_info(WStr *rel) {
  WIo r = { 0 };
  WNamed *a = w_named(rel);
  if (a && a->err == EISDIR) {
    WFileInfo *i = (WFileInfo *)w_raw(sizeof(WFileInfo));
    memset(i, 0, sizeof *i);
    i->is_dir = true;
    return io_ok_ptr(i);
  }
  a = w_named_file(rel, &r);
  if (!a) return r;
  struct stat st;
  if (fstat(a->fd, &st) != 0) return w_named_sys(rel, errno);
  WFileInfo *i = (WFileInfo *)w_raw(sizeof(WFileInfo));
  i->size = (int64_t)st.st_size;
  i->mtime_ms = lc_mtime_ms(&st);
  i->is_file = a->plain;
  i->is_dir = false;
  return io_ok_ptr(i);
}
W_RT WCap *Cap_fs_cached(WCap *fs, int64_t max) {
  WCap *c = cap_new(CAP_FS);
  w_rv_inherit(c, fs);
  c->root = fs->root ? w_strdup(fs->root) : NULL;
  c->ro = fs->ro;
  c->named = fs->named;
  if (max <= 0 || !fs->root || w_vfs_on) return c;
  WKept *k = (WKept *)w_raw(sizeof *k);
  memset(k, 0, sizeof *k);
  k->rc = -1;                  /* any task may hold it */
  k->max = max;
  for (int i = 0; i < W_KEPT_PARTS; i++) pthread_mutex_init(&k->parts[i].mu, NULL);
  c->kept = k;
  return c;
}
W_RT WCap *Cap_fs_under(WCap *fs, WStr *rel) {
  WCap *c = cap_new(CAP_FS);
  w_rv_inherit(c, fs);
  w_kept_inherit(c, fs);
  c->ro = fs->ro;
  if (!fs->root) return c;
  if (w_vfs_on) {
    WFsErr e;
    char *norm = w_fs_norm(rel->data, (size_t)rel->len, &e);
    if (!norm) return c;
    size_t n = strlen(fs->root) + strlen(norm) + 2;
    c->root = (char *)w_raw(n);
    snprintf(c->root, n, "%s%s%s", fs->root, fs->root[1] && norm[0] ? "/" : "", norm);
    free(norm);
    return c;
  }
  c->root = w_fs_under(w_fs_top(fs->root), fs->root, rel->data, (size_t)rel->len);
  return c;
}
W_RT WCap *Cap_fs_read_only(WCap *fs) {
  WCap *c = cap_new(CAP_FS);
  w_rv_inherit(c, fs);
  w_kept_inherit(c, fs);
  c->root = fs->root ? w_strdup(fs->root) : NULL;
  c->ro = true;
  c->named = fs->named;
  return c;
}
W_RT bool Cap_fs_is_read_only(WCap *fs) { return fs->ro || w_revoked(fs); }
W_RT WIo Cap_fs_read(WCap *fs, WStr *rel) {
  if (w_revoked(fs)) return io_err(1, "fs: revoked");
  if (!fs->root) return fs->named ? w_named_read(rel, -1, 0) : w_named_no(fs, rel);
  if (w_vfs_on) { WIo r; if (w_vfs_fault(fs, "read", rel, NULL, &r)) return r; }
  if (w_vfs_on) return w_vfs_read(fs, rel, 0, INT64_MAX);
  WFsErr e;
  struct stat st;
  char path[W_KEPT_PATH];
  uint64_t h = 0;
  if (fs->kept) {
    h = w_kept_hash(fs, rel);
    WStr *s = w_kept_get(fs, rel, h);
    if (s) return io_ok(s);
  }
  path[0] = 0;
  int fd = w_fs_open_read(w_fs_top(fs->root), fs->root, rel->data, (size_t)rel->len, &st, path, fs->kept ? sizeof path : 0, &e);
  if (fd < 0) return w_fs_fail(&e);
  struct timespec now;
  if (path[0]) clock_gettime(CLOCK_REALTIME, &now);
  WStr *s = read_file(fd, &st);
  close(fd);
  if (path[0]) w_kept_put(fs, rel, h, path, &st, (int64_t)now.tv_sec * 1000000000 + now.tv_nsec, s);
  return io_ok(s);
}
/* Fs.read_at(path, offset, n): up to n bytes from offset, fewer at the end
   of the file and none past it; for reading a file larger than memory a
   piece at a time. The file is opened as for read, each time, so no open
   file outlives the call. */
#define W_READ_AT_MAX ((int64_t)64 << 20)
W_RT WIo Cap_fs_read_at(WCap *fs, WStr *rel, int64_t off, int64_t n) {
  if (w_revoked(fs)) return io_err(1, "fs: revoked");
  if (!fs->root && !fs->named) return w_named_no(fs, rel);
  if (off < 0 || n < 0) return io_err(2, "fs: read_at needs an offset and a count of at least 0");
  if (n > W_READ_AT_MAX) return io_err(2, "fs: read_at reads at most 64 MB at a time");
  if (!fs->root) return w_named_read(rel, off, n);
  if (w_vfs_on) { WIo r; if (w_vfs_fault(fs, "read_at", rel, NULL, &r)) return r; }
  if (w_vfs_on) return w_vfs_read(fs, rel, off, n);
  WFsErr e;
  int fd = w_fs_open(w_fs_top(fs->root), fs->root, rel->data, (size_t)rel->len, W_FS_READ, &e);
  if (fd < 0) return w_fs_fail(&e);
  WStr *s = Str_new(n);
  int64_t got = 0;
  while (got < n) {
    ssize_t k = pread(fd, s->data + got, (size_t)(n - got), (off_t)(off + got));
    if (k < 0 && errno == EINTR) continue;
    if (k < 0) { int err = errno; close(fd); Str_drop(s); char m[1300]; snprintf(m, sizeof m, "fs: `%.*s`: %s", (int)rel->len, rel->data, strerror(err)); return io_err(w_io_kind(err), m); }
    if (k == 0) break;
    got += k;
  }
  close(fd);
  s->len = got;
  s->data[got] = 0;
  return io_ok(s);
}
W_RT WIo w_fs_put(WCap *fs, WStr *rel, WStr *data, int mode) {
  if (w_revoked(fs)) return io_err(1, "fs: revoked");
  if ((fs->root || fs->named) && fs->ro) return io_err(1, "fs: this capability is read-only");
  if (!fs->root) return fs->named ? w_named_write(rel, data, mode) : w_named_no(fs, rel);
  if (w_vfs_on) { WIo r; if (w_vfs_fault(fs, mode == W_FS_WRITE ? "write" : "append", rel, NULL, &r)) return r; }
  if (w_vfs_on) return w_vfs_write(fs, rel, data, mode);
  WFsErr e;
  int fd = w_fs_open(w_fs_top(fs->root), fs->root, rel->data, (size_t)rel->len, mode, &e);
  if (fd < 0) return w_fs_fail(&e);
  int err = w_fs_write_all(fd, data->data, (size_t)data->len);
  close(fd);
  if (err) { char msg[1300]; snprintf(msg, sizeof msg, "fs: `%.*s`: %s", (int)rel->len, rel->data, strerror(err)); return io_err(w_io_kind(err), msg); }
  return io_ok(NULL);
}
W_RT WIo Cap_fs_write(WCap *fs, WStr *rel, WStr *data) { return w_fs_put(fs, rel, data, W_FS_WRITE); }
W_RT WIo Cap_fs_append(WCap *fs, WStr *rel, WStr *data) { return w_fs_put(fs, rel, data, W_FS_APPEND); }
/* The absolute path of `rel`, checked as for writing: for handing to C. */
W_RT WIo Cap_fs_full_path(WCap *fs, WStr *rel) {
  if (w_revoked(fs)) return io_err(1, "fs: revoked");
  if (!fs->root) return w_named_no(fs, rel);
  if (w_vfs_on) return w_vfs_entry(fs, rel, W_FS_FOLLOW | W_FS_CREATE, "is in a test's memory (`virtual Fs`), so it has no path");
  WFsErr e;
  char *p = w_fs_full_path(w_fs_top(fs->root), fs->root, rel->data, (size_t)rel->len, &e);
  if (!p) return w_fs_fail(&e);
  WStr *s = Str_from(p, (int64_t)strlen(p));
  free(p);
  return io_ok(s);
}
W_RT bool Cap_fs_exists(WCap *fs, WStr *rel) {
  if (w_revoked(fs)) return false;
  if (!fs->root) { WNamed *a = fs->named ? w_named(rel) : NULL; return a && (a->fd >= 0 || a->err != ENOENT); }
  if (w_vfs_on) { WFileInfo i; WFsErr e; WIo r; if (w_vfs_fault(fs, "exists", rel, NULL, &r)) { Str_drop(r.msg); return false; } return w_vfs_stat(fs, rel, &i, &e) == 0; }
  WFsErr e; struct stat st;
  return w_fs_stat(w_fs_top(fs->root), fs->root, rel->data, (size_t)rel->len, &st, &e) == 0;
}
W_RT int w_cmp_cstr(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }
W_RT WIo Cap_fs_list(WCap *fs, WStr *rel) {
  if (w_revoked(fs)) return io_err(1, "fs: revoked");
  if (!fs->root) return w_named_no(fs, rel);
  if (w_vfs_on) { WIo r; if (w_vfs_fault(fs, "list", rel, NULL, &r)) return r; }
  if (w_vfs_on) return w_vfs_list(fs, rel);
  WFsErr e;
  DIR *d = w_fs_opendir(w_fs_top(fs->root), fs->root, rel->data, (size_t)rel->len, &e);
  if (!d) return w_fs_fail(&e);
  char **names = NULL; int n = 0;
  struct dirent *de;
  while ((de = readdir(d))) {
    if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
    names = (char **)w_realloc(names, sizeof(char *) * (size_t)(n + 1));
    names[n++] = w_strdup(de->d_name);
  }
  closedir(d);
  if (n > 1) qsort(names, (size_t)n, sizeof(char *), w_cmp_cstr); /* never qsort(NULL, 0): glibc marks it nonnull */
  L_Str *out = L_Str_new(n);
  for (int i = 0; i < n; i++) { L_Str_push(&out, Str_from(names[i], (int64_t)strlen(names[i]))); free(names[i]); }
  free(names);
  return io_ok_ptr(out);
}
/* What std `path.walk` needs of a directory in one go: which one it is, then
   its names in order, a directory's with a `/` after it, with a NUL between
   them. Reading a directory tells what most of its entries are, so only
   links are looked at one by one. Empty when it cannot be read, and in a
   test's memory: `Fs.list` then says why, or does it. */
W_RT WStr *w_fs_dir(WCap *fs, WStr *rel) {
  WFsErr e; struct stat st;
  DIR *d = w_revoked(fs) || !fs->root || w_vfs_on ? NULL : w_fs_opendir(w_fs_top(fs->root), fs->root, rel->data, (size_t)rel->len, &e);
  if (!d) return Str_new(0);
  if (fstat(dirfd(d), &st) != 0) { closedir(d); return Str_new(0); }
  char who[64];
  size_t total = (size_t)snprintf(who, sizeof who, "%llu:%llu", (unsigned long long)st.st_dev, (unsigned long long)st.st_ino);
  char **names = NULL; size_t n = 0, cap = 0;
  struct dirent *de;
  while ((de = readdir(d))) {
    const char *name = de->d_name;
    if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) continue;
    size_t len = strlen(name);
    int type = de->d_type;
    if (type == DT_UNKNOWN && fstatat(dirfd(d), name, &st, AT_SYMLINK_NOFOLLOW) == 0) type = S_ISDIR(st.st_mode) ? DT_DIR : S_ISLNK(st.st_mode) ? DT_LNK : DT_REG;
    if (type == DT_LNK) {
      /* where it leads has to be inside the grant, as for any path */
      size_t rn = (size_t)rel->len;
      char *path = (char *)w_raw(rn + len + 2);
      memcpy(path, rel->data, rn);
      if (rn) path[rn++] = '/';
      memcpy(path + rn, name, len + 1);
      if (w_fs_stat(w_fs_top(fs->root), fs->root, path, rn + len, &st, &e) == 0 && S_ISDIR(st.st_mode)) type = DT_DIR;
      free(path);
    }
    /* the mark goes after the NUL until they are sorted, to sort by name */
    char *item = (char *)w_raw(len + 2);
    memcpy(item, name, len + 1);
    item[len + 1] = type == DT_DIR;
    if (n == cap) { cap = cap ? cap * 2 : 64; names = (char **)w_realloc(names, sizeof(char *) * cap); }
    names[n++] = item;
    total += len + 2;
  }
  closedir(d);
  if (n > 1) qsort(names, n, sizeof(char *), w_cmp_cstr);
  WStr *out = Str_new((int64_t)total);
  char *to = out->data;
  size_t k = strlen(who);
  memcpy(to, who, k); to += k;
  for (size_t i = 0; i < n; i++) {
    k = strlen(names[i]);
    *to++ = 0;
    memcpy(to, names[i], k); to += k;
    if (names[i][k + 1]) *to++ = '/';
    free(names[i]);
  }
  free(names);
  out->len = to - out->data;
  *to = 0;
  return out;
}
/* What std `path.items` gives of a directory: a byte, then for each entry in
   the order of the names its size, its time in milliseconds, what it is (1 a
   file, 2 a directory, 4 a link, 8 may be run), how long its name is, and
   the name. The directory is opened once, and each entry then takes one
   system call, as its name alone cannot lead anywhere else. A link is not
   followed. `only`, unless it is empty, has the names to look at, with a
   NUL after each. Empty where `w_fs_dir` is. */
typedef struct { const char *name; size_t len; int64_t size, time; unsigned char is; } WFsItem;
static int w_cmp_item(const void *a, const void *b) { return strcmp(((const WFsItem *)a)->name, ((const WFsItem *)b)->name); }
W_RT WStr *w_fs_items(WCap *fs, WStr *rel, WStr *only) {
  if (w_revoked(fs) || !fs->root || w_vfs_on) return Str_new(0);
  WFsErr e; struct stat st;
  const char *top = w_fs_top(fs->root), *next = only->data, *end = only->data + only->len;
  int dfd = only->len ? w_fs_dir_plain(top, fs->root, rel->data, (size_t)rel->len) : -1;
  DIR *d = NULL;
  if (dfd < 0) {
    d = w_fs_opendir(top, fs->root, rel->data, (size_t)rel->len, &e);
    if (!d) return Str_new(0);
    dfd = dirfd(d);
  }
  WFsItem *items = NULL; size_t n = 0, cap = 0, total = 1;
  for (;;) {
    const char *name;
    if (only->len) {
      if (next >= end) break;
      name = next;
      size_t len = strnlen(name, (size_t)(end - name));
      next += len + 1;
      /* one name, never a way to somewhere else */
      if (len == 0 || len > NAME_MAX || next > end || memchr(name, '/', len)) continue;
    } else {
      struct dirent *de = readdir(d);
      if (!de) break;
      name = de->d_name;
    }
    if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) continue;
    if (fstatat(dfd, name, &st, AT_SYMLINK_NOFOLLOW) != 0) continue;   /* not there, or gone since */
    if (n == cap) { cap = cap ? cap * 2 : 64; items = (WFsItem *)w_realloc(items, sizeof(WFsItem) * cap); }
    WFsItem *i = &items[n++];
    i->len = strlen(name);
    char *kept = (char *)w_raw(i->len + 1);
    memcpy(kept, name, i->len + 1);
    i->name = kept;
    i->size = (int64_t)st.st_size;
    i->time = lc_mtime_ms(&st);
    i->is = (unsigned char)((S_ISREG(st.st_mode) ? 1 : S_ISDIR(st.st_mode) ? 2 : S_ISLNK(st.st_mode) ? 4 : 0) | (S_ISREG(st.st_mode) && (st.st_mode & S_IXUSR) ? 8 : 0));
    total += 19 + i->len;
  }
  if (d) closedir(d); else close(dfd);
  if (n > 1) qsort(items, n, sizeof(WFsItem), w_cmp_item);
  WStr *out = Str_new((int64_t)total);
  unsigned char *to = (unsigned char *)out->data;
  *to++ = 1;
  for (size_t k = 0; k < n; k++) {
    WFsItem *i = &items[k];
    for (int b = 0; b < 8; b++) *to++ = (unsigned char)((uint64_t)i->size >> (8 * b));
    for (int b = 0; b < 8; b++) *to++ = (unsigned char)((uint64_t)i->time >> (8 * b));
    *to++ = i->is;
    *to++ = (unsigned char)i->len;
    *to++ = (unsigned char)(i->len >> 8);
    memcpy(to, i->name, i->len); to += i->len;
    free((char *)i->name);
  }
  free(items);
  out->len = (int64_t)total;
  out->data[total] = 0;
  return out;
}
/* What std `path.write_new` and `path.make_link` do: `data` in a file that
   was not there or, with `link`, a link with that text. Empty when it went
   well, else 1 for denied or 2 for failed, and why. */
W_RT WStr *w_fs_make(WCap *fs, WStr *rel, WStr *data, int64_t link) {
  WIo r = io_ok(NULL);
  WFsErr e;
  if (w_revoked(fs)) r = io_err(1, "fs: revoked");
  else if ((fs->root || fs->named) && fs->ro) r = io_err(1, "fs: this capability is read-only");
  else if (!fs->root) r = w_named_no(fs, rel);
  else if (link && (!data->len || memchr(data->data, 0, (size_t)data->len))) r = io_err(2, "fs: a symbolic link needs a path to lead to");
  else if (w_vfs_on) {
    WVAt at;
    if (!w_vfs_fault(fs, "write", rel, NULL, &r)) {
      if (link) r = io_err(2, "fs: a test's memory has no symbolic links");
      else {
        pthread_mutex_lock(&w_vfs_mu);
        int bad = w_vfs_at(fs, rel, W_FS_CREATE, &at, &e);
        if (!bad) {
          if (at.node) { bad = 1; w_fs_sys(&e, rel->data, (size_t)rel->len, EEXIST); }
          free(at.norm);
        }
        pthread_mutex_unlock(&w_vfs_mu);
        r = bad ? w_fs_fail(&e) : w_vfs_write(fs, rel, data, W_FS_WRITE);
      }
    }
  } else {
    const char *top = w_fs_top(fs->root);
    int bad = link ? w_fs_make_link(top, fs->root, rel->data, (size_t)rel->len, data->data, &e)
                   : w_fs_write_new(top, fs->root, rel->data, (size_t)rel->len, data->data, (size_t)data->len, &e);
    if (bad) r = w_fs_fail(&e);
  }
  if (r.kind == 0) return Str_new(0);
  WStr *out = Str_new(r.msg->len + 1);
  out->data[0] = (char)('0' + r.kind);
  memcpy(out->data + 1, r.msg->data, (size_t)r.msg->len);
  out->len = r.msg->len + 1;
  out->data[out->len] = 0;
  Str_drop(r.msg);
  return out;
}
W_RT bool Cap_fs_is_dir(WCap *fs, WStr *rel) {
  if (w_revoked(fs)) return false;
  if (!fs->root) { WNamed *a = fs->named ? w_named(rel) : NULL; return a && a->err == EISDIR; }
  if (w_vfs_on) { WFileInfo i; WFsErr e; WIo r; if (w_vfs_fault(fs, "is_dir", rel, NULL, &r)) { Str_drop(r.msg); return false; } return w_vfs_stat(fs, rel, &i, &e) == 0 && i.is_dir; }
  WFsErr e; struct stat st;
  return w_fs_stat(w_fs_top(fs->root), fs->root, rel->data, (size_t)rel->len, &st, &e) == 0 && S_ISDIR(st.st_mode);
}
W_RT WIo Cap_fs_remove(WCap *fs, WStr *rel) {
  if (w_revoked(fs)) return io_err(1, "fs: revoked");
  if ((fs->root || fs->named) && fs->ro) return io_err(1, "fs: this capability is read-only");
  if (!fs->root) return w_named_no(fs, rel);
  if (w_vfs_on) { WIo r; if (w_vfs_fault(fs, "remove", rel, NULL, &r)) return r; }
  if (w_vfs_on) return w_vfs_remove(fs, rel);
  WFsErr e;
  if (w_fs_remove(w_fs_top(fs->root), fs->root, rel->data, (size_t)rel->len, &e) != 0) return w_fs_fail(&e);
  return io_ok(NULL);
}
W_RT WIo Cap_fs_make_dir(WCap *fs, WStr *rel) {
  if (w_revoked(fs)) return io_err(1, "fs: revoked");
  if ((fs->root || fs->named) && fs->ro) return io_err(1, "fs: this capability is read-only");
  if (!fs->root) return w_named_no(fs, rel);
  if (w_vfs_on) { WIo r; if (w_vfs_fault(fs, "make_dir", rel, NULL, &r)) return r; }
  if (w_vfs_on) return w_vfs_make_dir(fs, rel);
  WFsErr e;
  if (w_fs_mkdir(w_fs_top(fs->root), fs->root, rel->data, (size_t)rel->len, &e) != 0) return w_fs_fail(&e);
  return io_ok(NULL);
}
/* Move `from` to `to` in one step, replacing what is at `to` (rename(2));
   never the granted directory itself. */
W_RT WIo Cap_fs_rename(WCap *fs, WStr *from, WStr *to) {
  if (w_revoked(fs)) return io_err(1, "fs: revoked");
  if ((fs->root || fs->named) && fs->ro) return io_err(1, "fs: this capability is read-only");
  if (!fs->root) return w_named_no(fs, from);
  if (w_vfs_on) { WIo r; if (w_vfs_fault(fs, "rename", from, to, &r)) return r; }
  if (w_vfs_on) return w_vfs_rename(fs, from, to);
  WFsErr e;
  if (w_fs_rename(w_fs_top(fs->root), fs->root, from->data, (size_t)from->len, to->data, (size_t)to->len, &e) != 0) return w_fs_fail(&e);
  return io_ok(NULL);
}
/* Fs.copy(from, to): the bytes and the permission bits, through a
   temporary name and a rename, replacing what is at `to`. */
W_RT WIo Cap_fs_copy(WCap *fs, WStr *from, WStr *to) {
  if (w_revoked(fs)) return io_err(1, "fs: revoked");
  if ((fs->root || fs->named) && fs->ro) return io_err(1, "fs: this capability is read-only");
  if (!fs->root) return w_named_no(fs, from);
  if (w_vfs_on) { WIo r; if (w_vfs_fault(fs, "copy", from, to, &r)) return r; }
  if (w_vfs_on) return w_vfs_copy(fs, from, to);
  WFsErr e;
  if (w_fs_copy(w_fs_top(fs->root), fs->root, from->data, (size_t)from->len, to->data, (size_t)to->len, &e) != 0) return w_fs_fail(&e);
  return io_ok(NULL);
}
/* Fs.touch(path): the modified time set to now; an empty file when missing. */
W_RT WIo Cap_fs_touch(WCap *fs, WStr *rel) {
  if (w_revoked(fs)) return io_err(1, "fs: revoked");
  if ((fs->root || fs->named) && fs->ro) return io_err(1, "fs: this capability is read-only");
  if (!fs->root) return w_named_no(fs, rel);
  if (w_vfs_on) { WIo r; if (w_vfs_fault(fs, "touch", rel, NULL, &r)) return r; }
  if (w_vfs_on) return w_vfs_write(fs, rel, NULL, W_FS_APPEND);
  WFsErr e;
  if (w_fs_touch(w_fs_top(fs->root), fs->root, rel->data, (size_t)rel->len, &e) != 0) return w_fs_fail(&e);
  return io_ok(NULL);
}
/* Fs.set_executable(path, on): all three execute bits set or cleared. */
W_RT WIo Cap_fs_set_executable(WCap *fs, WStr *rel, bool on) {
  if (w_revoked(fs)) return io_err(1, "fs: revoked");
  if ((fs->root || fs->named) && fs->ro) return io_err(1, "fs: this capability is read-only");
  if (!fs->root) return w_named_no(fs, rel);
  if (w_vfs_on) { WIo r; if (w_vfs_fault(fs, "set_executable", rel, NULL, &r)) return r; }
  if (w_vfs_on) return w_vfs_entry(fs, rel, W_FS_FOLLOW | W_FS_EXIST, NULL);
  WFsErr e;
  if (w_fs_set_executable(w_fs_top(fs->root), fs->root, rel->data, (size_t)rel->len, on, &e) != 0) return w_fs_fail(&e);
  return io_ok(NULL);
}
/* Fs.read_link(path): the link's own text, not followed. */
W_RT WIo Cap_fs_read_link(WCap *fs, WStr *rel) {
  if (w_revoked(fs)) return io_err(1, "fs: revoked");
  if (!fs->root) return w_named_no(fs, rel);
  if (w_vfs_on) { WIo r; if (w_vfs_fault(fs, "read_link", rel, NULL, &r)) return r; }
  if (w_vfs_on) return w_vfs_entry(fs, rel, W_FS_EXIST, "is not a symbolic link");
  WFsErr e;
  size_t n;
  char *t = w_fs_read_link(w_fs_top(fs->root), fs->root, rel->data, (size_t)rel->len, &n, &e);
  if (!t) return w_fs_fail(&e);
  WStr *s = Str_from(t, (int64_t)n);
  free(t);
  return io_ok(s);
}
W_RT WIo Cap_fs_info(WCap *fs, WStr *rel) {
  if (w_revoked(fs)) return io_err(1, "fs: revoked");
  if (!fs->root) return fs->named ? w_named_info(rel) : w_named_no(fs, rel);
  if (w_vfs_on) {
    WFsErr e; WIo r; if (w_vfs_fault(fs, "info", rel, NULL, &r)) return r; WFileInfo got;
    if (w_vfs_stat(fs, rel, &got, &e) != 0) return w_fs_fail(&e);
    WFileInfo *i = (WFileInfo *)w_raw(sizeof(WFileInfo));
    *i = got;
    return io_ok_ptr(i);
  }
  WFsErr e; struct stat st;
  if (w_fs_stat(w_fs_top(fs->root), fs->root, rel->data, (size_t)rel->len, &st, &e) != 0) return w_fs_fail(&e);
  WFileInfo *i = (WFileInfo *)w_raw(sizeof(WFileInfo));
  i->size = (int64_t)st.st_size;
  i->mtime_ms = lc_mtime_ms(&st);
  i->is_file = S_ISREG(st.st_mode);
  i->is_dir = S_ISDIR(st.st_mode);
  return io_ok_ptr(i);
}
int w_virtual;
int64_t w_vnow_ns;
W_RT void w_virtual_start(void) { w_virtual = 1; }
W_RT int64_t Cap_now_ms(void) {
  if (w_virtual) return W_VIRTUAL_START_MS + __atomic_load_n(&w_vnow_ns, __ATOMIC_ACQUIRE) / 1000000;
  struct timeval tv; gettimeofday(&tv, NULL); return (int64_t)tv.tv_sec * 1000 + tv.tv_usec / 1000;
}
W_RT int64_t Cap_now_ns(void) {
  if (w_virtual) return W_VIRTUAL_START_MS * 1000000 + __atomic_load_n(&w_vnow_ns, __ATOMIC_ACQUIRE);
  struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); return (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}
/* Clock.zone_data(name) and Clock.zone_name(): the system's time zone
   database, which says what a moment is called in a place, as the clock
   says what moment it is. A zone is read by its name alone, from the
   directories below, and only a TZif file is given: nothing else the
   system keeps can be read through a Clock. The OS sandbox allows these
   directories and /etc/localtime (limen_sandbox.h: /usr and /etc, and
   /private/var/db on macOS, where the database is). */
#define W_ZONE_MAX (1 << 20)
static const char *const w_zone_dirs[] = { "/usr/share/zoneinfo", "/var/db/timezone/zoneinfo", "/usr/lib/zoneinfo",
                                           "/usr/share/lib/zoneinfo", "/etc/zoneinfo", NULL };
/* letters, digits and / _ - + only: no dot, so no `..`; not absolute */
static int w_zone_name_ok(const char *s, size_t n) {
  if (n == 0 || n > 255 || s[0] == '/') return 0;
  for (size_t i = 0; i < n; i++) {
    unsigned char c = (unsigned char)s[i];
    if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '/' || c == '_' || c == '-' || c == '+')) return 0;
  }
  return 1;
}
/* The bytes of the TZif file at path: NULL when it cannot be read (errno
   says why) or is not one (errno 0). */
static WStr *w_zone_read(const char *path) {
  int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOCTTY);
  if (fd < 0) return NULL;
  struct stat st;
  if (fstat(fd, &st) != 0) { int e = errno; close(fd); errno = e; return NULL; }
  if (!S_ISREG(st.st_mode) || st.st_size < 44 || st.st_size > W_ZONE_MAX) { close(fd); errno = 0; return NULL; }
  int64_t size = (int64_t)st.st_size;
  WStr *s = Str_new(size);
  int64_t got = 0;
  while (got < size) {
    ssize_t k = read(fd, s->data + got, (size_t)(size - got));
    if (k < 0 && errno == EINTR) continue;
    if (k < 0) { int e = errno; close(fd); Str_drop(s); errno = e; return NULL; }
    if (k == 0) break;
    got += k;
  }
  close(fd);
  s->len = got;
  s->data[got] = 0;
  if (got < 44 || memcmp(s->data, "TZif", 4) != 0) { Str_drop(s); errno = 0; return NULL; }
  return s;
}
/* The TZ variable as the C library reads it: NULL when it leaves the local
   zone to /etc/localtime (unset, `:` alone, or naming /etc/localtime
   itself), "UTC" when it is set but empty, else what follows a leading `:`. */
static const char *w_zone_tz(void) {
  const char *tz = getenv("TZ");
  if (!tz) return NULL;
  if (!*tz) return "UTC";
  if (*tz == ':') tz++;
  if (!*tz || strcmp(tz, "/etc/localtime") == 0) return NULL;
  return tz;
}
/* The local zone's name as the system gives it, into buf: the TZ variable
   when it is set (a path gives what follows `zoneinfo/` in it), else where
   /etc/localtime links to, else /etc/timezone's line. Empty when the system
   does not name it. A TZ that is a POSIX rule ("CET-1CEST,M3.5.0,M10.5.0/3")
   is given as it is, for the time module to read. */
static void w_zone_local(char *buf, size_t cap) {
  buf[0] = 0;
  const char *tz = w_zone_tz();
  char link[PATH_MAX];
  const char *from = NULL;
  if (tz) {
    if (*tz != '/') { snprintf(buf, cap, "%s", tz); return; }
    from = tz;
  } else {
    ssize_t k = readlink("/etc/localtime", link, sizeof link - 1);
    if (k > 0) { link[k] = 0; from = link; }
  }
  if (from) {
    const char *at = NULL;
    for (const char *q = strstr(from, "zoneinfo/"); q; q = strstr(q + 1, "zoneinfo/")) at = q;
    if (at) snprintf(buf, cap, "%s", at + 9);
    return;
  }
  FILE *f = fopen("/etc/timezone", "r");
  if (!f) return;
  if (fgets(buf, (int)cap, f)) buf[strcspn(buf, "\r\n \t")] = 0; else buf[0] = 0;
  fclose(f);
}
/* a POSIX TZ rule's bytes: printable ASCII without spaces (a rule's `/`
   gives a change's time; a TZ that starts with `/` is a path, not a rule) */
static int w_zone_rule_ok(const char *s, size_t n) {
  if (n == 0 || n > 255 || s[0] == '/') return 0;
  for (size_t i = 0; i < n; i++)
    if (s[i] <= ' ' || s[i] > '~') return 0;
  return 1;
}
W_RT WStr *Cap_zone_name(void) {
  w_from_outside();
  char name[PATH_MAX];
  w_zone_local(name, sizeof name);
  size_t n = strlen(name);
  if (!w_zone_name_ok(name, n) && !(w_zone_tz() && w_zone_rule_ok(name, n))) name[0] = 0;
  return Str_from(name, (int64_t)strlen(name));
}
/* Clock.zone_data(name): the TZif file of a zone of the system's database.
   An empty name asks for the local zone: the one TZ names when it is set,
   else /etc/localtime, and no bytes at all when the system has neither (it
   then runs on UTC, as the C library has it). */
W_RT WIo Cap_zone_data(WStr *name) {
  w_from_outside();
  char local[PATH_MAX];
  char m[700];
  const char *nm = name->data;
  size_t n = (size_t)name->len;
  if (n == 0) {
    const char *tz = w_zone_tz();
    if (tz && strcmp(getenv("TZ"), "") == 0) return io_ok(Str_new(0));
    if (!tz) {
      WStr *s = w_zone_read("/etc/localtime");
      if (s) return io_ok(s);
      if (errno == ENOENT) return io_ok(Str_new(0));
      snprintf(m, sizeof m, "time: /etc/localtime: %s", errno ? strerror(errno) : "not a TZif zone file");
      return io_err(2, m);
    }
    w_zone_local(local, sizeof local);
    if (!w_zone_name_ok(local, strlen(local))) {
      snprintf(m, sizeof m, "time: TZ is `%.300s`, which does not name a zone of the system's database", tz);
      return io_err(2, m);
    }
    nm = local;
    n = strlen(local);
  }
  if (!w_zone_name_ok(nm, n)) {
    snprintf(m, sizeof m, "time: `%.300s` is not a zone name", nm);
    return io_err(2, m);
  }
  int err = ENOENT;
  for (int i = 0; w_zone_dirs[i]; i++) {
    char path[PATH_MAX];
    snprintf(path, sizeof path, "%s/%.*s", w_zone_dirs[i], (int)n, nm);
    WStr *s = w_zone_read(path);
    if (s) return io_ok(s);
    if (errno != ENOENT && errno != ENOTDIR) err = errno;
  }
  if (err == ENOENT) snprintf(m, sizeof m, "time: no zone `%.*s` in the system's zone database", (int)n, nm);
  else if (err == 0) snprintf(m, sizeof m, "time: `%.*s` is not a TZif zone file", (int)n, nm);
  else snprintf(m, sizeof m, "time: zone `%.*s`: %s", (int)n, nm, strerror(err));
  return io_err(w_io_kind(err), m);
}
#if defined(__aarch64__) || defined(__arm64__)
__asm__(
  ".text\n.globl " W_ASM_SYM(w_ctx_switch) "\n.p2align 2\n" W_ASM_SYM(w_ctx_switch) ":\n"
  "  sub sp, sp, #160\n"
  "  stp x19, x20, [sp, #0]\n  stp x21, x22, [sp, #16]\n  stp x23, x24, [sp, #32]\n"
  "  stp x25, x26, [sp, #48]\n  stp x27, x28, [sp, #64]\n  stp x29, x30, [sp, #80]\n"
  "  stp d8, d9, [sp, #96]\n  stp d10, d11, [sp, #112]\n  stp d12, d13, [sp, #128]\n  stp d14, d15, [sp, #144]\n"
  "  mov x9, sp\n  str x9, [x0]\n  mov sp, x1\n"
  "  ldp x19, x20, [sp, #0]\n  ldp x21, x22, [sp, #16]\n  ldp x23, x24, [sp, #32]\n"
  "  ldp x25, x26, [sp, #48]\n  ldp x27, x28, [sp, #64]\n  ldp x29, x30, [sp, #80]\n"
  "  ldp d8, d9, [sp, #96]\n  ldp d10, d11, [sp, #112]\n  ldp d12, d13, [sp, #128]\n  ldp d14, d15, [sp, #144]\n"
  "  add sp, sp, #160\n  ret\n"
  ".globl " W_ASM_SYM(w_ctx_tramp) "\n.p2align 2\n" W_ASM_SYM(w_ctx_tramp) ":\n"
  "  mov x0, x19\n  bl " W_ASM_SYM(w_fiber_main) "\n  brk #0\n");
W_RT void w_frame_init(void **frame, WFiber *f) {
  memset(frame, 0, sizeof(void *) * W_FRAME_WORDS);
  frame[0] = f;                         /* x19 -> argument of the trampoline */
  frame[11] = (void *)w_ctx_tramp;      /* x30 */
}
#elif defined(__x86_64__)
__asm__(
  ".text\n.globl " W_ASM_SYM(w_ctx_switch) "\n" W_ASM_SYM(w_ctx_switch) ":\n"
  "  pushq %rbp\n  pushq %rbx\n  pushq %r12\n  pushq %r13\n  pushq %r14\n  pushq %r15\n"
  "  movq %rsp, (%rdi)\n  movq %rsi, %rsp\n"
  "  popq %r15\n  popq %r14\n  popq %r13\n  popq %r12\n  popq %rbx\n  popq %rbp\n  ret\n"
  ".globl " W_ASM_SYM(w_ctx_tramp) "\n" W_ASM_SYM(w_ctx_tramp) ":\n"
  "  movq %r12, %rdi\n  call " W_ASM_SYM(w_fiber_main) "\n  ud2\n");
W_RT void w_frame_init(void **frame, WFiber *f) {
  memset(frame, 0, sizeof(void *) * W_FRAME_WORDS);
  frame[3] = f;                         /* r12 */
  frame[6] = (void *)w_ctx_tramp;       /* return address */
}
#endif
WWorker *w_workers[W_MAX_WORKERS];
int w_nworkers;
__thread WWorker *w_self_tls;
static int w_is_worker(void) { return w_self_tls != NULL; }
pthread_mutex_t w_global_mu = PTHREAD_MUTEX_INITIALIZER;
WFiber *w_global_head, *w_global_tail;
int64_t w_global_n;
int64_t w_nidle;
int64_t w_nspinning;
/* Who watches the sockets: each worker has a poller of its own (epoll, or a
   kqueue) and runs the tasks of the sockets in it. One with nothing to run
   sleeps in its poller, until a socket is ready, its next timer is due or
   another worker has work for it (w_wake_one). So a busy server's workers
   share nothing on the way from a request to the next. What a worker leaves
   undone while one task keeps it busy, the monitor finds (w_monitor).
   w_waking of the sleeping workers have been told to wake and are not up
   yet. w_missed: work was queued while nobody could be told, so the next
   worker about to sleep has to look at everyone's queues first. */
static int64_t w_waking;
static int w_missed;
static int w_last_asleep;   /* where to start looking for a sleeping worker */
W_RT WFiber *w_poll_net(WWorker *w);
W_RT int w_io_waiting(void);
static WFiber *w_sleep(WWorker *w, int is_main, int looked, int *counted);
static void w_uring_flush(WWorker *w);
static void w_uring_tick(WWorker *w);
static void w_uring_settle(int fd);
int64_t w_io_waiters;
int w_main_done;
/* reserved, not committed: a stack takes memory only as deep as it is used.
   8 MB, as a thread gets, holds a compiler pass over a match of thousands
   of arms (an `else if` chain as deep as it is long) */
size_t w_stack_size = (size_t)8 * 1024 * 1024;
/* What a task of `limen` itself gets: its passes recurse once per link of a
   chain (`x.f().g()`), which may have 50,000, so a task gets as much as main
   does. Such a stack is mapped for its task alone, not kept for the next */
#ifdef LIMEN_TOOL
static size_t w_task_stack = (size_t)1 << 30;
#else
#define w_task_stack w_stack_size
#endif

/* A fiber may resume on another thread, so the worker is never cached
   across a switch: always read it through this function. */
__attribute__((noinline)) W_RT WWorker *w_self(void) {
  WWorker *w = w_self_tls;
  __asm__ volatile("" ::: "memory");
  return w;
}

/* ---------- `--profile` ---------- */

static __thread int32_t w_prof_cur;
static const char *const *w_prof_names;
static int64_t *w_prof_calls, *w_prof_samples;
static int32_t w_prof_n;
static int64_t w_prof_t0;

W_TLS_FN int32_t w_prof_get(void) { return w_prof_cur; }
W_TLS_FN void w_prof_set(int32_t v) { w_prof_cur = v; }
W_TLS_FN int32_t w_prof_enter(int32_t id) {
  int32_t prev = w_prof_cur;
  if (w_prof_calls) __atomic_add_fetch(&w_prof_calls[id], 1, __ATOMIC_RELAXED);
  w_prof_cur = id;
  return prev;
}
W_TLS_FN void w_prof_leave(int32_t *prev) { w_prof_cur = *prev; }
#ifndef LIMEN_ONE /* the profiler's timer, fibers, the scheduler, its threads and stack-overflow handler: the WebAssembly build has its own (end of this file) */
static void w_prof_tick(int sig) {
  (void)sig;
  int32_t c = w_prof_cur;
  if (c >= 0 && c < w_prof_n) __atomic_add_fetch(&w_prof_samples[c], 1, __ATOMIC_RELAXED);
}
static int w_prof_cmp(const void *a, const void *b) {
  int64_t x = w_prof_samples[*(const int32_t *)a], y = w_prof_samples[*(const int32_t *)b];
  return x < y ? 1 : x > y ? -1 : *(const int32_t *)a - *(const int32_t *)b;
}
static void w_prof_report(void) {
  struct itimerval off; memset(&off, 0, sizeof off);
  setitimer(ITIMER_PROF, &off, NULL);
  int64_t total = 0;
  for (int32_t i = 0; i < w_prof_n; i++) total += w_prof_samples[i];
  int32_t *order = malloc(sizeof(int32_t) * (size_t)w_prof_n);
  if (!order) return;
  for (int32_t i = 0; i < w_prof_n; i++) order[i] = i;
  qsort(order, (size_t)w_prof_n, sizeof(int32_t), w_prof_cmp);
  /* the CPU the process used, shared out by the samples: the timer's
     period is a request the system rounds */
  struct rusage ru; getrusage(RUSAGE_SELF, &ru);
  double cpu = (double)ru.ru_utime.tv_sec + (double)ru.ru_utime.tv_usec / 1e6 + (double)ru.ru_stime.tv_sec + (double)ru.ru_stime.tv_usec / 1e6;
  double wall = (double)(w_mono_ns() - w_prof_t0) / 1e9;
  fprintf(stderr, "\nprofile: %.2f s of CPU in %.2f s, %lld samples\n", cpu, wall, (long long)total);
  fprintf(stderr, "  %9s %6s %12s  %s\n", "own CPU", "", "calls", "function");
  int shown = 0;
  for (int32_t k = 0; k < w_prof_n && shown < 25; k++) {
    int32_t i = order[k];
    if (w_prof_samples[i] == 0 && w_prof_calls[i] == 0) continue;
    if (w_prof_samples[i] == 0 && shown >= 10) continue;
    double share = total ? (double)w_prof_samples[i] / (double)total : 0.0;
    fprintf(stderr, "  %7.3f s %5.1f%% %12lld  %s\n", share * cpu, 100.0 * share, (long long)w_prof_calls[i], w_prof_names[i]);
    shown++;
  }
  free(order);
}
/* Called at the start of main in a program built with --profile. Index 0
   is "runtime and C": time outside any Limen function. */
W_RT void w_prof_start(const char *const *names, int64_t *calls, int64_t *samples, int32_t n) {
  w_prof_names = names; w_prof_calls = calls; w_prof_samples = samples; w_prof_n = n;
  w_prof_t0 = w_mono_ns();
  struct sigaction sa; memset(&sa, 0, sizeof sa);
  sa.sa_handler = w_prof_tick; sa.sa_flags = SA_RESTART;
  sigemptyset(&sa.sa_mask);
  sigaction(SIGPROF, &sa, NULL);
  struct itimerval t; memset(&t, 0, sizeof t);
  t.it_interval.tv_usec = 1000; t.it_value.tv_usec = 1000;
  setitimer(ITIMER_PROF, &t, NULL);
  atexit(w_prof_report);
}

W_RT void w_switch(WFiber *from, WFiber *to, int from_exiting) {
  /* with --profile, the function each task is in goes with it (w_prof_calls
     is set before any other thread starts, and never again) */
  int prof = w_prof_calls != NULL;
  if (prof) from->prof = w_prof_get();
#ifdef W_ASAN
  void *fake = NULL;
  __sanitizer_start_switch_fiber(from_exiting ? NULL : &fake, to->asan_bottom, to->asan_size);
#else
  (void)from_exiting;
#endif
#ifdef W_TSAN
  __tsan_switch_to_fiber(to->tsan, 0);
#endif
  w_ctx_switch(&from->sp, to->sp);
  if (prof) w_prof_set(from->prof);   /* this thread's, which may not be the one before the switch */
#ifdef W_ASAN
  {
    WWorker *w = w_self();
    if (from == &w->sched) __sanitizer_finish_switch_fiber(fake, NULL, NULL);
    else __sanitizer_finish_switch_fiber(fake, &w->sched.asan_bottom, &w->sched.asan_size);
  }
#endif
}

/* A stack is `guard` unusable bytes, then its own: running past its end
   faults (w_stack_fault). */
static size_t w_guard_size(void) {
  static size_t g;
  if (!g) { size_t page = (size_t)sysconf(_SC_PAGESIZE); g = (W_GUARD_BYTES + page - 1) / page * page; }
  return g;
}
static void w_stack_none(void) { fputs("panic: cannot allocate a task stack\n", stderr); exit(1); }
static void w_guard_none(void) {
  fputs("panic: cannot protect a task stack\n", stderr);
#ifdef __linux__
  if (errno == ENOMEM) fputs("  the process has as many memory mappings as vm.max_map_count allows\n", stderr);
#endif
  exit(1);
}

#ifdef __linux__
/* Linux allows a process 65530 memory mappings (vm.max_map_count), and a
   stack with a protected guard of its own takes two. So that a program can
   have more tasks than half of that waiting, their stacks lie side by side
   in slabs, each one mapping, and the guards take none of their own:

   - Linux 6.13 and later mark pages as guards inside a mapping
     (MADV_GUARD_INSTALL). The mark stays when the stack is given back.
   - Before that a guard is an mprotect, which splits the slab in two more
     mappings. The first w_guards_max stacks keep theirs. The others are
     `bare`: only a task that runs can overflow its stack, so theirs is
     protected when a worker switches to the task and open again, joining
     the mappings, when it switches away. That is two calls to the kernel
     each time such a task runs. */
#define W_MADV_GUARD_INSTALL 102
#define W_MADV_POPULATE_READ 22
#define W_STACK_SLAB 128
struct WStackSlab {
  WStackSlab *next, *prev;                   /* the slabs with a free stack */
  char *map; size_t size, each;
  int n, nfree;
  uint8_t free[W_STACK_SLAB];             /* which are, the next to use last */
  uint8_t guard[W_STACK_SLAB];            /* 0 none, W_GUARD_MARK or W_GUARD_PROT; its stack's owner's to change */
};
enum { W_GUARD_MARK = 1, W_GUARD_PROT = 2 };
static pthread_mutex_t w_stkslab_mu = PTHREAD_MUTEX_INITIALIZER;
static WStackSlab *w_stkslabs;                  /* these three under w_stkslab_mu */
static int w_stkslab_made;
static int w_stkslab_empty;                /* a slab none of whose stacks is used is kept, for the next tasks */
static int w_guard_mark = -1;           /* whether the kernel marks guards; -1: not tried yet */
static int64_t w_guards, w_guards_max = -1;

static void w_stkslab_link(WStackSlab *s) {
  s->prev = NULL; s->next = w_stkslabs;
  if (w_stkslabs) w_stkslabs->prev = s;
  w_stkslabs = s;
}
static void w_stkslab_unlink(WStackSlab *s) {
  if (s->prev) s->prev->next = s->next; else w_stkslabs = s->next;
  if (s->next) s->next->prev = s->prev;
}
static WStackSlab *w_stkslab_new(size_t each) {
  int n = 8 << (w_stkslab_made < 4 ? w_stkslab_made : 4);
  while (n > 1 && (size_t)n * each > (size_t)1 << 31) n /= 2;
  char *map;
  while ((map = (char *)mmap(NULL, (size_t)n * each, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0)) == MAP_FAILED) {
    if (n == 1) w_stack_none();
    n /= 2;                             /* a limit on address space, or strict overcommit */
  }
#ifdef MADV_NOHUGEPAGE
  /* side by side, the top of each stack could be given a 2 MB page */
  madvise(map, (size_t)n * each, MADV_NOHUGEPAGE);
#endif
  /* with a page touched before the first mprotect splits the slab, the
     kernel sees its parts as of one origin, and can join them again */
  *(volatile char *)map = 0;
  WStackSlab *s = (WStackSlab *)w_raw(sizeof(WStackSlab));
  memset(s, 0, sizeof *s);
  s->map = map; s->size = (size_t)n * each; s->each = each; s->n = s->nfree = n;
  for (int i = 0; i < n; i++) s->free[i] = (uint8_t)i;
  w_stkslab_made++;
  return s;
}
/* Whether the kernel marks guards, tried on the first. Some emulators take
   any advice and do nothing, so the kernel must also refuse to fill the
   guard with pages (MADV_POPULATE_READ: EFAULT). It is not asked with a call
   that reads a path there: Rosetta, which runs x86-64 containers on Macs,
   reads the path itself and dies of it. */
static int w_guard_marked(char *at, size_t guard) {
  int how = __atomic_load_n(&w_guard_mark, __ATOMIC_RELAXED);
  if (how == 0) return 0;
  if (madvise(at, guard, W_MADV_GUARD_INSTALL) == 0 && (how == 1 || (madvise(at, guard, W_MADV_POPULATE_READ) != 0 && errno == EFAULT))) {
    if (how != 1) __atomic_store_n(&w_guard_mark, 1, __ATOMIC_RELAXED);
    return 1;
  }
  __atomic_store_n(&w_guard_mark, 0, __ATOMIC_RELAXED);
  return 0;
}
/* How many guards to protect for good: three quarters of the mappings go to
   them, and the rest is left to the program and the libraries it uses. */
static int64_t w_guards_allowed(void) {
  int64_t most = __atomic_load_n(&w_guards_max, __ATOMIC_RELAXED);
  if (most >= 0) return most;
  long long maps = 65530;               /* what it is unless changed; the sandbox may hide it */
  FILE *f = fopen("/proc/sys/vm/max_map_count", "re");
  if (f) { if (fscanf(f, "%lld", &maps) != 1 || maps < 0) maps = 65530; fclose(f); }
  most = maps / 8 * 3;
  __atomic_store_n(&w_guards_max, most, __ATOMIC_RELAXED);
  return most;
}
static char *w_stkslab_take(WFiber *f, size_t each, size_t guard) {
  w_mu_lock(&w_stkslab_mu);
  WStackSlab *s = w_stkslabs;
  if (!s) { s = w_stkslab_new(each); w_stkslab_link(s); }
  else if (s->nfree == s->n) w_stkslab_empty = 0;
  int i = s->free[--s->nfree];
  if (!s->nfree) w_stkslab_unlink(s);
  pthread_mutex_unlock(&w_stkslab_mu);
  char *map = s->map + (size_t)i * each;
  if (!s->guard[i]) {
    if (w_guard_marked(map, guard)) s->guard[i] = W_GUARD_MARK;
    else if (__atomic_add_fetch(&w_guards, 1, __ATOMIC_RELAXED) <= w_guards_allowed() && mprotect(map, guard, PROT_NONE) == 0) s->guard[i] = W_GUARD_PROT;
    else __atomic_sub_fetch(&w_guards, 1, __ATOMIC_RELAXED);
  }
  f->slab = s; f->bare = !s->guard[i];
  return map;
}
static void w_stkslab_give(WStackSlab *s, char *map, size_t guard) {
  madvise(map + guard, s->each - guard, MADV_DONTNEED);
  w_mu_lock(&w_stkslab_mu);
  s->free[s->nfree++] = (uint8_t)((size_t)(map - s->map) / s->each);
  if (s->nfree == 1) w_stkslab_link(s);
  int drop = 0;
  if (s->nfree == s->n) {
    if (w_stkslab_empty) { drop = 1; w_stkslab_unlink(s); }
    else w_stkslab_empty = 1;
  }
  pthread_mutex_unlock(&w_stkslab_mu);
  if (!drop) return;
  munmap(s->map, s->size);
  int64_t had = 0;
  for (int i = 0; i < s->n; i++) had += s->guard[i] == W_GUARD_PROT;
  if (had) __atomic_sub_fetch(&w_guards, had, __ATOMIC_RELAXED);
  free(s);
}
static inline void w_bare_guard(WFiber *f, int on) {
  if (__builtin_expect(f->bare, 0) && mprotect(f->map, w_guard_size(), on ? PROT_NONE : PROT_READ | PROT_WRITE) != 0) w_guard_none();
}
#else
#define w_bare_guard(f, on) ((void)0)
#endif

/* A task's stack is mapped when the task first runs, not when it is
   started: a loop starting a million tasks holds a million small structs,
   not a million stacks. A worker keeps up to W_POOL_MAX default-size stacks
   of finished fibers and gives them to the next fibers it runs: an mmap, an
   mprotect and a munmap per task cost more than a short task does. Giving
   one back stops every processor the program runs on for a moment, so more
   are kept while tasks come and go. A kept stack keeps the pages it touched:
   beyond W_POOL_KEEP only those that used little are kept, and only until
   the worker has had nothing to do for a while (w_sleep). The link to the
   next kept stack is stored (WKeptStack) at the bottom of the stack's usable part.
   A worker may finish more fibers than it starts, as with connections that
   come in on one and end on others: a full pool passes half of itself on to
   w_stk_spare, where an empty one looks first. */
#define W_POOL_MAX 256
#define W_POOL_KEEP 16
#define W_POOL_USED 32768   /* what counts as little */
#define W_POOL_NS 200000000
#define W_POOL_SPARE 4096
typedef struct { char *next; WStackSlab *slab; int bare; } WKeptStack;
#ifdef __linux__
static pthread_mutex_t w_stk_spare_mu = PTHREAD_MUTEX_INITIALIZER;
static char *w_stk_spare;     /* these two under w_stk_spare_mu */
static int w_stk_spare_n;
/* n stacks from the front of one chain to the front of another */
static void w_stk_move(char **from, char **to, int n, size_t guard) {
  if (n <= 0) return;
  char *first = *from, *last = first;
  while (--n > 0) last = ((WKeptStack *)(last + guard))->next;
  *from = ((WKeptStack *)(last + guard))->next;
  ((WKeptStack *)(last + guard))->next = *to;
  *to = first;
}
/* Half of a full pool, if there is room for it. */
static void w_pool_pass(WWorker *w) {
  w_mu_lock(&w_stk_spare_mu);
  int n = w->npool / 2;
  if (w_stk_spare_n + n <= W_POOL_SPARE) {
    w_stk_move(&w->pool, &w_stk_spare, n, w_guard_size());
    __atomic_store_n(&w_stk_spare_n, w_stk_spare_n + n, __ATOMIC_RELAXED);
    w->npool -= n;
  }
  pthread_mutex_unlock(&w_stk_spare_mu);
}
/* A few of them for an empty pool. */
static void w_pool_fill(WWorker *w) {
  if (!__atomic_load_n(&w_stk_spare_n, __ATOMIC_RELAXED)) return;
  w_mu_lock(&w_stk_spare_mu);
  int n = w_stk_spare_n < W_POOL_KEEP ? w_stk_spare_n : W_POOL_KEEP;
  w_stk_move(&w_stk_spare, &w->pool, n, w_guard_size());
  __atomic_store_n(&w_stk_spare_n, w_stk_spare_n - n, __ATOMIC_RELAXED);
  w->npool += n;
  pthread_mutex_unlock(&w_stk_spare_mu);
}
#endif
W_RT WFiber *w_fiber_new(void (*entry)(void *), void *arg, size_t size) {
  WFiber *f = (WFiber *)w_alloc(sizeof(WFiber));
  memset(f, 0, sizeof *f);
  f->entry = entry; f->arg = arg; f->want = size; f->poolable = size == w_stack_size;
  w_count_fiber(1);
  return f;
}

/* Give a fiber that has not run yet its stack, on the worker about to run it. */
W_RT void w_fiber_stack(WFiber *f) {
  size_t page = (size_t)sysconf(_SC_PAGESIZE);
  size_t size = (f->want + page - 1) / page * page;
  size_t guard = w_guard_size();
  size_t total = size + guard;          /* guard region at the low end */
  WWorker *w = w_self();
  char *map;
#ifdef __linux__
  if (f->poolable && w && !w->pool) w_pool_fill(w);
#endif
  if (f->poolable && w && w->pool) {
    map = w->pool;
#ifdef W_ASAN
    /* the frames of the fiber that ran here last may have left redzones */
    ASAN_UNPOISON_MEMORY_REGION(map + guard, size);
#endif
    WKeptStack *k = (WKeptStack *)(map + guard);
    f->slab = k->slab; f->bare = k->bare;
    w->pool = k->next; w->npool--;
#ifdef __linux__
  } else if (f->poolable) {
    map = w_stkslab_take(f, total, guard);
#ifdef W_ASAN
    ASAN_UNPOISON_MEMORY_REGION(map + guard, size);
#endif
#endif
  } else {
    /* main's is reserved, not used: without MAP_NORESERVE Linux refuses it
       where memory and swap together are smaller (a machine of 1 GB) */
    map = (char *)mmap(NULL, total, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0);
    if (map == MAP_FAILED) w_stack_none();
    if (mprotect(map, guard, PROT_NONE) != 0) w_guard_none();
  }
  f->map = map; f->map_size = total;
  char *top = map + total;
  top = (char *)((uintptr_t)top & ~(uintptr_t)15);
  void **frame = (void **)(top - sizeof(void *) * W_FRAME_WORDS);
  w_frame_init(frame, f);
  f->sp = frame;
#ifdef W_ASAN
  f->asan_bottom = map + guard; f->asan_size = size;
#endif
#ifdef W_TSAN
  f->tsan = __tsan_create_fiber(0);
#endif
}

static int w_pool_takes(WWorker *w, WFiber *f) {
  if (w->npool < W_POOL_KEEP) return 1;
#ifdef __linux__
  size_t guard = w_guard_size();
  if (f->map_size <= guard + 2 * W_POOL_USED) return 0;
  /* A page that nothing was written to reads as zeros and costs no memory,
     so what is there tells how deep the stack was used, without a system
     call. One that was passed over (a large array nobody filled) looks
     unused too: then a little more is kept. */
#ifndef W_ASAN
  size_t page = (size_t)sysconf(_SC_PAGESIZE);
  const uint64_t *at = (const uint64_t *)((uintptr_t)(f->map + f->map_size - W_POOL_USED) / page * page);
  uint64_t any = 0;
  for (size_t i = 0; i < page / sizeof *at; i++) any |= at[i];
  if (any) return 0;
#endif
  if (w->npool >= W_POOL_MAX) w_pool_pass(w);
  return w->npool < W_POOL_MAX;
#else
  return 0;
#endif
}
static int w_pool_spare(void) {
#ifdef __linux__
  return __atomic_load_n(&w_stk_spare_n, __ATOMIC_RELAXED) > 0;
#else
  return 0;
#endif
}
/* Give back what the pool holds beyond W_POOL_KEEP, and what is spare. */
static void w_pool_trim(WWorker *w) {
#ifdef __linux__
  size_t guard = w_guard_size();
  while (w->npool > W_POOL_KEEP) {
    char *map = w->pool;
    WStackSlab *slab = ((WKeptStack *)(map + guard))->slab;
    w->pool = ((WKeptStack *)(map + guard))->next; w->npool--;
    w_stkslab_give(slab, map, guard);
  }
  if (!__atomic_load_n(&w_stk_spare_n, __ATOMIC_RELAXED)) return;
  w_mu_lock(&w_stk_spare_mu);
  char *map = w_stk_spare;
  w_stk_spare = NULL;
  __atomic_store_n(&w_stk_spare_n, 0, __ATOMIC_RELAXED);
  pthread_mutex_unlock(&w_stk_spare_mu);
  while (map) {
    WKeptStack k = *(WKeptStack *)(map + guard);
    w_stkslab_give(k.slab, map, guard);
    map = k.next;
  }
#endif
}
W_RT void w_fiber_free(void *p) {
  WFiber *f = (WFiber *)p;
#ifdef W_INSPECT
  if (f->listed) w_insp_gone(f);
#endif
  if (f->map) {
#ifdef W_TSAN
    __tsan_destroy_fiber(f->tsan);
#endif
    WWorker *w = w_self();
    if (f->poolable && w && w_pool_takes(w, f)) {
      WKeptStack *k = (WKeptStack *)(f->map + w_guard_size());
      k->next = w->pool; k->slab = f->slab; k->bare = f->bare;
      w->pool = f->map; w->npool++;
#ifdef __linux__
    } else if (f->slab) {
      w_stkslab_give(f->slab, f->map, w_guard_size());
#endif
    } else munmap(f->map, f->map_size);
  }
  w_free(f);
  w_count_fiber(-1);
}

/* ---- run queues ---- */

#define W_LD(p) __atomic_load_n((p), __ATOMIC_ACQUIRE)
#define W_ST(p, v) __atomic_store_n((p), (v), __ATOMIC_RELEASE)

/* The global queue: fibers readied by threads that are not workers (the
   timer thread, the blocking-call pool, C), a full ring's overflow, and on
   virtual time every fiber, so they run in exactly the order they became
   runnable. */
W_RT void w_global_push(WFiber *first, WFiber *last, int64_t n) {
  last->next = NULL;
  w_mu_lock(&w_global_mu);
  if (w_global_tail) w_global_tail->next = first; else W_ST(&w_global_head, first);
  w_global_tail = last;
  __atomic_fetch_add(&w_global_n, n, __ATOMIC_RELAXED);
  pthread_mutex_unlock(&w_global_mu);
}
W_RT WFiber *w_global_pop(void) {
  if (!W_LD(&w_global_head)) return NULL;
  w_mu_lock(&w_global_mu);
  WFiber *f = w_global_head;
  if (f) {
    W_ST(&w_global_head, f->next);
    if (!f->next) w_global_tail = NULL;
    __atomic_fetch_sub(&w_global_n, 1, __ATOMIC_RELAXED);
  }
  pthread_mutex_unlock(&w_global_mu);
  return f;
}

/* The ring is full: move its older half and f to the global queue. 0 if a
   thief took some meanwhile (then there is room again). */
static int w_rq_overflow(WWorker *w, WFiber *f, uint32_t h, uint32_t t) {
  uint32_t n = (t - h) / 2;
  WFiber *batch[W_RQ / 2 + 1];
  for (uint32_t i = 0; i < n; i++) batch[i] = __atomic_load_n(&w->rq[(h + i) % W_RQ], __ATOMIC_RELAXED);
  if (!__atomic_compare_exchange_n(&w->rq_head, &h, h + n, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return 0;
  batch[n] = f;
  for (uint32_t i = 0; i < n; i++) batch[i]->next = batch[i + 1];
  w_global_push(batch[0], f, (int64_t)n + 1);
  return 1;
}
/* Append f to w's ring; only w's own thread calls this. */
static void w_rq_put(WWorker *w, WFiber *f) {
  for (;;) {
    uint32_t h = W_LD(&w->rq_head), t = w->rq_tail;
    if (t - h < W_RQ) {
      __atomic_store_n(&w->rq[t % W_RQ], f, __ATOMIC_RELAXED);
      W_ST(&w->rq_tail, t + 1);
      return;
    }
    if (w_rq_overflow(w, f, h, t)) return;
  }
}
static inline uint32_t w_rq_len(WWorker *w) { return W_LD(&w->rq_tail) - W_LD(&w->rq_head); }
/* The global queue's next, for a worker whose ring does not empty. Its share
   of the rest goes behind what the ring holds: one at a time, tasks that a
   full ring passed on would wait there for seconds while newer ones ran. */
static WFiber *w_global_some(WWorker *w) {
  WFiber *f = w_global_pop();
  if (!f || w_virtual) return f;
  int64_t n = __atomic_load_n(&w_global_n, __ATOMIC_RELAXED) / W_LD(&w_nworkers), room = W_RQ / 2 - (int64_t)w_rq_len(w);
  if (n > room) n = room;
  WFiber *g;
  while (n-- > 0 && (g = w_global_pop())) w_rq_put(w, g);
  return f;
}
/* Whether tasks wait on something outside the program. Those that wait on a
   descriptor are counted by the worker whose poller has it, since a counter
   all of them write would cost every read of every socket. */
W_RT int w_io_waiting(void) {
  if (__atomic_load_n(&w_io_waiters, __ATOMIC_SEQ_CST) > 0) return 1;
  int k = W_LD(&w_nworkers);
  for (int i = 0; i < k; i++) {
    WWorker *v = W_LD(&w_workers[i]);
    if (v && __atomic_load_n(&v->fd_waits, __ATOMIC_ACQUIRE) > 0) return 1;
  }
  return 0;
}
W_RT int w_any_work(void) {
  if (W_LD(&w_global_head)) return 1;
  int n = W_LD(&w_nworkers);
  for (int i = 0; i < n; i++) {
    WWorker *v = W_LD(&w_workers[i]);
    if (v && (w_rq_len(v) || W_LD(&v->runnext) || W_LD(&v->yielded))) return 1;
  }
  return 0;
}

/* Get a worker out of its poller. */
static void w_poll_kick(WWorker *w);
/* Tell a sleeping worker to wake and look for work, if there is one. It
   counts as looking (w_nspinning) from here on. */
static int w_tell_one(void) {
  int n = W_LD(&w_nworkers), from = __atomic_load_n(&w_last_asleep, __ATOMIC_RELAXED);
  for (int i = 0; i < n; i++) {
    WWorker *v = W_LD(&w_workers[(from + i) % n]);
    int asleep = W_ASLEEP;
    if (!v || __atomic_load_n(&v->state, __ATOMIC_SEQ_CST) != W_ASLEEP) continue;
    __atomic_fetch_add(&w_waking, 1, __ATOMIC_RELAXED);
    if (__atomic_compare_exchange_n(&v->state, &asleep, W_TOLD, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) { w_poll_kick(v); return 1; }
    __atomic_fetch_sub(&w_waking, 1, __ATOMIC_RELAXED);
  }
  return 0;
}
/* The workers beside the first, `w_pool_most` of them once the program has
   started a task (w_pool_start): each thread starts when there is work and
   no worker to wake for it, since starting one costs some 100 us, which is
   much of what a short command takes. It starts as a worker that was told
   to look for work, so it takes some, and starts the next if there is more.
   w_pool_made of them have started, or are about to. */
static long w_pool_most, w_pool_made;
static WWorker *w_worker_make(void);
static void w_worker_drop(WWorker *w);
/* Start one, if there may be more and `looking` still says how many look for
   work. 0 when this worker is to be woken in another way. */
static int w_pool_grow(int64_t looking) {
  long made = __atomic_load_n(&w_pool_made, __ATOMIC_RELAXED);
  do if (made >= __atomic_load_n(&w_pool_most, __ATOMIC_ACQUIRE)) return 0;
  while (!__atomic_compare_exchange_n(&w_pool_made, &made, made + 1, 0, __ATOMIC_SEQ_CST, __ATOMIC_RELAXED));
  if (looking >= 0 && !__atomic_compare_exchange_n(&w_nspinning, &looking, looking + 1, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) {
    __atomic_fetch_sub(&w_pool_made, 1, __ATOMIC_SEQ_CST);
    return 1;   /* others look for work now: they see to it */
  }
  if (looking < 0) __atomic_fetch_add(&w_nspinning, 1, __ATOMIC_SEQ_CST);
  __atomic_fetch_add(&w_waking, 1, __ATOMIC_RELAXED);
  /* With no descriptor left for its poller, as in a server with too many
     connections, the workers there are have to do until there is one. */
  WWorker *w = w_worker_make();
  if (w) {
    pthread_t th;
    if (pthread_create(&th, NULL, w_worker_thread, w) == 0) { pthread_detach(th); return 1; }
    w_worker_drop(w);
    /* the system has no more threads: those there are have to do */
    __atomic_store_n(&w_pool_most, 0, __ATOMIC_RELEASE);
  }
  __atomic_fetch_sub(&w_pool_made, 1, __ATOMIC_SEQ_CST);
  __atomic_fetch_sub(&w_waking, 1, __ATOMIC_RELAXED);
  __atomic_fetch_sub(&w_nspinning, 1, __ATOMIC_SEQ_CST);
  return 0;
}
/* Start all of them: for a server, whose connections are dealt out to the
   workers there are (w_fd_deal). */
static void w_pool_all(void) { while (w_pool_grow(-1)) {} }
/* Wake a sleeping worker, if `looking` still says how many look for work,
   or start one. With none asleep and all started, the next to go to sleep
   looks first (w_sleep): either it sees w_missed, or this sees it asleep. */
static void w_wake_idle(int64_t looking) {
  if (!__atomic_load_n(&w_nidle, __ATOMIC_SEQ_CST)) {
    if (w_pool_grow(looking)) return;
    if (__atomic_load_n(&w_missed, __ATOMIC_SEQ_CST)) return;
    __atomic_store_n(&w_missed, 1, __ATOMIC_SEQ_CST);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    if (!__atomic_load_n(&w_nidle, __ATOMIC_SEQ_CST)) return;
  }
  if (!__atomic_compare_exchange_n(&w_nspinning, &looking, looking + 1, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) return;
  if (w_tell_one()) return;
  __atomic_store_n(&w_missed, 1, __ATOMIC_SEQ_CST);
  __atomic_thread_fence(__ATOMIC_SEQ_CST);
  if (w_tell_one()) return;
  __atomic_fetch_sub(&w_nspinning, 1, __ATOMIC_SEQ_CST);
}
W_RT void w_wake_one(void) {
  /* a spinning worker will find the new work, or wake another when it does
     (w_sched_loop), and so will one that is being woken: that costs the
     caller microseconds, so a task starting many short ones pays it once at
     a time. The fence orders the fiber's publication before these loads, as
     the idle path orders its count before looking at the queues: one of the
     two sees the other, so no wakeup is lost. */
  __atomic_thread_fence(__ATOMIC_SEQ_CST);
  if (__atomic_load_n(&w_nspinning, __ATOMIC_SEQ_CST) == 0) w_wake_idle(0);
}
/* This worker is about to run a fiber, for who knows how long, and has more
   queued than the workers on their way here will take at first: wake another
   now, so that a few long tasks do not start one after another. */
static inline void w_wake_more(WWorker *w) {
  int64_t looking = __atomic_load_n(&w_nspinning, __ATOMIC_RELAXED);
  if (looking > 0 && w_rq_len(w) > looking && looking <= __atomic_load_n(&w_waking, __ATOMIC_RELAXED)) w_wake_idle(looking);
}
/* What the poller found is this worker's own to run, and waking another for
   it costs both more than most answers take. So it tells others only when
   what it has would keep it busy for longer than W_SHARE_NS, going by the
   fibers it ran before. */
#define W_SHARE_NS 50000
static inline int w_worth_sharing(WWorker *w) { return w->task_ns * (int64_t)w_rq_len(w) > W_SHARE_NS; }

/* Make a fiber runnable. A worker puts it in its runnext slot, moving what
   was there to its ring: the fiber a send just woke runs on this thread as
   soon as the sender waits, instead of another worker being woken to take
   it. Other workers take runnext only once they have looked for a while
   (w_spin), so a sender that goes on computing does not hold it up for
   long. Other threads, and everyone on virtual time (tasks then keep
   strict order), use the global queue. */
W_RT void w_ready(WFiber *f) {
  WWorker *w = w_self();
  f->next = NULL;
  W_ORD(w_ord_ready(f); return);
  if (w && !w_virtual) {
    WFiber *old = __atomic_exchange_n(&w->runnext, f, __ATOMIC_ACQ_REL);
    if (old) w_rq_put(w, old);
  } else w_global_push(f, f, 1);
  w_wake_one();
}

/* The owner's next fiber: runnext (not more than W_NEXT_STREAK times in a
   row, so two tasks handing a value back and forth cannot starve the
   ring), then the ring's oldest. */
W_RT WFiber *w_take(WWorker *w) {
  WFiber *f = W_LD(&w->runnext);
  if (f && w->next_streak < W_NEXT_STREAK
      && __atomic_compare_exchange_n(&w->runnext, &f, NULL, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
    w->next_streak++;
    return f;
  }
  w->next_streak = 0;
  for (;;) {
    uint32_t h = W_LD(&w->rq_head), t = w->rq_tail;
    if (t == h) break;
    f = __atomic_load_n(&w->rq[h % W_RQ], __ATOMIC_RELAXED);
    if (__atomic_compare_exchange_n(&w->rq_head, &h, h + 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return f;
  }
  f = W_LD(&w->runnext);   /* the streak ended and the ring is empty */
  if (f && __atomic_compare_exchange_n(&w->runnext, &f, NULL, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return f;
  return NULL;
}

/* Take the older half of v's ring: run the first, append the rest to me's
   ring (me's own thread runs this, and me's ring is empty, since it found
   nothing of its own). steal_next: v's runnext too, if the ring is empty,
   and a ring with less than W_STEAL_FEW. Without it those are left alone for
   now: taking the tasks a loop starts one at a time costs more than running
   them, and there may soon be more. */
#define W_STEAL_FEW 16
W_RT WFiber *w_steal(WWorker *me, WWorker *v, int steal_next) {
  WFiber *batch[W_RQ / 2];
  uint32_t n;
  for (;;) {
    uint32_t h = W_LD(&v->rq_head), t = W_LD(&v->rq_tail);
    n = t - h;
    if (n < W_STEAL_FEW && !steal_next) return NULL;
    n -= n / 2;
    if (n == 0) {
      if (!steal_next) return NULL;
      WFiber *f = W_LD(&v->runnext);
      if (f && __atomic_compare_exchange_n(&v->runnext, &f, NULL, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return f;
      return NULL;
    }
    if (n > W_RQ / 2) continue;   /* read head and tail at different times */
    for (uint32_t i = 0; i < n; i++) batch[i] = __atomic_load_n(&v->rq[(h + i) % W_RQ], __ATOMIC_RELAXED);
    if (__atomic_compare_exchange_n(&v->rq_head, &h, h + n, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) break;
  }
  for (uint32_t i = 1; i < n; i++) w_rq_put(me, batch[i]);
  return batch[0];
}

/* The fiber of `w` that stepped aside first (see w_yield): for w, or for a
   `thief`, which leaves one that has to stay. */
static WFiber *w_yielded_pop(WWorker *w, bool thief) {
  if (!W_LD(&w->yielded)) return NULL;
  while (__atomic_exchange_n(&w->yielded_lock, 1, __ATOMIC_ACQUIRE)) w_cpu_relax();
  WFiber *f = w->yielded;
  if (f && thief && f->stays) f = NULL;
  if (f) { W_ST(&w->yielded, f->next); f->next = NULL; }
  __atomic_store_n(&w->yielded_lock, 0, __ATOMIC_RELEASE);
  return f;
}
/* The next fiber to run. look: 0 for what is this worker's and the global
   queue; 1 for the longer rings of others too; 2 for all that others have. */
W_RT WFiber *w_find_work(WWorker *w, int look) {
  WFiber *f;
  /* now and then what comes after the ring goes first, each in turn, so
     that none of it is starved by a ring that never empties; where fibers
     take long, sockets and timers are looked at before each of them. Those
     that stepped aside then go before every other one only: they may be
     waiting for what is in the ring, and step aside again until it ran */
  if (++w->tick % W_GLOBAL_EVERY == 0 || w->task_ns > W_SHARE_NS) {
    uint32_t turn = w->tick % W_GLOBAL_EVERY ? 1 : w->tick / W_GLOBAL_EVERY;
    w_uring_tick(w);
    for (uint32_t i = 0; i < 3; i++) {
      switch ((turn + i) % 3) {
      case 0: f = w_global_some(w); break;
      case 1: f = w_poll_net(w); break;
      default: f = w->tick % W_GLOBAL_EVERY == 0 || w->tick % 2 ? w_yielded_pop(w, false) : NULL;
      }
      if (f) return f;
    }
  }
  if ((f = w_take(w))) return f;
  if ((f = w_global_pop())) return f;
  w_uring_flush(w);   /* the answers of all that ran, before waiting for more to do */
  if ((f = w_poll_net(w))) return f;
  if ((f = w_yielded_pop(w, false))) return f;
  if (!look) return NULL;
  int n = W_LD(&w_nworkers);
  for (int k = 1; k < n; k++) {
    WWorker *v = W_LD(&w_workers[(w->id + k) % n]);
    if (v && ((f = w_steal(w, v, look > 1)) || (look > 1 && (f = w_yielded_pop(v, true))))) return f;
  }
  return NULL;
}

/* Nothing to run: look for work for a short while before sleeping, as long
   as no more than half the workers are already looking, nor W_SPIN_MOST.
   (An HTTP server on 64 threads used 50 of them for a load that others
   answer with 20 to 28, when half could look: they also slow down the
   threads they share a core with, and take tasks whose memory is in another
   core's cache.) Sleeping in the poller and being woken costs microseconds
   on each side; a task handing a value to another and waiting for the
   answer would pay it on every message. Another worker's runnext, or the last few of its ring,
   are taken only after W_SPIN_NEXT_NS, so the worker that readied them
   usually runs them itself. */
#define W_SPIN_MOST 4
#define W_SPIN_NS 50000
#define W_SPIN_NEXT_NS 5000
#define W_SPIN_TOLD_NS 8000   /* longer than that, so a task left in runnext is still taken */
W_RT WFiber *w_spin(WWorker *w, int is_main, int counted, int *looked) {
  int n = __atomic_load_n(&w_nworkers, __ATOMIC_ACQUIRE);
  /* Where looking has found nothing it is done less, down to not at all;
     then it is tried again now and then. A program with a window waits for
     a person, who takes far longer. */
  int64_t most = g_ui && w_ui_hooks ? 0 : w->spin_ns;
  if (!most && !(g_ui && w_ui_hooks) && w->slept % 64 == 0) most = W_SPIN_TOLD_NS;
  if (!counted) {
    if (n < 2 || w_virtual || !most) return NULL;
    int64_t looking = __atomic_load_n(&w_nspinning, __ATOMIC_SEQ_CST);
    if (2 * looking >= n || looking >= W_SPIN_MOST) return NULL;
    __atomic_fetch_add(&w_nspinning, 1, __ATOMIC_SEQ_CST);
  }
  *looked = 1;
  if (most < W_SPIN_TOLD_NS) most = W_SPIN_TOLD_NS;
  WFiber *f = NULL;
  int64_t t0 = w_real_ns(), now = t0;
  unsigned spins = 0;
  while (now - t0 < most) {
    if (is_main && __atomic_load_n(&w_main_done, __ATOMIC_ACQUIRE)) break;
    if (w_any_work() && (f = w_find_work(w, now - t0 >= W_SPIN_NEXT_NS ? 2 : 1))) break;
    for (int i = 0; i < 32; i++) w_cpu_relax();
    if ((++spins & 15) == 0) {
      now = w_real_ns();
      if ((f = w_poll_net(w))) break;
    }
  }
  /* The last look is at all there is, however the time above went by (this
     thread may not have run for all of it): a task that a worker cannot come
     to is found by nobody else, as whoever queued it left it to this one. */
  if (!f && w_any_work() && !(is_main && __atomic_load_n(&w_main_done, __ATOMIC_ACQUIRE))) f = w_find_work(w, 2);
  w->spin_ns = f ? W_SPIN_NS : w->spin_ns > W_SPIN_TOLD_NS ? w->spin_ns / 2 : 0;
  __atomic_fetch_sub(&w_nspinning, 1, __ATOMIC_SEQ_CST);
  /* it found work while others skipped waking anyone: if there is more,
     wake a worker for it */
  if (f && w_any_work()) w_wake_one();
  return f;
}

W_RT void w_sched_loop(WWorker *w, int is_main) {
  int counted = !is_main;   /* this worker is in w_nspinning: it was woken, or started (w_pool_grow), to look for work */
  for (;;) {
    if (is_main && __atomic_load_n(&w_main_done, __ATOMIC_ACQUIRE)) return;
    WFiber *f = __builtin_expect(w_ord_on, 0) ? w_ord_next() : w_find_work(w, counted);
    int looked = 0;
    if (!f) { f = w_spin(w, is_main, counted, &looked); counted = 0; }
    if (!f) f = w_sleep(w, is_main, looked, &counted);
    if (!f) continue;
    if (counted) {
      counted = 0;
      __atomic_fetch_sub(&w_nspinning, 1, __ATOMIC_SEQ_CST);
      if (w_any_work()) w_wake_one();
    }
    w_wake_more(w);
    __atomic_store_n(&w->ran, w->ran + 1, __ATOMIC_RELAXED);
    if (f->start) f = f->start(f);
    if (!f->map) w_fiber_stack(f);
    w->current = f; w_stk_get()->arena = f->arena;
    w_bare_guard(f, 1);
    w_switch(&w->sched, f, 0);
    w_bare_guard(f, 0);                  /* before w->after lets another worker have it, or frees it */
    w->current = NULL; w_stk_get()->arena = NULL;   /* what the scheduler frees and makes is not the task's */
    if (w->after) {
      void (*a)(void *) = w->after;
      w->after = NULL;
      a(w->after_arg);
    }
  }
}
WFiber *w_main_fiber;
struct sigaction w_old_segv, w_old_bus;
W_RT void w_sig_puts(const char *m) { size_t n = strlen(m); while (n > 0) { ssize_t k = write(2, m, n); if (k <= 0) break; m += k; n -= (size_t)k; } }
W_RT void w_sig_putu(uint64_t v) {
  char b[24]; int i = 23; b[i] = 0;
  do { b[--i] = (char)('0' + v % 10); v /= 10; } while (v);
  w_sig_puts(b + i);
}
W_RT void w_stack_fault(int sig, siginfo_t *si, void *uc) {
  (void)uc;
  WWorker *w = w_self_tls;
  WFiber *f = w ? w->current : NULL;
  long page = sysconf(_SC_PAGESIZE);
  size_t guard = (W_GUARD_BYTES + (size_t)page - 1) / (size_t)page * (size_t)page;
  char *a = (char *)si->si_addr;
  if (f && f->map && a >= f->map && a < f->map + guard) {
    w_sig_puts("panic: stack overflow\n  --> ");
    if (f == w_main_fiber) w_sig_puts("main, whose stack is ");
    else w_sig_puts("a task, whose stack is ");
    w_sig_putu((uint64_t)(f->map_size - guard) / 1024);
    w_sig_puts(" KB");
    if (f != w_main_fiber) w_sig_puts(" (LIMEN_STACK_KB sets it)");
    w_sig_puts("\n");
    _exit(1);
  }
  /* not ours: put the previous handler back and let the fault happen again */
  sigaction(sig, sig == SIGBUS ? &w_old_bus : &w_old_segv, NULL);
}
W_RT void w_altstack(void) {
  stack_t ss;
  size_t n = W_ALTSTACK_BYTES + (size_t)SIGSTKSZ;
  ss.ss_sp = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
  if (ss.ss_sp == MAP_FAILED) return;
  ss.ss_size = n; ss.ss_flags = 0;
  if (sigaltstack(&ss, NULL) != 0) munmap(ss.ss_sp, n);
}
W_RT void w_stack_fault_install(void) {
  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_sigaction = w_stack_fault;
  sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
  sigemptyset(&sa.sa_mask);
  sigaction(SIGSEGV, &sa, &w_old_segv);
  sigaction(SIGBUS, &sa, &w_old_bus);
}

static bool w_poll_make(WWorker *w);
/* A worker for a thread to come, or NULL when there is no descriptor left
   for its poller. */
static WWorker *w_worker_make(void) {
  void *at = NULL;
  if (posix_memalign(&at, _Alignof(WWorker), sizeof(WWorker)) != 0) w_oom();
  WWorker *w = (WWorker *)at;
  memset(w, 0, sizeof *w);
  w->spin_ns = W_SPIN_NS;
  pthread_mutex_init(&w->tm.mu, NULL); w->tm.next = W_NEVER;
  if (w_poll_make(w)) return w;
  pthread_mutex_destroy(&w->tm.mu);
  free(w);
  return NULL;
}
/* The calling thread becomes that worker. */
static void w_worker_enter(WWorker *w) {
#ifdef W_TSAN
  w->sched.tsan = __tsan_get_current_fiber();
#endif
  w->id = __atomic_fetch_add(&w_nworkers, 0, __ATOMIC_SEQ_CST);
  __atomic_store_n(&w_workers[w->id], w, __ATOMIC_RELEASE);
  __atomic_fetch_add(&w_nworkers, 1, __ATOMIC_RELEASE);
  w_self_tls = w; __atomic_store_n(&w_stk_get()->self, w, __ATOMIC_RELEASE);
  w_altstack();
}

W_RT void *w_worker_thread(void *arg) {
  WWorker *w = (WWorker *)arg;
  w_mu_lock(&w_global_mu);
  w_worker_enter(w);
  pthread_mutex_unlock(&w_global_mu);
  __atomic_fetch_sub(&w_waking, 1, __ATOMIC_RELAXED);
  w_sched_loop(w, 0);
  return NULL;
}
pthread_once_t w_pool_once = PTHREAD_ONCE_INIT;
/* How many CPUs' worth of time the program may use, for the number of
   workers: those it may run on (`taskset`, a cpuset), and no more than the
   time its cgroup gives it (a container's CPU limit), rounded up. With more
   workers than that, a limited program spends its share early in each period
   and all of it stands still for the rest. */
#if defined(__linux__) && !defined(LIMEN_ONE)
/* The CPUs' worth that `dir`/`file` allows ("max 100000", "150000 100000" or,
   with the period in another file, "150000"), or 0 for no limit. */
static long w_cgroup_cpus(const char *dir, const char *file, const char *period_file) {
  char at[4352];
  long long quota = 0, period = 0;
  snprintf(at, sizeof at, "%s/%s", dir, file);
  FILE *f = fopen(at, "re");
  if (!f) return 0;
  int got = fscanf(f, "%lld %lld", &quota, &period);
  fclose(f);
  if (got < 1 || quota <= 0) return 0;
  if (period_file) {
    snprintf(at, sizeof at, "%s/%s", dir, period_file);
    if (!(f = fopen(at, "re"))) return 0;
    if (fscanf(f, "%lld", &period) != 1) period = 0;
    fclose(f);
  }
  return period > 0 ? (long)((quota + period - 1) / period) : 0;
}
static long w_cpu_count(void) {
  /* the system leaves out of these those that are off, and with more than
     the set holds it says no */
  cpu_set_t set;
  long n = sched_getaffinity(0, sizeof set, &set) == 0 ? CPU_COUNT(&set) : 0;
  if (n < 1) n = sysconf(_SC_NPROCESSORS_ONLN);
  /* "0::/path" is cgroup v2, "N:cpu,cpuacct:/path" v1. A container usually
     sees its own cgroup as the root of the mount, whatever the path says, so
     the root is looked at too, as is each group on the way: any may limit. */
  FILE *f = fopen("/proc/self/cgroup", "re");
  if (!f) return n;
  char line[4096];
  while (fgets(line, sizeof line, f)) {
    line[strcspn(line, "\n")] = 0;
    char *names = strchr(line, ':'), *path = names ? strchr(names + 1, ':') : NULL;
    if (!path) continue;
    *path++ = 0; names++;
    int v2 = !*names, v1 = 0;
    char list[256];
    snprintf(list, sizeof list, "%s", names);
    for (char *save, *c = strtok_r(list, ",", &save); c; c = strtok_r(NULL, ",", &save)) v1 |= strcmp(c, "cpu") == 0;
    if (!v2 && !v1) continue;
    if (strstr(path, "..")) path = "";   /* outside what this mount shows */
    char dir[4200];
    int root = snprintf(dir, sizeof dir, "/sys/fs/cgroup%s%s", v1 ? "/" : "", names);
    if (root < 0 || root >= 300) continue;
    snprintf(dir + root, sizeof dir - (size_t)root, "%s", path);
    for (;;) {
      long c = v2 ? w_cgroup_cpus(dir, "cpu.max", NULL) : w_cgroup_cpus(dir, "cpu.cfs_quota_us", "cpu.cfs_period_us");
      if (c > 0 && c < n) n = c;
      char *slash = strrchr(dir + root, '/');
      if (!slash) break;
      *slash = 0;
    }
  }
  fclose(f);
  return n;
}
#else
static long w_cpu_count(void) { return sysconf(_SC_NPROCESSORS_ONLN); }
#endif
/* The threads that run tasks. */
static long w_pool_size(void) {
  long n = w_cpu_count();
  const char *e = getenv("LIMEN_THREADS");
  if (e) n = atol(e);
  if (n > W_MAX_WORKERS) n = W_MAX_WORKERS;
  if (w_virtual) n = 1;   /* virtual time: tasks take turns on one thread, in start order, the same every run */
  return n;
}
/* From the first task on, there may be more workers (w_pool_grow). */
W_RT void w_pool_start(void) { if (!w_virtual) w_from_outside(); __atomic_store_n(&w_pool_most, w_pool_size() - 1, __ATOMIC_RELEASE); }
W_RT void w_park(void (*after)(void *), void *arg) {
  WWorker *w = w_self();
  WFiber *f = w->current;
  /* C's frames are on this fiber's stack: it must not move to another thread */
  if (f->in_cb) w_fatal_c(W_CB_WAIT, f->in_cb);
  w->after = after; w->after_arg = arg;
#ifdef W_INSPECT
  if (__builtin_expect(__atomic_load_n(&w_insp_on, __ATOMIC_RELAXED), 0)) {
    w_insp_wait(f);
    w_switch(f, &w->sched, 0);
    __atomic_store_n(&f->since, w_insp_now(), __ATOMIC_RELAXED);   /* it goes on */
    return;
  }
#endif
  w_switch(f, &w->sched, 0);
  W_ORD(w_ord_resumed());
}

/* Waiting protocol. The fiber calls w_prepare_park(), registers itself
   wherever a waker will find it (under that structure's own lock), releases
   the lock, then calls w_park_now(why). A waker calls w_wake(f). Whichever of
   "the fiber is fully parked" and "the wakeup" comes second makes the fiber
   runnable, so no wakeup is lost and no fiber is resumed while it still runs.
   Locks are never held across a switch. */
W_RT WFiber *w_current(void) { return w_self()->current; }
/* Through w_self(), never the thread-local directly: a fiber can resume on
   another worker thread, and an inlined TLS address would be stale. */
__attribute__((noinline)) W_RT WCatch **w_catch_slot(void) {
  WWorker *w = w_self();
  if (!w || !w->current) return NULL;
  return &w->current->catch_top;
}
W_RT void w_mark_unwinding(void) { w_self()->current->unwinding = 1; }
W_RT void w_mark_stops(int on) { w_self()->current->stops = on; }
W_RT void w_prepare_park(void) { __atomic_store_n(&w_current()->park_state, W_PARKING, __ATOMIC_RELEASE); }
W_RT void w_park_commit(void *p) {
  WFiber *f = (WFiber *)p;
  int expect = W_PARKING;
  if (!__atomic_compare_exchange_n(&f->park_state, &expect, W_PARKED, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
    __atomic_store_n(&f->park_state, W_RUNNING, __ATOMIC_RELEASE);   /* woken before it finished parking */
    w_ready(f);
  }
}
W_RT void w_park_now(int why) {
  WFiber *f = w_current();
#ifdef W_INSPECT
  f->why = why;
#else
  (void)why;
#endif
  w_park(w_park_commit, f);
}
/* Step aside: this worker runs what it has queued, then the fiber again. A
   worker with nothing to do may take it before that, as it may any other,
   unless the fiber `stays`: generated code may keep the address of a
   thread-local variable (the busy flags of w_share and the like) across a
   call, so a fiber must not move to another thread where it does not wait. */
static void w_yield_after(void *p) {
  WFiber *f = (WFiber *)p;
  WWorker *w = w_self();
  f->next = NULL;
  while (__atomic_exchange_n(&w->yielded_lock, 1, __ATOMIC_ACQUIRE)) w_cpu_relax();
  if (w->yielded) w->yielded_last->next = f; else W_ST(&w->yielded, f);
  w->yielded_last = f;
  __atomic_store_n(&w->yielded_lock, 0, __ATOMIC_RELEASE);
  /* what this worker runs first may take long, and others have nothing to do */
  if (!w_virtual && w_worth_sharing(w)) w_wake_one();
}
static void w_step_aside(bool stays) {
  WWorker *w = w_self();
  if (!w || !w->current || w->current->in_cb || w->current->in_update) return;
  W_ORD(w_ord_point(w->current, true); return);
  w->current->stays = stays;
  w_park(w_yield_after, w->current);
}
W_RT void w_yield(void) { w_step_aside(false); }
/* Whether f, just told to wake, was parked, so that the caller now has to
   make it runnable; if not, it will do that itself as it parks. */
static int w_wake_claim(WFiber *f) {
  if (__atomic_exchange_n(&f->park_state, W_NOTIFIED, __ATOMIC_ACQ_REL) != W_PARKED) return 0;
  __atomic_store_n(&f->park_state, W_RUNNING, __ATOMIC_RELEASE);
  return 1;
}
W_RT void w_wake(WFiber *f) { if (w_wake_claim(f)) w_ready(f); }

void w_fiber_main(WFiber *f) {
#ifdef W_ASAN
  {
    WWorker *w = w_self();
    __sanitizer_finish_switch_fiber(NULL, &w->sched.asan_bottom, &w->sched.asan_size);
  }
#endif
  f->entry(f->arg);
  WWorker *w = w_self();
  w->after = w_fiber_free; w->after_arg = f;
  w_switch(f, &w->sched, 1);
  __builtin_unreachable();
}

static void w_run_here(void (*entry)(void *), void *arg);
typedef struct { void (*entry)(void *); void *arg; } WRunArgs;
static void *w_run_thread(void *p) {
  WRunArgs *r = (WRunArgs *)p;
  w_run_here(r->entry, r->arg);
  w_ui_hooks->done();
  return NULL;
}
/* Run [entry] as the main fiber; return when it finishes. */
W_RT void w_run(void (*entry)(void *), void *arg) {
  if (g_ui && w_ui_hooks) {
    /* the first thread is the window's */
    WRunArgs r = { entry, arg };
    pthread_t th;
    if (pthread_create(&th, NULL, w_run_thread, &r) != 0) { fprintf(stderr, "limen: cannot start a thread\n"); exit(1); }
    w_ui_hooks->loop();
    pthread_join(th, NULL);
    return;
  }
  w_run_here(entry, arg);
}
static void w_run_here(void (*entry)(void *), void *arg) {
  const char *e = getenv("LIMEN_STACK_KB");
  if (e && atol(e) > 0) w_stack_size = (size_t)atol(e) * 1024;
#ifdef LIMEN_TOOL
  if (e && atol(e) > 0) w_task_stack = w_stack_size;
#endif
#ifdef __linux__
  /* for the tests: protect the guards of N stacks, as on a Linux before 6.13 */
  e = getenv("LIMEN_STACK_GUARDS");
  if (e) { w_guard_mark = 0; w_guards_max = atol(e); }
#endif
  w_stack_fault_install();
  WWorker *w = w_worker_make();
  if (!w) { fputs("panic: cannot create the socket poller\n", stderr); exit(1); }
  w_mu_lock(&w_global_mu);
  w_worker_enter(w);
  pthread_mutex_unlock(&w_global_mu);
  WFiber *m = w_fiber_new(entry, arg, (size_t)1 << 30); /* main gets a large, lazily committed stack */
  w_main_fiber = m;
  w_ready(m);
  w_sched_loop(w, 1);
  /* main has returned, so every task has finished; wait for the workers to
     finish freeing the last fibers they switched off */
  while (w_fibers_alive() != 0) sched_yield();
}
W_RT void w_main_finished(void) {
  __atomic_store_n(&w_main_done, 1, __ATOMIC_SEQ_CST);
  w_poll_kick(w_workers[0]);   /* the first is the one main started on, which returns from w_run */
}
#endif /* !LIMEN_ONE */
/* cancelled as a task, or inside a group body whose deadline passed */
W_RT int w_scopes_stopped(WScope *sc) {
  for (; sc; sc = sc->prev) if (__atomic_load_n(sc->stop, __ATOMIC_ACQUIRE)) return 1;
  return 0;
}
W_RT int w_fiber_stopped(WFiber *f) { return __atomic_load_n(&f->cancelled, __ATOMIC_ACQUIRE) || w_scopes_stopped(f->scopes); }
W_RT int w_is_cancelled(void) {
  WWorker *w = w_self();
  if (!w || !w->current) return 0;
  w_flock(w->current);
  int r = w_fiber_stopped(w->current);
  w_funlock(w->current);
  return r;
}
/* Start a wait (like w_prepare_park). Returns 0, without preparing to
   park, if the task is cancelled: the caller undoes what it did, releases
   its locks and calls w_cancel_unwind(). */
W_RT int w_wait_begin(WSel *tok) {
  WFiber *f = w_current();
  tok->done = 0; tok->fired = -1;
  if (f->in_update) return 0;   /* update's function must not wait: w_cancel_unwind panics */
  w_flock(f);
  if (w_fiber_stopped(f)) { w_funlock(f); return 0; }
  w_prepare_park();
#ifndef LIMEN_ONE
  tok->ord = __builtin_expect(w_ord_on, 0) ? w_ord_wait() : 0;
#endif
  f->wait = tok;
  w_funlock(f);
  return 1;
}
/* The wait w_wait_begin refused was in the function of a Shared's update,
   which must not wait: unless the task is cancelled anyway, that is a
   panic, where the update was called (the caller has let go of its locks). */
W_RT void w_update_waits(void) {
  WWorker *w = w_self();
  if (w && w->current && w->current->in_update && !w_is_cancelled()) w_panic_c("update must not wait", w->current->upd_where);
}
/* After waking: the token is no longer the canceller's to claim. */
W_RT void w_wait_end(void) { WFiber *f = w_current(); w_flock(f); f->wait = NULL; w_funlock(f); }
/* Wake f from a cancellable wait, if it is in one: its stop flag (the task's
   or a scope's) is already set, so it unwinds. */
W_RT void w_interrupt_fiber(WFiber *f, int task) {
  int wake = 0;
  w_flock(f);
  if (task) __atomic_store_n(&f->cancelled, 1, __ATOMIC_RELEASE);
  if (f->wait) {
    int zero = 0;
    W_ORD(w_ord_claim(f->wait, !f->wait->done));
    if (__atomic_compare_exchange_n(&f->wait->done, &zero, 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
      __atomic_store_n(&f->wait->fired, W_CANCEL, __ATOMIC_RELEASE);
      wake = 1;
    }
  }
  w_funlock(f);
  if (wake) w_wake(f);
}
W_RT void w_cancel_fiber(WFiber *f) { w_interrupt_fiber(f, 1); }
#ifdef W_ASM_SYM
_Alignas(64) int64_t w_stopping_line[8] = { 0 };
#else
int64_t w_stopping;
#endif
__attribute__((noinline, cold)) W_RT void w_checkpoint(void) {
  if (w_in_handler()) return;
  WWorker *w = w_self();
  if (!w || !w->current || w->current->in_cb || w->current->unwinding || w->current->hold > 0) return;
  if (w_is_cancelled()) w_cancel_unwind();
}
WTimers w_tm_main = { .mu = PTHREAD_MUTEX_INITIALIZER, .next = W_NEVER };

W_RT int64_t w_mono_ns(void) {
  if (w_virtual) return __atomic_load_n(&w_vnow_ns, __ATOMIC_ACQUIRE);
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}
/* now + ms, saturating: a deadline far in the future never overflows */
W_RT int64_t w_deadline_ms(int64_t ms) {
  if (ms > (int64_t)1000000000000) ms = (int64_t)1000000000000;   /* about 31 years */
  int64_t at = w_mono_ns() + ms * 1000000;
  return at ? at : 1;   /* 0 is no deadline, and where virtual time starts */
}

static void w_tm_put(WTimers *h, int64_t i, WTimer *t) { h->heap[i] = t; t->pos = i; }
static int w_tm_before(WTimer *a, WTimer *b) { return a->at < b->at || (a->at == b->at && a->seq < b->seq); }
static void w_tm_up(WTimers *h, int64_t i, WTimer *t) {
  while (i > 0 && w_tm_before(t, h->heap[(i - 1) / 2])) { w_tm_put(h, i, h->heap[(i - 1) / 2]); i = (i - 1) / 2; }
  w_tm_put(h, i, t);
}
static void w_tm_down(WTimers *h, int64_t i, WTimer *t) {
  for (;;) {
    int64_t m = 2 * i + 1;
    if (m >= h->n) break;
    if (m + 1 < h->n && w_tm_before(h->heap[m + 1], h->heap[m])) m++;
    if (!w_tm_before(h->heap[m], t)) break;
    w_tm_put(h, i, h->heap[m]); i = m;
  }
  w_tm_put(h, i, t);
}
/* these three with h->mu held */
static void w_tm_note(WTimers *h) {
  int64_t next = h->n ? h->heap[0]->at : W_NEVER;
  if (h->next != next) __atomic_store_n(&h->next, next, __ATOMIC_RELEASE);
}
static void w_tm_unlink(WTimers *h, WTimer *t) {
  int64_t i = t->pos;
  if (i < 0) return;
  WTimer *last = h->heap[--h->n];
  if (last != t) {
    if (i > 0 && w_tm_before(last, h->heap[(i - 1) / 2])) w_tm_up(h, i, last); else w_tm_down(h, i, last);
  }
  t->pos = -1;
  if (!t->quiet) __atomic_store_n(&h->loud, h->loud - 1, __ATOMIC_SEQ_CST);
  w_tm_note(h);
}
static void w_tm_insert(WTimers *h, WTimer *t) {
  __atomic_store_n(&t->in, h, __ATOMIC_RELAXED);   /* w_tm_remove reads it before it has the lock */
  t->seq = h->seq++;
  if (h->n == h->cap) {
    h->cap = h->cap ? h->cap * 2 : 64;
    h->heap = (WTimer **)w_realloc(h->heap, sizeof(WTimer *) * (size_t)h->cap);
  }
  w_tm_up(h, h->n++, t);
  if (!t->quiet) __atomic_store_n(&h->loud, h->loud + 1, __ATOMIC_SEQ_CST);
  w_tm_note(h);
}
W_RT int w_tm_pending(void) {
  if (__atomic_load_n(&w_tm_main.loud, __ATOMIC_SEQ_CST) > 0) return 1;
#ifndef LIMEN_ONE
  int n = W_LD(&w_nworkers);
  for (int i = 0; i < n; i++) {
    WWorker *v = W_LD(&w_workers[i]);
    if (v && __atomic_load_n(&v->tm.loud, __ATOMIC_SEQ_CST) > 0) return 1;
  }
#endif
  return 0;
}

#ifndef LIMEN_ONE /* in the WebAssembly build the scheduler rings the timers (end of this file) */
/* Ring what is due in h. The fibers it wakes go on w's ring, for w's own
   thread; without w, for the monitor, to the global queue. */
static void w_tm_ring(WTimers *h, int64_t now, WWorker *w) {
  while (__atomic_load_n(&h->next, __ATOMIC_ACQUIRE) <= now) {
    WFiber *due[64];
    int n = 0;
    pthread_mutex_lock(&h->mu);
    while (n < 64 && h->n && h->heap[0]->at <= now) {
      WTimer *t = h->heap[0];
      w_tm_unlink(h, t);
      if (t->fire) { t->fire(t->arg); continue; }
      /* t lives on the waiting fiber's stack: it is gone once that runs */
      WFiber *f = t->f;
      if (w_tok_claim(t->sel, t->idx)) due[n++] = f;
    }
    pthread_mutex_unlock(&h->mu);
    for (int i = 0; i < n; i++) {
      if (!w) w_wake(due[i]);
      else if (w_wake_claim(due[i])) { due[i]->next = NULL; w_rq_put(w, due[i]); }
    }
  }
}

/* ---- the monitor ----
   A thread that looks at the workers every W_MONITOR_NS while any of them
   is awake, for one that has been in the same fiber since it last looked:
   it rings that worker's timers, takes what its poller has and has another
   worker woken for what waits in its queue. Otherwise all of that would
   wait for the end of a long computation. It also rings the timers set
   outside the workers. It sleeps while nothing happens. */
#define W_MONITOR_NS 1000000
#define W_MONITOR_FAST_NS 200000   /* while it finds such a worker */
#define W_MONITOR_QUIET 20         /* looks without anyone awake, before it sleeps */
static pthread_once_t w_mon_once = PTHREAD_ONCE_INIT;
static pthread_mutex_t w_mon_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t w_mon_cv = PTHREAD_COND_INITIALIZER;
static int w_mon_asleep;
static int w_poll_for(WWorker *w);
static void w_mon_wake(void) {
  pthread_mutex_lock(&w_mon_mu);
  __atomic_store_n(&w_mon_asleep, 0, __ATOMIC_SEQ_CST);
  pthread_cond_signal(&w_mon_cv);
  pthread_mutex_unlock(&w_mon_mu);
}
static int w_any_awake(void) {
  int n = W_LD(&w_nworkers);
  for (int i = 0; i < n; i++) {
    WWorker *v = W_LD(&w_workers[i]);
    if (v && __atomic_load_n(&v->state, __ATOMIC_SEQ_CST) != W_ASLEEP) return 1;
  }
  return 0;
}
static void *w_monitor(void *arg) {
  (void)arg;
  uint32_t ran[W_MAX_WORKERS] = { 0 };
  int quiet = 0;
  for (;;) {
    int64_t now = w_mono_ns(), wait = W_MONITOR_NS;
    w_tm_ring(&w_tm_main, now, NULL);
    int64_t next = __atomic_load_n(&w_tm_main.next, __ATOMIC_ACQUIRE);
    int n = W_LD(&w_nworkers), awake = 0;
    for (int i = 0; i < n; i++) {
      WWorker *v = W_LD(&w_workers[i]);
      if (!v || __atomic_load_n(&v->state, __ATOMIC_SEQ_CST) == W_ASLEEP) continue;
      awake = 1;
      uint32_t r = __atomic_load_n(&v->ran, __ATOMIC_RELAXED);
      if (r != ran[i]) { ran[i] = r; continue; }
      wait = W_MONITOR_FAST_NS;
#ifndef LIMEN_ONE
      w_uring_flush(v);   /* answers that wait behind a task that takes long */
#endif
      w_tm_ring(&v->tm, now, NULL);
      int64_t at = __atomic_load_n(&v->tm.next, __ATOMIC_ACQUIRE);
      if (at < next) next = at;
      if (__atomic_load_n(&v->fds, __ATOMIC_RELAXED) > 0) while (w_poll_for(v)) {}
      if (w_rq_len(v) || W_LD(&v->runnext) || W_LD(&v->yielded)) w_wake_one();
    }
    quiet = awake ? 0 : quiet + 1;
    pthread_mutex_lock(&w_mon_mu);
    if (quiet > W_MONITOR_QUIET) {
      __atomic_store_n(&w_mon_asleep, 1, __ATOMIC_SEQ_CST);
      __atomic_thread_fence(__ATOMIC_SEQ_CST);   /* and the timers and the workers after: whoever changes them looks at it after that */
      if (w_any_awake()) __atomic_store_n(&w_mon_asleep, 0, __ATOMIC_SEQ_CST);
      quiet = 0;
      wait = W_NEVER;
      next = __atomic_load_n(&w_tm_main.next, __ATOMIC_SEQ_CST);
    }
    if (next != W_NEVER && next - now < wait) wait = next - now;
    if (wait == W_NEVER) {
      while (w_mon_asleep) pthread_cond_wait(&w_mon_cv, &w_mon_mu);
    } else if (wait > 0) {
      /* the condition variable takes wall-clock time; it looks again on waking */
      struct timeval tv; gettimeofday(&tv, NULL);
      int64_t ns = (int64_t)tv.tv_usec * 1000 + wait % 1000000000;
      struct timespec ts = { tv.tv_sec + (time_t)(wait / 1000000000) + (time_t)(ns / 1000000000), (long)(ns % 1000000000) };
      pthread_cond_timedwait(&w_mon_cv, &w_mon_mu, &ts);
    }
    __atomic_store_n(&w_mon_asleep, 0, __ATOMIC_SEQ_CST);
    pthread_mutex_unlock(&w_mon_mu);
  }
  return NULL;
}
static void w_mon_begin(void) {
  pthread_t th;
  if (pthread_create(&th, NULL, w_monitor, NULL) != 0) { fputs("panic: cannot start a thread\n", stderr); exit(1); }
  pthread_detach(th);
}
static inline void w_mon_start(void) { if (!w_virtual) pthread_once(&w_mon_once, w_mon_begin); }   /* on virtual time, idle workers ring the timers */
#endif /* !LIMEN_ONE */
W_RT void w_tm_add(WTimer *t) {
  WTimers *h = &w_tm_main;
#ifndef LIMEN_ONE
  w_mon_start();
  WWorker *w = w_virtual ? NULL : w_self();
  if (w) h = &w->tm;
  W_ORD(w_ord_timer(t));
#endif
  pthread_mutex_lock(&h->mu);
  w_tm_insert(h, t);
#ifndef LIMEN_ONE
  int first = !w && !w_virtual && t->pos == 0;
#endif
  pthread_mutex_unlock(&h->mu);
#ifndef LIMEN_ONE
  if (first) w_mon_wake();   /* a new earliest deadline of the monitor's */
#endif
}
/* Virtual time: ring the earliest timer (of two due together, the one set
   first), moving the clock to it. Only that timer: the next one, even at
   the same time, waits until every task is blocked again, so what each
   woken task does happens in the same order on every run. Returns 0 if no
   timer was pending. */
W_RT int w_tm_advance(void) {
  WTimers *h = &w_tm_main;
  pthread_mutex_lock(&h->mu);
  if (h->n == 0) { pthread_mutex_unlock(&h->mu); return 0; }
  WTimer *t = h->heap[0];
  w_tm_unlink(h, t);
  if (t->at > __atomic_load_n(&w_vnow_ns, __ATOMIC_ACQUIRE)) __atomic_store_n(&w_vnow_ns, t->at, __ATOMIC_RELEASE);
  if (t->fire) t->fire(t->arg);
  else {
    WFiber *f = t->f;
    int claimed = w_tok_claim(t->sel, t->idx);
    pthread_mutex_unlock(&h->mu);
    if (claimed) w_wake(f);
    return 1;
  }
  pthread_mutex_unlock(&h->mu);
  return 1;
}

/* Take a timer out if it has not fired. Once this returns, a fire function
   is not running and will not run. */
W_RT void w_tm_remove(WTimer *t) {
  WTimers *h = __atomic_load_n(&t->in, __ATOMIC_RELAXED);   /* a timer that rings may be put back into the same one */
  if (!h) return;
  W_ORD(w_ord_untimer(t));
  pthread_mutex_lock(&h->mu);
  w_tm_unlink(h, t);
  pthread_mutex_unlock(&h->mu);
}

/* Park until ms milliseconds have passed. Returns -2 if the task was
   cancelled (the caller cleans up, then calls w_cancel_unwind()). */
W_RT int w_nap(int64_t ms) {
  if (ms <= 0) return 0;
  WSel tok;
  WTimer t;
  memset(&t, 0, sizeof t);
  t.at = w_deadline_ms(ms); t.pos = -1; t.f = w_current(); t.sel = &tok; t.idx = 0;
  if (!w_wait_begin(&tok)) return -2;
  w_tm_add(&t);
  w_park_now(W_FOR_TIME);
  w_wait_end();
  if (w_tok_fired(&tok) == W_CANCEL) { w_tm_remove(&t); return -2; }
  return 0;
}

/* Clock.sleep(ms): park until the time has passed. */
#ifndef LIMEN_NO_TASKS
W_RT void Cap_sleep(int64_t ms) { if (w_nap(ms) < 0) w_cancel_unwind(); }
#else   /* no other task to run meanwhile */
W_RT void Cap_sleep(int64_t ms) {
  if (ms <= 0) return;
  fflush(stdout);
  if (w_virtual) { w_vnow_ns += ms * 1000000; return; }
  struct timespec ts = { (time_t)(ms / 1000), (long)(ms % 1000) * 1000000 };
  while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {}
}
#endif
pthread_mutex_t w_out_mu = PTHREAD_MUTEX_INITIALIZER;
__thread int w_out_locked;
size_t w_held;
WGroup *w_live_groups;
W_TLS_FN void w_out_lock(void) { w_mu_lock(&w_out_mu); w_out_locked = 1; }
W_TLS_FN void w_out_unlock(void) { w_out_locked = 0; pthread_mutex_unlock(&w_out_mu); }
W_RT WOut *w_cur_out(void) { WWorker *w = w_self(); return w && w->current ? w->current->out : NULL; }
W_RT void w_live_remove(WGroup *g) {
  if (!g->live) return;
  if (g->live_prev) g->live_prev->live_next = g->live_next; else w_live_groups = g->live_next;
  if (g->live_next) g->live_next->live_prev = g->live_prev;
  g->live = 0;
}
W_RT int w_out_through(WOut *o) { WGroup *g = o->g; return !g->ordered || (g->body_done && g->first == o); }
/* Straight to stdout, under w_out_mu: a short line goes into stdio's buffer
   a byte at a time under one lock of the stream, which costs less than
   fwrite's locking and bookkeeping, done twice for the newline. */
static void w_stdout_put(const char *p, size_t n, bool nl) {
#ifndef LIMEN_ONE
  W_ORD(if (w_ord_text(p, n) && w_ord_text("\n", nl)) return);
  if (n <= 256) {
    flockfile(stdout);
    for (size_t i = 0; i < n; i++) putc_unlocked(p[i], stdout);
    if (nl) putc_unlocked('\n', stdout);
    funlockfile(stdout);
    return;
  }
#endif
  fwrite(p, 1, n, stdout);
  if (nl) fputc('\n', stdout);
}
W_RT void w_out_put(WOut *o, const char *p, size_t n) {
  while (o) {
    WGroup *g = o->g;
    if (w_out_through(o)) { o = g->parent; continue; }
    if (w_held + n > W_HOLD_LIMIT) { w_out_spill(g); o = g->parent; continue; }
    if (o->len + n > o->cap) {
      size_t c = o->cap ? o->cap : 256;
      while (c < o->len + n) c *= 2;
      char *b = (char *)realloc(o->buf, c);
      if (!b) w_oom();
      o->buf = b; o->cap = c;
    }
    memcpy(o->buf + o->len, p, n);
    o->len += n; w_held += n;
    return;
  }
  W_ORD(if (w_ord_text(p, n)) return);
  fwrite(p, 1, n, stdout);
}
W_RT void w_out_release(WOut *o) {
  if (!o->buf) return;
  char *b = o->buf; size_t n = o->len;
  o->buf = NULL; o->len = o->cap = 0;
  w_held -= n;
  w_out_put(o->g->parent, b, n);
  free(b);
}
/* Give up order: release everything held, in start order. */
W_RT void w_out_spill(WGroup *g) {
  g->ordered = 0;
  for (WOut *o = g->first; o; o = o->next) { w_out_release(o); o->inlist = 0; }
  g->first = g->last = NULL;
  w_live_remove(g);
}
/* Release what can go now: the finished tasks at the front, and the held
   output of the first unfinished one, which then writes through. */
W_RT void w_out_advance(WGroup *g) {
  if (!g->ordered || !g->body_done) return;
  WOut *o;
  while ((o = g->first)) {
    w_out_release(o);
    if (!__atomic_load_n(&o->done, __ATOMIC_SEQ_CST)) break;
    w_out_unlink(g, o);
  }
}
W_RT void w_out_unlink(WGroup *g, WOut *o) {
  if (o->prev) o->prev->next = o->next; else g->first = o->next;
  if (o->next) o->next->prev = o->prev; else g->last = o->prev;
  o->next = o->prev = NULL;
  o->inlist = 0;
}
/* The program is ending with a panic or a deadlock: release everything
   still held, innermost groups first, before the message. */
W_TLS_FN void w_out_release_all(void) {
  int mine = w_out_locked;
  if (!mine) w_out_lock();
  while (w_live_groups) w_out_spill(w_live_groups);
  if (!mine) w_out_unlock();
}
/* Buffered, so printing many lines costs what it does in C. The buffer is
   written out whenever the program waits (see w_sched_loop), before stdin
   is read, and at exit: a long-running program's output reaches a file or
   pipe as soon as it has printed and gone back to waiting. */
W_RT void Cap_print(WStr *s, bool nl) {
#ifndef LIMEN_ONE
  w_lim_use(W_LIM_OUTPUT, s->len + nl);
#endif
  WOut *o = w_cur_out();
  w_out_lock();
  while (o && w_out_through(o)) o = o->g->parent;
  if (o) {
    w_out_put(o, s->data, (size_t)s->len);
    if (nl) w_out_put(o, "\n", 1);
  } else w_stdout_put(s->data, (size_t)s->len, nl);
  w_out_unlock();
}
/* Stderr is written at once, past the order groups keep for stdout: it is
   for messages about the run, which should show when they happen. What
   stdout has buffered goes first, so where both reach the same place a
   message follows the output printed before it. */
W_RT void Cap_eprint(WStr *s, bool nl) {
#ifndef LIMEN_ONE
  w_lim_use(W_LIM_OUTPUT, s->len + nl);
#endif
  W_ORD(if (w_ord_text(s->data, (size_t)s->len) && w_ord_text("\n", nl)) return);
  w_out_lock();
  fflush(stdout);
  fwrite(s->data, 1, (size_t)s->len, stderr);
  if (nl) fputc('\n', stderr);
  w_out_unlock();
}
/* Reading stdin: a prompt this task printed must show, so every group that
   holds its output gives up order. */
W_RT void w_out_unhold(void) {
  WOut *o = w_cur_out();
  w_out_lock();
  while (o) {
    WGroup *g = o->g;
    if (!w_out_through(o)) w_out_spill(g);
    o = g->parent;
  }
  w_out_unlock();
}
W_RT void w_group_deadline(void *p) { w_group_cancel((WGroup *)p); }
/* ordered: 0 for `group g interleaved` */
static void (*w_group_abandon)(WGroup *g);
static void (*w_group_forget)(WGroup *g);
W_RT WGroup *w_group_new(int ordered) {
  /* through pointers, so that a program without groups does not hold the
     code of joining one (in the WebAssembly build, of switching stacks) */
  /* every group stores the same two, from any thread: atomically, since a
     plain store would be a data race */
  __atomic_store_n(&w_group_abandon, w_group_cleanup, __ATOMIC_RELAXED);
  __atomic_store_n(&w_group_forget, w_group_release_tasks, __ATOMIC_RELAXED);
  WGroup *g = (WGroup *)w_alloc_k(sizeof(WGroup), WK_GROUP);
  memset(g, 0, sizeof *g);
  g->rc = 1; g->cap = 8;
  g->deadline.pos = -1;
  pthread_mutex_init(&g->mu, NULL);
  g->tasks = (WTask **)w_raw(sizeof(WTask *) * (size_t)g->cap);
  g->parent = w_cur_out();
  W_ORD(w_ord_group(g, false));
  if (ordered) {
    w_out_lock();
    g->ordered = 1; g->live = 1;
    g->live_next = w_live_groups;
    if (w_live_groups) w_live_groups->live_prev = g;
    w_live_groups = g;
    w_out_unlock();
  }
  return g;
}
/* A group with a deadline ms milliseconds from now. */
W_RT WGroup *w_group_new_until(int64_t ms, int ordered) {
  WGroup *g = w_group_new(ordered);
  W_ORD(w_ord_group(g, true));
  if (ms <= 0) { g->cancelled = 1; g->stopping = 1; __atomic_fetch_add(&w_stopping, 1, __ATOMIC_RELAXED); return g; }
  g->deadline.at = w_deadline_ms(ms); g->deadline.fire = w_group_deadline; g->deadline.arg = g;
  w_tm_add(&g->deadline);
  return g;
}
/* A group that is cancelled when c closes or gives a value. It waits on c
   as a receiver does (g->uw); a channel that is ready already stops it
   before it starts, as a deadline of 0 ms does. */
W_RT WGroup *w_group_new_until_recv(WChan *c, int ordered) {
  WGroup *g = w_group_new(ordered);
  W_ORD(w_ord_group(g, true); g->utok.ord = w_ord_new_id(); w_ord_chan(c, false, true));
  WSelOp op;
  memset(&op, 0, sizeof op);
  op.c = c; op.on = 1; op.val = w_raw(c->esz);
  WChWait *wake = NULL;
  w_ch_lock(c);
  int ready = w_sel_try(&op, &wake);
  if (!ready) {
    Chan_share(c);
    g->until = Chan_dup(c);
    g->uw.val = op.val; g->uw.sel = &g->utok; g->uw.g = g;
    w_chq_push(&c->rq, &c->rq_t, &g->uw);
  }
  w_ch_unlock(c);
  if (wake) w_ch_wake(wake);
  if (ready) {
    if (op.ok && c->edrop) c->edrop(op.val);
    free(op.val);
    g->cancelled = 1; g->stopping = 1; __atomic_fetch_add(&w_stopping, 1, __ATOMIC_RELAXED);
  }
  return g;
}
/* The group is done with its channel: take it off the receivers, or, when
   it was claimed, wait for whoever claimed it to finish cancelling. */
static void w_group_unwatch(WGroup *g) {
  WChan *c = g->until;
  if (!c) return;
  int zero = 0;
  W_ORD(w_ord_chan(c, false, true));
  w_ch_lock(c);
  int ours = __atomic_compare_exchange_n(&g->utok.done, &zero, 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
  if (ours) w_chq_remove(&c->rq, &c->rq_t, &g->uw);
  w_ch_unlock(c);
  if (!ours) while (!__atomic_load_n(&g->stopped, __ATOMIC_ACQUIRE)) sched_yield();
  g->until = NULL;   /* only now: whoever claimed it read it */
  free(g->uw.val);
  Chan_drop(c);
}
/* What a task's f says while w_group_cancel uses the fiber. */
#define W_TASK_HELD ((WFiber *)1)
/* The task no longer has a fiber anyone may cancel. */
static void w_task_let_go(WTask *t) {
  for (int i = 1;; i++) {
    WFiber *f = __atomic_load_n(&t->f, __ATOMIC_ACQUIRE);
    if (f != W_TASK_HELD && __atomic_compare_exchange_n(&t->f, &f, NULL, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) return;
    if (i % 100) w_cpu_relax(); else sched_yield();
  }
}
/* Cancel every task still running, and every task started from now on. */
W_RT void w_group_cancel(WGroup *g) {
  W_ORD(w_ord_stop(g));
  w_mu_lock(&g->mu);
  __atomic_store_n(&g->cancelled, 1, __ATOMIC_SEQ_CST);
  if (!g->stopping) { g->stopping = 1; __atomic_fetch_add(&w_stopping, 1, __ATOMIC_RELAXED); }
  for (int64_t i = 0; i < g->n; i++) {
    WTask *t = g->tasks[i];
    if (!t) continue;
    /* borrowed for a moment, so a task finishing now waits to let go of it;
       one that has no fiber yet sees g->cancelled when it gets one */
    WFiber *f = __atomic_load_n(&t->f, __ATOMIC_SEQ_CST);
    if (!f || !__atomic_compare_exchange_n(&t->f, &f, W_TASK_HELD, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) continue;
    w_cancel_fiber(f);
    __atomic_store_n(&t->f, f, __ATOMIC_RELEASE);
  }
  if (g->body) w_interrupt_fiber(g->body, 0);   /* the body stops at its next wait too */
  pthread_mutex_unlock(&g->mu);
}
/* Enter and leave a group body under its deadline. */
W_RT void w_scope_push(WScope *sc, WGroup *g) {
  WFiber *f = w_current();
  sc->g = g; sc->stop = &g->cancelled;
  w_mu_lock(&g->mu);
  g->body = f;
  pthread_mutex_unlock(&g->mu);
  w_flock(f);
  sc->prev = f->scopes; f->scopes = sc;
  w_funlock(f);
}
W_RT void w_scope_pop(WScope *sc) {
  WFiber *f = w_current();
  if (f->scopes != sc) return;   /* already left (a stop passed on) */
  pthread_mutex_lock(&sc->g->mu);
  sc->g->body = NULL;
  pthread_mutex_unlock(&sc->g->mu);
  w_flock(f);
  f->scopes = sc->prev;
  w_funlock(f);
}
/* The body unwound to its boundary c. Its own deadline stopping it ends the
   body: groups it started and left are cancelled and joined, what else it
   made is handed on, and the join goes on. A panic, the task's own
   cancellation or an outer deadline passes on. */
W_RT void w_scope_land(WCatch *c, WScope *sc) {
  WFiber *f = w_current();
  int mine = c->cancel == 1 && __atomic_load_n(sc->stop, __ATOMIC_ACQUIRE) && !__atomic_load_n(&f->cancelled, __ATOMIC_ACQUIRE) && !w_scopes_stopped(sc->prev);
  if (mine) {
    f->unwinding = 0;   /* the body has stopped; the code after the group runs as usual */
    for (;;) {
      WHdr *h = c->objs.next;
      while (h != &c->objs && h->kind != WK_GROUP) h = h->next;
      if (h == &c->objs) break;
      WGroup *g = (WGroup *)(h + 1);
      w_group_cleanup(g);   /* stopped: cancels its tasks, then waits for them */
      w_group_release_tasks(g);
      pthread_mutex_destroy(&g->mu); free(g->tasks); w_free(g);
    }
    w_catch_end(c);
    return;
  }
  w_catch_end(c);
  w_scope_pop(sc);
  if (c->cancel) w_pass_on(c->cancel, c->to);
  char m[1024], w[512];
  snprintf(m, sizeof m, "%s", c->msg); snprintf(w, sizeof w, "%s", c->where);
  free(c->msg); free(c->where);
  w_panic_c(m, w);
}
#ifndef LIMEN_ONE
struct WBound { WCatch c; WScope sc; char m[1024], w[512]; };
_Static_assert(sizeof(WBound) <= W_BOUND_ROOM, "a boundary's room in a frame");
W_RT void w_bound_start(WBound *b) { w_catch_init(&b->c); }
W_RT void w_bound_scope(WBound *b, WGroup *g) { w_scope_push(&b->sc, g); w_catch_init(&b->c); }
W_RT void w_bound_enter(WBound *b) { WCatch **slot = w_catch_slot(); if (slot) *slot = &b->c; }
W_RT void w_bound_leave(WBound *b) { WCatch **slot = w_catch_slot(); if (slot) *slot = b->c.prev; w_catch_end(&b->c); }
W_RT void w_bound_land(WBound *b) { if (b->c.unwinding) _longjmp(b->c.jb, 1); }
W_RT void w_bound_landed(WBound *b) {
  w_catch_end(&b->c);
  if (b->c.cancel) return;
  snprintf(b->m, sizeof b->m, "%s", b->c.msg); snprintf(b->w, sizeof b->w, "%s", b->c.where);
  free(b->c.msg); free(b->c.where);
}
__attribute__((noreturn)) W_RT void w_bound_pass(WBound *b) {
  if (b->c.cancel) w_pass_on(b->c.cancel, b->c.to);
  w_panic_c(b->m, b->w);
}
W_RT void w_bound_scope_landed(WBound *b) { w_scope_land(&b->c, &b->sc); }
W_RT void w_bound_scope_end(WBound *b) { w_scope_pop(&b->sc); }
#endif
W_RT void w_task_entry(void *p) {
  WTask *volatile t = (WTask *)p;
  WGroup *g = t->g;
  /* a panic ends only this task; the group passes it on when it finishes */
  WCatch c;
  w_catch_init(&c);
  c.prev = NULL;
  WCatch **slot = w_catch_slot();
  if (w_is_cancelled()) {
    Clo_drop(t->fn);   /* cancelled before it started: it never runs */
    t->cancelled = 1;
  } else if (_setjmp(c.jb) == 0) {
    WCatch *guard __attribute__((cleanup(w_catch_land))) = &c;
    *slot = &c;
    t->run(t);
    *slot = NULL;
    /* the result was shared by run(); anything else this task allocated and
       that is still alive is garbage (a panic it caught may have left some) */
    w_catch_release(&c);
  } else {
    w_catch_release(&c);
    Clo_drop(t->fn);   /* run() did not get to drop it */
    if (c.cancel) t->cancelled = 1;
    else { t->pmsg = c.msg; t->pwhere = c.where; }
  }
  /* finished: its output goes out once the tasks before it have. Until the
     body has ended nothing goes out, and only the body starts tasks, so the
     task takes neither the output lock nor the group's, which every task
     finishing would otherwise queue on: it leaves itself on g->finished for
     w_spawn to take off the group's lists. Whichever of this store and the
     body's end (w_group_wait) comes second sees the other and releases what
     can go. */
  bool keep = t->keep;
  W_ORD(w_ord_end(g));
  __atomic_store_n(&t->out.done, 1, __ATOMIC_SEQ_CST);
  w_count_task(0);
#ifndef LIMEN_ONE
  w_lim_use(W_LIM_TASKS, -1);
#endif
  w_task_let_go(t);
  WFiber *wake = NULL;
  WTask *dead = NULL;
  if (!__atomic_load_n(&g->body_done, __ATOMIC_SEQ_CST)) {
    /* one whose result the group keeps stays on its lists until the body
       ends, so there is nothing to tell the body */
    if (!keep) {
      WTask *top = __atomic_load_n(&g->finished, __ATOMIC_RELAXED);
      do t->below = top; while (!__atomic_compare_exchange_n(&g->finished, &top, t, 1, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED));
    }
    /* another task is still running: the group stays until that one is done.
       The last takes the lock, so it is done with the group before whoever
       waits for it frees it. */
    int64_t left = __atomic_load_n(&g->pending, __ATOMIC_RELAXED);
    while (left > 1) if (__atomic_compare_exchange_n(&g->pending, &left, left - 1, 1, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) return;
    w_mu_lock(&g->mu);
  } else {
    w_out_lock();
    w_out_advance(g);
    w_out_unlock();
    w_mu_lock(&g->mu);
    t->done = 1;
    /* nothing will read it again: free it now, not when the group ends */
    if (!t->keep && !t->linked && !t->pmsg) { g->tasks[t->idx] = NULL; g->holes++; dead = t; }
  }
  if (__atomic_sub_fetch(&g->pending, 1, __ATOMIC_ACQ_REL) == 0 && g->waiter) {
    if (w_tok_claim(g->wtok, 0)) wake = g->waiter;
    g->waiter = NULL; g->wtok = NULL;
  }
  pthread_mutex_unlock(&g->mu);
  if (dead) w_free(dead);
  if (wake) w_wake(wake);
}
/* The fiber of a task a worker has taken off a queue. */
static WFiber *w_task_start(WFiber *p) {
  WTask *t = (WTask *)p;
  WFiber *f = w_fiber_new(w_task_entry, t, w_task_stack);
  f->out = t->linked ? &t->out : t->g->parent;
  __atomic_store_n(&t->f, f, __ATOMIC_SEQ_CST);
  W_ORD(w_ord_started(t, f));
  if (__atomic_load_n(&t->g->cancelled, __ATOMIC_SEQ_CST)) __atomic_store_n(&f->cancelled, 1, __ATOMIC_RELEASE);
  return f;
}
static void w_step_aside(bool stays);   /* each scheduler has its own */
/* The closure and everything it references become shared before any other
   thread can see them. */
/* keep: the task's result goes in the group's list (false for a task that returns ()) */
W_RT bool w_float_below(double a, double b) { return a < b; }
W_RT bool w_float_up_to(double a, double b) { return a <= b; }
W_RT bool w_float_below32(float a, float b) { return a < b; }
W_RT bool w_float_up_to32(float a, float b) { return a <= b; }
#define W_AHEAD 64   /* tasks a group's body counts in its pending at a time */
static void w_spawn_task(WGroup *g, WClo *fn, void (*run)(WTask *), size_t slot, bool keep, void (*call)(WClo *, void *), const WElem *of) {
#ifndef LIMEN_ONE   /* one thread there */
  pthread_once(&w_pool_once, w_pool_start);
#endif
  Clo_share(fn);
  w_count_task(1);
#ifndef LIMEN_ONE
  w_lim_use(W_LIM_TASKS, 1);
#endif
  WTask *t = (WTask *)w_alloc(sizeof(WTask) + slot);
  t->next = NULL; t->start = w_task_start;
  t->fn = fn; t->run = run; t->g = g; t->pmsg = NULL; t->pwhere = NULL; t->f = NULL; t->done = 0; t->cancelled = 0; t->keep = keep; t->linked = 0; t->call = call; t->of = of;
  memset(&t->out, 0, sizeof t->out);
  t->out.g = g;
  /* an ordered group holds the task's output in its WOut */
  /* The tasks finished since the last one was started: those that printed
     nothing have nothing to hold, so take them off the list. After the body
     ends w_out_advance does this. */
  WTask *finished = __atomic_load_n(&g->finished, __ATOMIC_RELAXED) ? __atomic_exchange_n(&g->finished, NULL, __ATOMIC_ACQUIRE) : NULL;
  w_out_lock();
  for (WTask *p = finished; p; p = p->below) {
    if (p->out.inlist && !p->out.buf) w_out_unlink(g, &p->out);
    if (!p->out.inlist) p->linked = 0;
  }
  if (g->ordered) {
    t->linked = 1;
    t->out.prev = g->last; t->out.next = NULL; t->out.inlist = 1;
    if (g->last) g->last->next = &t->out; else g->first = &t->out;
    g->last = &t->out;
  }
  w_out_unlock();
  w_mu_lock(&g->mu);
  /* and free those nobody needs any more now, not when the group ends (a
     loop starting a million tasks would otherwise keep them all) */
  WTask *dead = NULL;
  while (finished) {
    WTask *p = finished;
    finished = p->below;
    p->done = 1;
    if (!p->keep && !p->linked && !p->pmsg) {
      g->tasks[p->idx] = NULL; g->holes++;
      p->below = dead; dead = p;
    }
  }
  if (g->n == g->cap && g->holes * 2 >= g->n) {
    /* mostly freed tasks: close the gaps, keeping spawn order */
    int64_t k = 0;
    for (int64_t i = 0; i < g->n; i++) if (g->tasks[i]) { g->tasks[k] = g->tasks[i]; g->tasks[k]->idx = k; k++; }
    g->n = k; g->holes = 0;
  }
  if (g->n == g->cap) { g->cap *= 2; g->tasks = (WTask **)w_realloc(g->tasks, w_bytes(g->cap, sizeof(WTask *))); }
  t->idx = g->n;
  g->tasks[g->n++] = t;
  if (g->cancelled) {   /* past the deadline: the task never runs */
    t->done = 1; t->cancelled = 1;
    pthread_mutex_unlock(&g->mu);
    while (dead) { WTask *n = dead->below; w_free(dead); dead = n; }
    w_out_lock();
    t->out.done = 1;
    w_out_advance(g);
    w_out_unlock();
    Clo_drop(fn);
    return;
  }
  /* counted some at a time: every task that finishes writes there too */
  if (g->ahead == 0) { g->ahead = W_AHEAD; __atomic_fetch_add(&g->pending, W_AHEAD, __ATOMIC_ACQ_REL); }
  g->ahead--;
  pthread_mutex_unlock(&g->mu);
  while (dead) { WTask *n = dead->below; w_free(dead); dead = n; }
  W_ORD(w_ord_spawn(t));
  w_ready((WFiber *)t);
  /* A body starting many tasks without waiting would otherwise start them
     all before any runs, holding them all at once (with one thread, a
     million of them). Once this worker has W_SPAWN_YIELD queued, the body
     steps aside and they run; it continues after them. Not on virtual
     time, where the order tasks run in stays exactly start order. */
  if (!w_virtual) {
    WWorker *w = w_self();
    if (w && w_rq_len(w) >= W_SPAWN_YIELD) w_step_aside(true);
  }
}
W_RT void w_spawn(WGroup *g, WClo *fn, void (*run)(WTask *), size_t slot, bool keep) { w_spawn_task(g, fn, run, slot, keep, NULL, NULL); }
static void w_run_as(WTask *t) {
  t->call(t->fn, t->slot);
  if (t->of->share) t->of->share(t->slot);
  Clo_drop(t->fn);
}
W_RT void w_hold(int64_t n) { w_current()->hold += (int)n; }
W_RT void w_spawn_as(WGroup *g, WClo *fn, const WElem *e, void (*call)(WClo *, void *), bool keep) { w_spawn_task(g, fn, w_run_as, (size_t)e->size, keep, call, e); }
/* The results of the group's tasks, in start order, once they have all
   finished: a list of `e`. With `tag` (not -1) each is an Option of the
   task's result, None for a task that was cancelled. */
W_RT void *w_group_results(WGroup *g, const WElem *e, int64_t size, int64_t at, int64_t tag) {
  w_group_wait(g, 1);
  w_group_reraise(g);
  WListAny *l = w_list_new(g->n, e);
  for (int64_t i = 0; i < g->n; i++) {
    WTask *t = g->tasks[i];
    if (!t || !t->keep) continue;
    char *to = w_nth(l->data, l->len++, e->size);
    if (tag < 0) { memcpy(to, t->slot, (size_t)size); continue; }
    memset(to, 0, (size_t)e->size);
    *(int32_t *)(to + tag) = t->cancelled ? 1 : 0;
    if (!t->cancelled) memcpy(to + at, t->slot, (size_t)size);
  }
  w_group_release_tasks(g);
  return l;
}
/* The object of a boxed enum (layout.lmn), as variant 0, of `size` bytes and
   with what drops its payload; what it holds is still to be written. */
static char *w_box_new(int64_t size, void (*kids)(void *)) {
  char *o = (char *)w_alloc_k((size_t)size, WK_PLAIN);
  *(int64_t *)o = 1; *(int32_t *)(o + 8) = 0; w_set_kids(o, kids);
  return o;
}
/* w_group_results with a deadline, where the Option is boxed: its object has
   `box` bytes, dropped by `kids` */
W_RT void *w_group_boxes(WGroup *g, const WElem *e, int64_t size, int64_t at, int64_t box, void (*kids)(void *)) {
  w_group_wait(g, 1);
  w_group_reraise(g);
  WListAny *l = w_list_new(g->n, e);
  for (int64_t i = 0; i < g->n; i++) {
    WTask *t = g->tasks[i];
    if (!t || !t->keep) continue;
    const void *o = &w_bare[1];
    if (!t->cancelled) { char *b = w_box_new(box, kids); memcpy(b + at, t->slot, (size_t)size); o = b; }
    ((const void **)l->data)[l->len++] = o;
  }
  w_group_release_tasks(g);
  return l;
}
static void w_try_call(void *out, WClo *fn, void (*call)(WClo *, void *), int64_t at, int64_t err, int64_t tag, void *cell) {
  WCatch c;
  w_catch_init(&c);
  WCatch **slot = w_catch_slot();
  if (_setjmp(c.jb) == 0) {
    WCatch *guard __attribute__((cleanup(w_catch_land))) = &c;
    *slot = &c;
    call(fn, (char *)out + at);
    *slot = c.prev;
    w_catch_end(&c);
    *(int32_t *)((char *)out + tag) = 0;
    return;
  }
  w_catch_release(&c);
  if (cell && w_stopped(&c, cell)) {
    *(WStr **)((char *)out + err) = Str_from("", 0);
    *(int32_t *)((char *)out + tag) = 1;
    return;
  }
  if (c.cancel) w_pass_on(c.cancel, c.to);   /* a cancellation passes through `catch` */
  WStr *m = Str_from(c.msg, (int64_t)strlen(c.msg));
  free(c.msg); w_caught_at(c.where);
  *(WStr **)((char *)out + err) = m;
  *(int32_t *)((char *)out + tag) = 1;
}
W_RT void w_catch_call(void *out, WClo *fn, void (*call)(WClo *, void *), int64_t at, int64_t err, int64_t tag) {
  w_try_call(out, fn, call, at, err, tag, NULL);
}
__attribute__((noreturn)) W_RT void w_stop_call(void *out, void *cell) { (void)out; w_stop_unwind(cell); }
W_RT void w_handle_call(void *out, WClo *fn, void (*call)(WClo *, void *), int64_t places, void *cell) {
  /* where its value, its message and its tag go, 20 bits each */
  w_try_call(out, fn, call, places & 0xfffff, places >> 20 & 0xfffff, places >> 40, cell);
}
/* Wait for every task, then take the deadline off the timer thread (after
   this, nothing else touches the group). A cancelled joiner stops waiting
   and unwinds; the boundary it unwinds to then cancels the group's tasks
   and joins it again, not cancellably (w_group_cleanup). */
W_RT void w_group_wait(WGroup *g, int cancellable) {
  /* the body has ended: the tasks' output can start to go out */
  w_out_lock();
  if (!g->body_done) { __atomic_store_n(&g->body_done, 1, __ATOMIC_SEQ_CST); w_out_advance(g); }
  w_out_unlock();
  w_mu_lock(&g->mu);
  int64_t ahead = g->ahead;
  g->ahead = 0;
  bool waited = false;
  if (__atomic_sub_fetch(&g->pending, ahead, __ATOMIC_ACQ_REL) > 0) {
    WSel tok;
    if (cancellable) {
      if (!w_wait_begin(&tok)) { pthread_mutex_unlock(&g->mu); w_cancel_unwind(); }
    } else {
      tok.done = 0; tok.fired = -1; tok.ord = 0;
      w_prepare_park();
    }
    waited = true;
    W_ORD(w_ord_join_point(NULL, false));
    g->waiter = w_current(); g->wtok = &tok;
    pthread_mutex_unlock(&g->mu);
    w_park_now(W_FOR_GROUP);
    /* resumed by the last task (w_wake's atomics order its writes before
       ours) or by cancellation */
    if (cancellable) {
      w_wait_end();
      if (w_tok_fired(&tok) == W_CANCEL) {
        w_mu_lock(&g->mu);
        if (g->wtok == &tok) { g->waiter = NULL; g->wtok = NULL; }
        pthread_mutex_unlock(&g->mu);
        w_cancel_unwind();
      }
    }
  } else pthread_mutex_unlock(&g->mu);
  (void)waited;
  W_ORD(w_ord_join_point(g, waited));
  if (g->deadline.fire) w_tm_remove(&g->deadline);
  w_group_unwatch(g);
  /* every task has stopped and nothing can cancel it any more: the
     group no longer makes checkpoints look */
  w_mu_lock(&g->mu);
  if (g->stopping == 1) { g->stopping = 2; __atomic_fetch_sub(&w_stopping, 1, __ATOMIC_RELAXED); }
  pthread_mutex_unlock(&g->mu);
  /* every task has finished, so all their output has gone out */
  w_out_lock();
  w_live_remove(g);
  w_out_unlock();
}
/* Joining a group whose code is being abandoned (a panic, a `stop`, or the
   task running it was cancelled): a cancellation reaches its tasks too, and
   a `stop` cancels them. */
W_RT void w_group_cleanup(WGroup *g) {
  if (w_is_cancelled() || w_current()->stops) w_group_cancel(g);
  w_group_wait(g, 0);
}
W_RT void w_group_release_tasks(WGroup *g) {
  for (int64_t i = 0; i < g->n; i++) if (g->tasks[i]) { free(g->tasks[i]->pmsg); free(g->tasks[i]->pwhere); free(g->tasks[i]->out.buf); w_free(g->tasks[i]); }
  g->n = 0; g->holes = 0;
}
/* After every task finished: pass on the first panic, in spawn order. */
W_RT void w_group_reraise(WGroup *g) {
  for (int64_t i = 0; i < g->n; i++)
    if (g->tasks[i] && g->tasks[i]->pmsg) {
      char m[1024], w[512];
      snprintf(m, sizeof m, "%s", g->tasks[i]->pmsg);
      snprintf(w, sizeof w, "%s", g->tasks[i]->pwhere);
      w_group_release_tasks(g);
      w_panic_c(m, w);
    }
}
/* The last reference can go before the join when the group's body panics:
   its tasks may still be running, so wait for them before freeing. */
W_RT void Group_drop(WGroup *g) {
  if (--g->rc == 0) {
    w_group_cleanup(g);
    w_group_release_tasks(g);
    pthread_mutex_destroy(&g->mu); free(g->tasks); w_free(g);
  }
}

W_RT WChan *w_chan_new(int64_t cap, size_t esz, void (*edrop)(void *), void (*eshare)(void *), const char *where) {
  if (cap < 0) w_panic_c("channel capacity cannot be negative", where);
  WChan *c = (WChan *)w_alloc_k(sizeof(WChan), WK_CHAN);
  memset(c, 0, sizeof *c);
  c->rc = 1; c->cap = cap; c->esz = esz ? esz : 1;
  c->buf = (char *)w_raw(w_bytes(cap, c->esz));
  c->edrop = edrop; c->eshare = eshare;
  pthread_mutex_init(&c->mu, NULL);
  W_ORD(w_ord_made(c));
  return c;
}
W_RT WChan *w_chan_make(int64_t cap, const WElem *e, const char *where) { return w_chan_new(cap, (size_t)e->size, e->drop, e->share, where); }
W_RT void Chan_drop(WChan *c) {
  if (!w_rc_dec(&c->rc)) return;
  if (c->edrop) for (int64_t i = 0; i < c->len; i++) c->edrop(c->buf + ((c->head + i) % c->cap) * c->esz);
  free(c->buf);
  pthread_mutex_destroy(&c->mu);
  w_free(c);
}
W_RT void Chan_show(WBuf *b, WChan *c, bool top) { (void)c; (void)top; buf_puts(b, "<chan>"); }

W_RT void w_chq_push(WChWait **h, WChWait **t, WChWait *w) {
  w->next = NULL; w->prev = *t; w->queued = 1;
  if (*t) (*t)->next = w; else *h = w;
  *t = w;
}
W_RT WChWait *w_chq_pop(WChWait **h, WChWait **t) { WChWait *w = *h; if (w) w_chq_remove(h, t, w); return w; }
/* The next waiter that can still be woken: a plain one, or a select this
   call manages to claim. Stale select waiters are dropped. */
W_RT WChWait *w_chq_pop_live(WChWait **h, WChWait **t) {
  WChWait *w;
  while ((w = w_chq_pop(h, t))) {
    if (!w->sel) return w;
    int zero = 0;
    W_ORD(w_ord_claim(w->sel, !w->sel->done));
    if (__atomic_compare_exchange_n(&w->sel->done, &zero, 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
      w->sel->fired = w->idx;
      return w;
    }
  }
  return NULL;
}
/* Take w out, if it is still in: one step however many wait, since a
   channel can be what every task of a server waits on. */
W_RT void w_chq_remove(WChWait **h, WChWait **t, WChWait *w) {
  if (!w->queued) return;
  w->queued = 0;
  if (w->prev) w->prev->next = w->next; else *h = w->next;
  if (w->next) w->next->prev = w->prev; else *t = w->prev;
}

#ifdef LIMEN_BOARD
uint32_t w_ch_depth, w_ch_mask;
static WChWait *w_irq_cancels;   /* those an interrupt's handler took off a channel, for groups to cancel */
#endif
/* Wake the task of a waiter taken off a channel, or cancel the group it
   stands for, dropping the value it was given. Called with no lock held;
   once g->stopped is set the group may be gone. */
W_RT void w_ch_wake(WChWait *w) {
  WGroup *g = w->g;
  if (!g) { w_wake(w->f); return; }
#ifdef LIMEN_BOARD
  /* cancelling is the scheduler's: it stops other tasks */
  if (w_in_handler()) { uint32_t m = w_mask(); w->next = w_irq_cancels; w_irq_cancels = w; w_unmask(m); return; }
#endif
  if (w->ok && g->until->edrop) g->until->edrop(w->val);
  w_group_cancel(g);
  __atomic_store_n(&g->stopped, 1, __ATOMIC_RELEASE);
}

W_RT void w_chan_send(WChan *c, void *v, const char *where) {
  if (c->eshare) c->eshare(v);
  W_ORD(w_ord_chan(c, true, false));
  w_ch_lock(c);
  if (c->closed) { w_ch_unlock(c); if (c->edrop) c->edrop(v); w_panic_c("send on a closed channel", where); }
  WChWait *r = w_chq_pop_live(&c->rq, &c->rq_t);
  if (r) {                                       /* a receiver is waiting: hand the value over */
    memcpy(r->val, v, c->esz); r->ok = 1;
    w_ch_unlock(c);
    w_ch_wake(r);
    return;
  }
  if (c->len < c->cap) {
    W_ORD(w_ord_cell(c, (c->head + c->len) % c->cap, NULL));
    memcpy(c->buf + ((c->head + c->len) % c->cap) * c->esz, v, c->esz);
    c->len++;
    w_ch_unlock(c);
    return;
  }
  WSel tok;
  WChWait me = { w_current(), v, 0, NULL, &tok, 0 };
  if (!w_wait_begin(&tok)) { W_ORD(w_ord_left(c, true)); w_ch_unlock(c); if (c->edrop) c->edrop(v); w_cancel_unwind(); }
  w_chq_push(&c->sq, &c->sq_t, &me);
  w_ch_unlock(c);
  w_park_now(W_FOR_SEND);
  w_wait_end();
  if (w_tok_fired(&tok) == W_CANCEL) {
    W_ORD(w_ord_left(c, true));
    w_ch_lock(c);
    w_chq_remove(&c->sq, &c->sq_t, &me);
    w_ch_unlock(c);
    if (c->edrop) c->edrop(v);
    w_cancel_unwind();
  }
  if (!me.ok) { if (c->edrop) c->edrop(v); w_panic_c("send on a closed channel", where); }
}

W_RT bool w_chan_recv(WChan *c, void *out) {
  W_ORD(w_ord_chan(c, false, false));
  w_ch_lock(c);
  if (c->len > 0) {
    W_ORD(w_ord_cell(c, c->head, NULL));
    memcpy(out, c->buf + c->head * c->esz, c->esz);
    c->head = (c->head + 1) % c->cap; c->len--;
    WChWait *s = w_chq_pop_live(&c->sq, &c->sq_t);
    if (s) {                                     /* a sender was waiting for room */
      W_ORD(w_ord_cell(c, (c->head + c->len) % c->cap, s->f));
      memcpy(c->buf + ((c->head + c->len) % c->cap) * c->esz, s->val, c->esz);
      c->len++; s->ok = 1;
      w_ch_unlock(c);
      w_wake(s->f);
      return true;
    }
    w_ch_unlock(c);
    return true;
  }
  WChWait *s = w_chq_pop_live(&c->sq, &c->sq_t);
  if (s) {                                       /* unbuffered: take it from a waiting sender */
    W_ORD(w_ord_from(s->f));
    memcpy(out, s->val, c->esz); s->ok = 1;
    w_ch_unlock(c);
    w_wake(s->f);
    return true;
  }
  if (c->closed) { W_ORD(w_ord_closed(c, false)); w_ch_unlock(c); return false; }
  WSel tok;
  WChWait me = { w_current(), out, 0, NULL, &tok, 0 };
  if (!w_wait_begin(&tok)) { W_ORD(w_ord_left(c, false)); w_ch_unlock(c); w_cancel_unwind(); }
  w_chq_push(&c->rq, &c->rq_t, &me);
  w_ch_unlock(c);
  w_park_now(W_FOR_RECV);
  w_wait_end();
  if (w_tok_fired(&tok) == W_CANCEL) {
    W_ORD(w_ord_left(c, false));
    w_ch_lock(c);
    w_chq_remove(&c->rq, &c->rq_t, &me);
    w_ch_unlock(c);
    w_cancel_unwind();
  }
  return me.ok;
}
W_RT void w_chan_next(void *out, WChan *c, int64_t at, int64_t tag) {
  bool ok = w_chan_recv(c, (char *)out + at);
  *(int32_t *)((char *)out + tag) = ok ? 0 : 1;
}
/* the same where the Option is boxed, as in w_group_boxes: the value is
   received beside the object, since a cancellation unwinds from here */
W_RT void w_chan_next_box(void *out, WChan *c, int64_t at, int64_t box, void (*kids)(void *)) {
  const void *o = &w_bare[1];
  void *v = __builtin_alloca(c->esz);
  if (w_chan_recv(c, v)) { char *b = w_box_new(box, kids); memcpy(b + at, v, c->esz); o = b; }
  *(const void **)out = o;
}

W_RT void w_chan_close(WChan *c, const char *where) {
  if (!w_chan_shut(c)) w_panic_c("close of a closed channel", where);
}
/* Close c from any thread. Returns 0 if it was closed already. */
W_RT int w_chan_shut(WChan *c) {
  W_ORD(w_ord_chan(c, true, false); w_ord_closed(c, true));
  w_ch_lock(c);
  if (c->closed) { w_ch_unlock(c); return 0; }
  c->closed = 1;
  /* claim every waiter now, under the lock; wake them after it */
  WChWait *wake = NULL, *w;
  while ((w = w_chq_pop_live(&c->rq, &c->rq_t))) { w->ok = 0; w->next = wake; wake = w; }
  while ((w = w_chq_pop_live(&c->sq, &c->sq_t))) { w->ok = 0; w->next = wake; wake = w; }
  int outside = c->outside;
  c->outside = 0;
  w_ch_unlock(c);
  while (wake) { WChWait *n = wake->next; w_ch_wake(wake); wake = n; }
  /* after the wakes: until then its receivers are still waiting */
  if (outside) __atomic_fetch_sub(&w_io_waiters, 1, __ATOMIC_SEQ_CST);
  return 1;
}

W_RT void w_catch_release(WCatch *c) {
  WHdr *end = &c->objs;
  /* 1. nothing abandoned may be freed by the decrements below */
  for (WHdr *h = end->next; h != end; h = h->next) *(int64_t *)(h + 1) = W_DYING;
  /* 2. give back the references they hold, the normal way: outside objects
     get their counts back (and may be freed), abandoned ones stay */
  for (WHdr *h = end->next; h != end; h = h->next) {
    void *o = h + 1;
    if (h->kids) h->kids(o);
    if (h->kind == WK_CHAN) {
      WChan *ch = (WChan *)o;
      if (ch->edrop) for (int64_t i = 0; i < ch->len; i++) ch->edrop(ch->buf + ((ch->head + i) % ch->cap) * ch->esz);
    }
    if (h->kind == WK_GROUP) __atomic_load_n(&w_group_abandon, __ATOMIC_RELAXED)((WGroup *)o); /* its tasks still run: let them finish */
  }
  /* 3. free them */
  while (end->next != end) {
    WHdr *h = end->next;
    w_hdr_unlink(h);
    void *o = h + 1;
    switch (h->kind) {
      case WK_LIST: w_free(((WListAny *)o)->data); w_free(o); break;
      case WK_MAP: {
        WMapAny *m = (WMapAny *)o;
        w_free(m->keys);
        if (m->idx) { w_free(m->vals); w_free(m->live); w_free(m->idx); w_free(m->txt); }
        w_free(o);
        break;
      }
      case WK_CAP: Cap_release((WCap *)o); break;
      case WK_CHAN: {
        WChan *ch = (WChan *)o;
        free(ch->buf);
        pthread_mutex_destroy(&ch->mu);
        w_free(o);
        break;
      }
      case WK_GROUP: {
        WGroup *g = (WGroup *)o;
        __atomic_load_n(&w_group_forget, __ATOMIC_RELAXED)(g);
        pthread_mutex_destroy(&g->mu);
        free(g->tasks);
        w_free(o);
        break;
      }
      default: w_free(o); break;
    }
  }
}

/* the signals `on` listens for */
enum { W_ON_SIGS = 3 };
static const char *const w_on_names[W_ON_SIGS] = { "SIGHUP", "SIGUSR1", "SIGUSR2" };
static int w_signal_of(WStr *name, const char *where) {
  for (int i = 0; i < W_ON_SIGS; i++)
    if ((int64_t)strlen(w_on_names[i]) == name->len && memcmp(w_on_names[i], name->data, (size_t)name->len) == 0) return i;
  w_panic_c("signals: `on` listens for SIGHUP, SIGUSR1 or SIGUSR2 (SIGTERM and SIGINT come through stop_requested)", where);
}
#ifndef LIMEN_ONE
/* ---------- signals ----------
   `root.signals.stop_requested()`: a channel that closes at the first
   SIGTERM or SIGINT. The handlers are installed by the first call, so a
   program that never asks keeps the system's defaults, and a signal the
   program was started ignoring (nohup, a shell's background job) stays
   ignored. The handler only counts and writes a byte; a thread reads it and
   closes the channel. A second signal, or one nobody can hear (the program
   closed the channel itself, or holds it no more), does what the system
   would have done. */
static pthread_mutex_t w_stop_mu = PTHREAD_MUTEX_INITIALIZER;
static WChan *w_stop_ch;
static int w_stop_pipe[2] = { -1, -1 };
static int w_stop_seen;   /* the first of them that came */
/* End the program by the signal's default action. Process 1 of a container
   survives that, so it exits with the status a shell would report. Only
   async-signal-safe calls: the handler uses it. */
__attribute__((noreturn)) static void w_stop_die(int sig) {
  signal(sig, SIG_DFL);
  sigset_t s;
  sigemptyset(&s);
  sigaddset(&s, sig);
  pthread_sigmask(SIG_UNBLOCK, &s, NULL);
  raise(sig);
  _exit(128 + sig);
}
static void w_stop_handler(int sig) {
  int e = errno;
  if (__atomic_exchange_n(&w_stop_seen, sig, __ATOMIC_SEQ_CST)) w_stop_die(sig);
  unsigned char b = (unsigned char)sig;
  ssize_t n = write(w_stop_pipe[1], &b, 1);
  (void)n;
  errno = e;
}
static void *w_stop_thread(void *arg) {
  (void)arg;
  unsigned char b;
  ssize_t n;
  while ((n = read(w_stop_pipe[0], &b, 1)) < 0 && errno == EINTR) {}
  if (n != 1) return NULL;
  /* w_stop_mu is held until this copy is dropped: the tasks the close
     wakes can finish the program, and w_stop_release, which the leak check
     calls, must not find the copy still held */
  pthread_mutex_lock(&w_stop_mu);
  WChan *c = w_stop_ch ? Chan_dup(w_stop_ch) : NULL;
  if (!c) {   /* main has returned: the program is ending already */
    pthread_mutex_unlock(&w_stop_mu);
    return NULL;
  }
  /* held by w_stop_ch and here alone: no task can hear it */
  if (__atomic_load_n(&c->rc, __ATOMIC_ACQUIRE) == -2 || !w_chan_shut(c)) w_stop_die(b);
  Chan_drop(c);
  pthread_mutex_unlock(&w_stop_mu);
  return NULL;
}
W_RT WChan *w_stop_requested(size_t esz) {
  pthread_mutex_lock(&w_stop_mu);
  if (!w_stop_ch) {
    if (pipe(w_stop_pipe) != 0) {
      pthread_mutex_unlock(&w_stop_mu);
      w_panic_c("signals: cannot make a pipe", "stop_requested");
    }
    fcntl(w_stop_pipe[0], F_SETFD, FD_CLOEXEC);
    fcntl(w_stop_pipe[1], F_SETFD, FD_CLOEXEC);
    WChan *c = w_chan_new(0, esz, NULL, NULL, "stop_requested");
    Chan_share(c);   /* the thread closes it; and it outlives a panic here */
    c->outside = 1;  /* a signal can come at any time, so a task waiting on it is not deadlocked */
    __atomic_fetch_add(&w_io_waiters, 1, __ATOMIC_SEQ_CST);
    w_stop_ch = c;
    pthread_t th;
    pthread_create(&th, NULL, w_stop_thread, NULL);
    pthread_detach(th);
    struct sigaction sa, old;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = w_stop_handler;
    sa.sa_flags = SA_RESTART | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    static const int sigs[] = { SIGTERM, SIGINT };
    for (int i = 0; i < 2; i++)
      if (sigaction(sigs[i], NULL, &old) == 0 && old.sa_handler != SIG_IGN) sigaction(sigs[i], &sa, NULL);
  }
  WChan *c = Chan_dup(w_stop_ch);
  pthread_mutex_unlock(&w_stop_mu);
  return c;
}
/* `root.signals.on(name)`: a channel that gets a () each time the signal
   comes, for SIGHUP, SIGUSR1 and SIGUSR2. Each call makes a channel of its
   own with room for one value: a signal that comes while the value before
   is still unread is counted once, as the system itself counts a signal
   that is pending. The handler of a signal is installed by the first call
   for it, and stays: a program that never asks keeps the system's default
   (SIGHUP ends it), and a signal the program was started ignoring (nohup)
   stays ignored. The handler writes the signal's number to a pipe; one
   thread reads it and hands a () to each channel for it. */
static const int w_on_sigs[W_ON_SIGS] = { SIGHUP, SIGUSR1, SIGUSR2 };
static WChan **w_on_chs[W_ON_SIGS];
static int64_t w_on_n[W_ON_SIGS], w_on_cap[W_ON_SIGS];
static int w_on_installed[W_ON_SIGS];
static int w_on_pipe[2] = { -1, -1 };
static void w_on_handler(int sig) {
  int e = errno;
  unsigned char b = (unsigned char)sig;
  ssize_t n = write(w_on_pipe[1], &b, 1);
  (void)n;
  errno = e;
}
/* Put v in c if a receiver waits or there is room; from any thread.
   Returns 0 when it is full or closed. */
static int w_chan_offer(WChan *c, void *v) {
  w_ch_lock(c);
  if (c->closed) { w_ch_unlock(c); return 0; }
  WChWait *r = w_chq_pop_live(&c->rq, &c->rq_t);
  if (r) {
    memcpy(r->val, v, c->esz); r->ok = 1;
    w_ch_unlock(c);
    w_ch_wake(r);
    return 1;
  }
  if (c->len < c->cap) {
    W_ORD(w_ord_cell(c, (c->head + c->len) % c->cap, NULL));
    memcpy(c->buf + ((c->head + c->len) % c->cap) * c->esz, v, c->esz);
    c->len++;
    w_ch_unlock(c);
    return 1;
  }
  w_ch_unlock(c);
  return 0;
}
static void *w_on_thread(void *arg) {
  (void)arg;
  for (;;) {
    unsigned char b;
    ssize_t n;
    while ((n = read(w_on_pipe[0], &b, 1)) < 0 && errno == EINTR) {}
    if (n != 1) return NULL;
    pthread_mutex_lock(&w_stop_mu);
    for (int i = 0; i < W_ON_SIGS; i++) {
      if (w_on_sigs[i] != (int)b) continue;
      /* a unit value: esz bytes of nothing */
      char unit[16] = { 0 };
      for (int64_t k = 0; k < w_on_n[i]; k++) (void)w_chan_offer(w_on_chs[i][k], unit);
    }
    pthread_mutex_unlock(&w_stop_mu);
  }
}
W_RT WChan *w_signal_on(WStr *name, size_t esz, const char *where) {
  int i = w_signal_of(name, where);
  pthread_mutex_lock(&w_stop_mu);
  if (w_on_pipe[0] < 0) {
    if (pipe(w_on_pipe) != 0) {
      pthread_mutex_unlock(&w_stop_mu);
      w_panic_c("signals: cannot make a pipe", where);
    }
    fcntl(w_on_pipe[0], F_SETFD, FD_CLOEXEC);
    fcntl(w_on_pipe[1], F_SETFD, FD_CLOEXEC);
    pthread_t th;
    pthread_create(&th, NULL, w_on_thread, NULL);
    pthread_detach(th);
  }
  WChan *c = w_chan_new(1, esz, NULL, NULL, where);
  Chan_share(c);   /* the thread sends on it */
  c->outside = 1;  /* a signal can come at any time: a task waiting on it is not deadlocked */
  __atomic_fetch_add(&w_io_waiters, 1, __ATOMIC_SEQ_CST);
  if (w_on_n[i] == w_on_cap[i]) {
    w_on_cap[i] = w_on_cap[i] ? w_on_cap[i] * 2 : 4;
    w_on_chs[i] = (WChan **)realloc(w_on_chs[i], (size_t)w_on_cap[i] * sizeof(WChan *));
    if (!w_on_chs[i]) w_oom();
  }
  w_on_chs[i][w_on_n[i]++] = c;
  if (!w_on_installed[i]) {
    w_on_installed[i] = 1;
    struct sigaction sa, old;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = w_on_handler;
    sa.sa_flags = SA_RESTART | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    if (sigaction(w_on_sigs[i], NULL, &old) == 0 && old.sa_handler != SIG_IGN) sigaction(w_on_sigs[i], &sa, NULL);
  }
  WChan *mine = Chan_dup(c);
  pthread_mutex_unlock(&w_stop_mu);
  return mine;
}
/* The program is ending: let go of the channels. */
W_RT void w_stop_release(void) {
  pthread_mutex_lock(&w_stop_mu);
  if (w_stop_ch) { Chan_drop(w_stop_ch); w_stop_ch = NULL; }
  for (int i = 0; i < W_ON_SIGS; i++) {
    for (int64_t k = 0; k < w_on_n[i]; k++) Chan_drop(w_on_chs[i][k]);
    w_on_n[i] = 0;
  }
  pthread_mutex_unlock(&w_stop_mu);
}

#endif /* !LIMEN_ONE */

/* Try one operation with its channel locked. Returns 1 if done; *wake gets
   a waiter to wake (w_ch_wake) after unlocking. A send on a closed channel returns -1. */
W_RT int w_sel_try(WSelOp *op, WChWait **wake) {
  if (op->send == W_SEL_AFTER) return op->ms <= 0;
  WChan *c = op->c;
  W_ORD(w_ord_chan(c, op->send, true));
  if (op->send) {
    if (c->closed) return -1;
    WChWait *r = w_chq_pop_live(&c->rq, &c->rq_t);
    if (r) { memcpy(r->val, op->val, c->esz); r->ok = 1; *wake = r; op->ok = 1; return 1; }
    if (c->len < c->cap) {
      W_ORD(w_ord_cell(c, (c->head + c->len) % c->cap, NULL));
      memcpy(c->buf + ((c->head + c->len) % c->cap) * c->esz, op->val, c->esz);
      c->len++; op->ok = 1;
      return 1;
    }
    return 0;
  }
  if (c->len > 0) {
    W_ORD(w_ord_cell(c, c->head, NULL));
    memcpy(op->val, c->buf + c->head * c->esz, c->esz);
    c->head = (c->head + 1) % c->cap; c->len--;
    WChWait *s = w_chq_pop_live(&c->sq, &c->sq_t);
    if (s) {
      W_ORD(w_ord_cell(c, (c->head + c->len) % c->cap, s->f));
      memcpy(c->buf + ((c->head + c->len) % c->cap) * c->esz, s->val, c->esz);
      c->len++; s->ok = 1; *wake = s;
    }
    op->ok = 1;
    return 1;
  }
  WChWait *s = w_chq_pop_live(&c->sq, &c->sq_t);
  if (s) {                                       /* unbuffered: take it from a waiting sender */
    W_ORD(w_ord_from(s->f));
    memcpy(op->val, s->val, c->esz); s->ok = 1; *wake = s; op->ok = 1;
    return 1;
  }
  if (c->closed) { op->ok = 0; return 1; }
  return 0;
}
W_RT int w_chan_cmp(const void *a, const void *b) {
  uintptr_t x = (uintptr_t)*(WChan *const *)a, y = (uintptr_t)*(WChan *const *)b;
  return x < y ? -1 : x > y;
}
/* every distinct channel of the select, locked in address order */
W_RT int w_sel_lock(WSelOp *ops, int n, WChan **cs) {
  int m = 0;
  for (int i = 0; i < n; i++) if (ops[i].on && ops[i].c) cs[m++] = ops[i].c;
  qsort(cs, (size_t)m, sizeof(WChan *), w_chan_cmp);
  int k = 0;
  for (int i = 0; i < m; i++) if (k == 0 || cs[k - 1] != cs[i]) cs[k++] = cs[i];
  for (int i = 0; i < k; i++) w_ch_lock(cs[i]);
  return k;
}
W_RT void w_sel_unlock(WChan **cs, int k) { for (int i = k - 1; i >= 0; i--) w_ch_unlock(cs[i]); }

/* A select that is cancelled sends nothing: its values are released, also
   those of arms that their guard turned off. */
W_RT void w_sel_drop_sends(WSelOp *ops, int n) {
  for (int i = 0; i < n; i++) if (ops[i].send == W_SEL_SEND && ops[i].c->edrop) ops[i].c->edrop(ops[i].val);
}
W_RT int w_select(WSelOp *ops, int n, int has_default, const char *where) {
  int any = 0;
  for (int i = 0; i < n; i++) if (ops[i].on) any = 1;
  if (!any && !has_default) { w_sel_drop_sends(ops, n); w_panic_c("every arm of this `select` is turned off by its guard", where); }
  int64_t start = 0;
  for (int i = 0; i < n; i++) {
    if (ops[i].on && ops[i].send == W_SEL_SEND && ops[i].c->eshare) ops[i].c->eshare(ops[i].val);
    if (ops[i].on && ops[i].send == W_SEL_AFTER && ops[i].ms > 0 && !start) start = w_mono_ns();
  }
  /* fast path: one channel at a time, in order */
  for (int i = 0; i < n; i++) {
    if (!ops[i].on) continue;
    WChWait *wake = NULL;
    if (ops[i].c) w_ch_lock(ops[i].c);
    int r = w_sel_try(&ops[i], &wake);
    if (ops[i].c) w_ch_unlock(ops[i].c);
    if (r < 0) { w_sel_drop_sends(ops, n); w_panic_c("send on a closed channel", where); }
    if (r) { if (wake) w_ch_wake(wake); return i; }
  }
  if (has_default) return -1;
  /* slow path: lock them all, try once more, else wait on every one */
  WChan **cs = (WChan **)w_raw(sizeof(WChan *) * (size_t)n);
  WChWait *ws = (WChWait *)w_raw(sizeof(WChWait) * (size_t)n);
  int k = w_sel_lock(ops, n, cs);
  for (int i = 0; i < n; i++) {
    if (!ops[i].on) continue;
    WChWait *wake = NULL;
    int r = w_sel_try(&ops[i], &wake);
    if (r != 0) {
      w_sel_unlock(cs, k);
      free(cs); free(ws);
      if (r < 0) { w_sel_drop_sends(ops, n); w_panic_c("send on a closed channel", where); }
      if (wake) w_ch_wake(wake);
      return i;
    }
  }
  WSel sel;
  WFiber *me = w_current();
  WTimer tm;
  memset(&tm, 0, sizeof tm);
  tm.pos = -1;
  if (!w_wait_begin(&sel)) {
    w_sel_unlock(cs, k);
    free(cs); free(ws);
    w_sel_drop_sends(ops, n);
    w_cancel_unwind();
  }
  for (int i = 0; i < n; i++) {
    if (!ops[i].on) continue;
    if (ops[i].send == W_SEL_AFTER) {   /* the earliest timeout wins; on a tie, the first written */
      int64_t ms = ops[i].ms > (int64_t)1000000000000 ? (int64_t)1000000000000 : ops[i].ms;
      int64_t at = start + ms * 1000000;
      if (!tm.f || at < tm.at) { tm.at = at; tm.f = me; tm.sel = &sel; tm.idx = i; }
      continue;
    }
    ws[i].f = me; ws[i].val = ops[i].val; ws[i].ok = 0; ws[i].sel = &sel; ws[i].idx = i; ws[i].g = NULL; ws[i].queued = 0;
    if (ops[i].send) w_chq_push(&ops[i].c->sq, &ops[i].c->sq_t, &ws[i]);
    else w_chq_push(&ops[i].c->rq, &ops[i].c->rq_t, &ws[i]);
  }
  w_sel_unlock(cs, k);
  if (tm.f) w_tm_add(&tm);
  w_park_now(W_FOR_SELECT);
  /* woken by the channel or timer that claimed us; take our other waiters back */
  if (tm.f) w_tm_remove(&tm);
  k = w_sel_lock(ops, n, cs);
  for (int i = 0; i < n; i++) {
    if (!ops[i].on || ops[i].send == W_SEL_AFTER) continue;
    W_ORD(w_ord_left(ops[i].c, ops[i].send));
    if (ops[i].send) w_chq_remove(&ops[i].c->sq, &ops[i].c->sq_t, &ws[i]);
    else w_chq_remove(&ops[i].c->rq, &ops[i].c->rq_t, &ws[i]);
  }
  w_sel_unlock(cs, k);
  w_wait_end();
  int i = w_tok_fired(&sel);
  if (i == W_CANCEL) { free(cs); free(ws); w_sel_drop_sends(ops, n); w_cancel_unwind(); }
  ops[i].ok = ops[i].send == W_SEL_AFTER ? 1 : ws[i].ok;
  free(cs); free(ws);
  if (ops[i].send && !ops[i].ok) { w_sel_drop_sends(ops, n); w_panic_c("send on a closed channel", where); }
  return i;
}
/* "host:port", host of [A-Za-z0-9.-], port 0..65535 (same rules as the
   interpreter); or "[ipv6]:port", the host kept with its brackets. */
W_RT int w_parse_addr(WStr *a, char *host, size_t hn, int *port) {
  if (a->len > 0 && a->data[0] == '[') {
    int64_t close = -1;
    for (int64_t i = 1; i < a->len; i++) if (a->data[i] == ']') { close = i; break; }
    if (close < 2 || close + 2 >= a->len || a->data[close + 1] != ':' || (size_t)close + 2 > hn || a->len - close - 2 > 5) return 0;
    char inner[64];
    if (close - 1 >= (int64_t)sizeof inner) return 0;
    memcpy(inner, a->data + 1, (size_t)(close - 1)); inner[close - 1] = 0;
    struct in6_addr probe;
    if (inet_pton(AF_INET6, inner, &probe) != 1) return 0;
    int p = 0;
    for (int64_t i = close + 2; i < a->len; i++) {
      if (a->data[i] < '0' || a->data[i] > '9') return 0;
      p = p * 10 + (a->data[i] - '0');
    }
    if (p > 65535) return 0;
    memcpy(host, a->data, (size_t)close + 1); host[close + 1] = 0; lower_ascii(host);
    *port = p;
    return 1;
  }
  int64_t colon = -1;
  for (int64_t i = 0; i < a->len; i++) if (a->data[i] == ':') { if (colon >= 0) return 0; colon = i; }
  if (colon <= 0 || colon >= a->len - 1 || a->len - colon - 1 > 5 || (size_t)colon >= hn) return 0;
  for (int64_t i = 0; i < colon; i++) {
    char ch = a->data[i];
    if (!((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '.' || ch == '-')) return 0;
  }
  int p = 0;
  for (int64_t i = colon + 1; i < a->len; i++) {
    if (a->data[i] < '0' || a->data[i] > '9') return 0;
    p = p * 10 + (a->data[i] - '0');
  }
  if (p > 65535) return 0;
  memcpy(host, a->data, (size_t)colon); host[colon] = 0; lower_ascii(host);
  *port = p;
  return 1;
}
#if !defined(LIMEN_ONE) || defined(LIMEN_WASM_LIB)
#define W_HAS_CONNS 1
#else
#define W_HAS_CONNS 0
#endif
#ifndef LIMEN_ONE /* the poller, sockets, TLS and waiting for stdin: the WebAssembly build has its own (end of this file) */
static WFdState w_fds0[W_FD_BLOCK];
static WFdState *w_fd_blocks[W_FD_BLOCKS] = { w_fds0 };
/* The state of descriptor fd, or NULL if it never had one. */
static inline WFdState *w_fd_known(int fd) {
  if (fd < 0 || fd >= W_MAX_FD) return NULL;
  WFdState *b = __atomic_load_n(&w_fd_blocks[fd / W_FD_BLOCK], __ATOMIC_ACQUIRE);
  return b ? &b[fd % W_FD_BLOCK] : NULL;
}
static WFdState *w_fd_make(int fd) {   /* fd is below W_MAX_FD */
  WFdState **at = &w_fd_blocks[fd / W_FD_BLOCK];
  if (!__atomic_load_n(at, __ATOMIC_ACQUIRE)) {
    WFdState *b = (WFdState *)calloc(W_FD_BLOCK, sizeof(WFdState)), *none = NULL;
    if (!b) w_oom();
    if (!__atomic_compare_exchange_n(at, &none, b, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) free(b);
  }
  return w_fd_known(fd);
}
/* The program is out of descriptors: more, if the system lets it have them.
   They are not taken from the start, as the programs it runs inherit the
   limit, and some of those go through all the numbers below it. */
static int w_more_fds(void) {
  struct rlimit rl;
  if (errno != EMFILE || getrlimit(RLIMIT_NOFILE, &rl) != 0) return 0;
  rlim_t want = rl.rlim_max < (rlim_t)W_MAX_FD ? rl.rlim_max : (rlim_t)W_MAX_FD;
  if (rl.rlim_cur < want) { rl.rlim_cur = want; if (setrlimit(RLIMIT_NOFILE, &rl) == 0) return 1; }
  errno = EMFILE;
  return 0;
}
/* held for a few steps, or an epoll_ctl, and never while a task waits */
static inline void w_fd_lock(WFdState *st) { while (__atomic_exchange_n(&st->lock, 1, __ATOMIC_ACQUIRE)) sched_yield(); }
static inline void w_fd_unlock(WFdState *st) { __atomic_store_n(&st->lock, 0, __ATOMIC_RELEASE); }

/* ---------- a test's own network ----------
   A test that takes `net: virtual Net` or `listen: virtual Listen` has a
   network of its own: its connections are buffers in this process, and any
   name can be listened on. An end of a connection, or a listener, has a
   number from W_MEM_FD up where a socket has its descriptor, and the waits
   of the poller (w_wait_fd_until, w_fd_event), except that what wakes a
   waiter is the other end's call. Such a test always runs on virtual time,
   so its tasks take turns on one thread and nothing here needs a lock; and
   waiting on these ends is not waiting on the outside world, so the clock
   jumps, and a deadlock is reported, as with channels. */
#define W_MEM_FD (1 << 24)
#define W_MEM_CAP (256 * 1024)   /* what an end holds unread: a writer then waits */
typedef struct { size_t n; int64_t at; } WMemLate;
typedef struct {
  int kind;                  /* 0 free, 1 a connection's end, 2 a listener */
  int peer;                  /* the other end, -1 once it is gone */
  bool shut;                 /* this end was closed */
  char *buf; size_t at, n;   /* what has arrived and was not read: n bytes from buf[at] */
  size_t late;               /* bytes after those still on their way (`Faults`), in pieces */
  WMemLate *way; int nway, cway;   /* each with when it arrives, in order */
  int64_t end_at;            /* when the other end's close arrives */
  bool reset;                /* cut by `faults.reset` */
  char *host; int port;      /* a listener's address, or the one connected to */
  uint64_t ord;              /* its name in every order (limen_orders.h) */
  uint64_t other;            /* the other end's, also once that is gone */
  int made;                  /* the step that connected it */
  int came; bool more;       /* the step that sent the first byte unread, and whether others sent after it */
  int *back; int nback, cback;   /* and the connections it has not accepted */
  WFdState st;
} WMemEnd;
bool w_mem_net;
static void w_ord_net(int what, WMemEnd *e);
static int w_ord_step(void);
static void w_ord_writes(const char *b, size_t n);
static WMemEnd **w_mem;
static int w_nmem;
static char **w_mem_names;   /* every name listened on so far: the ones that resolve */
static int w_nmem_names, w_mem_port = 49152;
static bool w_is_mem(int fd) { return fd >= W_MEM_FD; }
static WMemEnd *w_mem_end(int fd) { return w_mem[fd - W_MEM_FD]; }
static int w_mem_new(int kind) {
  int i = 0;
  while (i < w_nmem && w_mem[i]->kind) i++;
  if (i == w_nmem) {
    w_mem = (WMemEnd **)w_realloc(w_mem, sizeof(WMemEnd *) * (size_t)(w_nmem + 1));
    w_mem[w_nmem++] = (WMemEnd *)w_raw(sizeof(WMemEnd));
  }
  memset(w_mem[i], 0, sizeof(WMemEnd));
  w_mem[i]->kind = kind; w_mem[i]->peer = -1;
  w_mem[i]->st.registered = 1;   /* nothing for the poller to watch */
  W_ORD(w_mem[i]->ord = w_ord_new_id());
  return W_MEM_FD + i;
}
/* An address of this machine, however it is written */
static bool w_mem_local(const char *h) {
  return strcmp(h, "localhost") == 0 || strncmp(h, "127.", 4) == 0 || strcmp(h, "[::1]") == 0;
}
static bool w_mem_any(const char *h) { return strcmp(h, "0.0.0.0") == 0 || strcmp(h, "[::]") == 0; }
/* Do two hosts name the same place? `0.0.0.0` is every address of this
   machine, so it is `localhost` too. */
static bool w_mem_same(const char *a, const char *b) {
  bool la = w_mem_local(a) || w_mem_any(a), lb = w_mem_local(b) || w_mem_any(b);
  return la || lb ? la && lb : strcmp(a, b) == 0;
}
static WMemEnd *w_mem_at(const char *host, int port, int *fd) {
  for (int i = 0; i < w_nmem; i++)
    if (w_mem[i]->kind == 2 && !w_mem[i]->shut && w_mem[i]->port == port && w_mem_same(w_mem[i]->host, host)) { *fd = W_MEM_FD + i; return w_mem[i]; }
  return NULL;
}
/* Is there such a host? This machine, any address, and a name once
   something has listened on it. */
static bool w_mem_known(const char *h) {
  struct in_addr a;
  if (h[0] == '[' || w_mem_local(h) || inet_pton(AF_INET, h, &a) == 1) return true;
  for (int i = 0; i < w_nmem_names; i++) if (strcmp(w_mem_names[i], h) == 0) return true;
  return false;
}
/* A listener on host and *port (0: a free one, put in *port), or -1 with errno. */
static int w_mem_listen(const char *host, int *port) {
  int fd;
  W_ORD(w_ord_net(W_ON_LISTEN, NULL));
  if (*port == 0) { while (w_mem_at(host, w_mem_port, &fd)) w_mem_port++; *port = w_mem_port++; }
  if (w_mem_at(host, *port, &fd)) { errno = EADDRINUSE; return -1; }
  if (!w_mem_known(host)) {
    w_mem_names = (char **)w_realloc(w_mem_names, sizeof(char *) * (size_t)(w_nmem_names + 1));
    w_mem_names[w_nmem_names++] = w_strdup(host);
  }
  fd = w_mem_new(2);
  w_mem_end(fd)->host = w_strdup(host); w_mem_end(fd)->port = *port;
  return fd;
}
/* ---------- what `Faults` does to that network ---------- */
#define W_MEM_NEVER INT64_MAX
typedef struct { char *host; int port, kind; int64_t ms; } WNFault;
enum { W_NF_REFUSE, W_NF_SILENT, W_NF_DELAY };
static WNFault *w_nf;
static int w_nnf;
static int64_t w_mem_pieces;   /* the most bytes one read gives, 0 for no limit */
static WNFault *w_nf_find(const char *host, int port, int kind) {
  for (int i = 0; i < w_nnf; i++)
    if (w_nf[i].kind == kind && w_nf[i].port == port && w_mem_same(w_nf[i].host, host)) return &w_nf[i];
  return NULL;
}
/* When what is sent now to e arrives: 0 for at once, never before what was
   sent earlier. */
static int64_t w_mem_when(WMemEnd *e) {
  int64_t last = e->nway ? e->way[e->nway - 1].at : 0, at = 0;
  WNFault *d;
  if (w_nnf && e->host) {
    if (w_nf_find(e->host, e->port, W_NF_SILENT)) return W_MEM_NEVER;
    if ((d = w_nf_find(e->host, e->port, W_NF_DELAY))) at = w_mono_ns() + d->ms * 1000000;
  }
  return at > last ? at : last;
}
/* Take in what has arrived by now, and say when the next piece or the end
   of the connection does (0: nothing is on its way). */
static int64_t w_mem_arrive(WMemEnd *e) {
  if (!e->nway && !e->end_at) return 0;
  int64_t now = w_mono_ns();
  int k = 0;
  while (k < e->nway && e->way[k].at <= now) { e->n += e->way[k].n; e->late -= e->way[k].n; k++; }
  if (k) memmove(e->way, e->way + k, sizeof(WMemLate) * (size_t)(e->nway -= k));
  if (e->nway) return e->way[0].at;
  if (e->end_at && e->end_at <= now) e->end_at = 0;
  return e->end_at;
}
static bool w_mem_ended(WMemEnd *e) { w_mem_arrive(e); return e->n == 0 && (e->shut || (e->peer < 0 && !e->late && !e->end_at)); }
static void w_nf_addr(const char *what, WStr *addr, char *host, size_t hn, int *port, const char *where) {
  if (w_parse_addr(addr, host, hn, port)) return;
  char m[400];
  snprintf(m, sizeof m, "faults.%s: `%.200s` is not HOST:PORT", what, addr->data);
  w_panic_c(m, where);
}
static void w_nf_add(int kind, const char *what, WStr *addr, int64_t ms, const char *where) {
  W_ORD(w_ord_faults());
  char h[256]; int port;
  w_nf_addr(what, addr, h, sizeof h, &port, where);
  WNFault *f = w_nf_find(h, port, kind);
  if (!f) {
    w_nf = (WNFault *)w_realloc(w_nf, sizeof(WNFault) * (size_t)(w_nnf + 1));
    f = &w_nf[w_nnf++];
    f->host = w_strdup(h); f->port = port; f->kind = kind;
  }
  f->ms = ms;
}
W_RT void Cap_faults_refuse(WStr *addr, const char *where) { w_nf_add(W_NF_REFUSE, "refuse", addr, 0, where); }
W_RT void Cap_faults_silent(WStr *addr, const char *where) { w_nf_add(W_NF_SILENT, "silent", addr, 0, where); }
W_RT void Cap_faults_delay(WStr *addr, int64_t ms, const char *where) {
  if (ms < 0 || ms > 1000000000000) w_panic_c("faults.delay: the milliseconds must be between 0 and 1000000000000", where);
  w_nf_add(W_NF_DELAY, "delay", addr, ms, where);
}
W_RT void Cap_faults_pieces(int64_t n, const char *where) {
  W_ORD(w_ord_faults());
  if (n < 1) w_panic_c("faults.pieces: a read gives at least 1 byte", where);
  w_mem_pieces = n;
}
W_RT void Cap_faults_reset(WStr *addr, const char *where) {
  W_ORD(w_ord_faults());
  char h[256]; int port;
  w_nf_addr("reset", addr, h, sizeof h, &port, where);
  for (int i = 0; i < w_nmem; i++) {
    WMemEnd *e = w_mem[i];
    if (e->kind != 1 || e->shut || e->peer < 0 || e->port != port || !w_mem_same(e->host, h)) continue;
    e->reset = true;
    e->n = e->late = 0; e->nway = 0; e->end_at = 0;
    w_fd_event(W_MEM_FD + i, 1, 1);
  }
}
W_RT void Cap_faults_clear(void) {
  W_ORD(w_ord_faults());
  w_vfs_clear();
  for (int i = 0; i < w_nnf; i++) free(w_nf[i].host);
  free(w_nf);
  w_nf = NULL; w_nnf = 0; w_mem_pieces = 0;
  /* what a silence held back arrives now, as it would be sent again */
  int64_t now = w_mono_ns();
  for (int i = 0; i < w_nmem; i++) {
    WMemEnd *e = w_mem[i];
    if (e->kind != 1) continue;
    for (int k = 0; k < e->nway; k++) if (e->way[k].at == W_MEM_NEVER) e->way[k].at = now;
    if (e->end_at == W_MEM_NEVER) e->end_at = now;
    w_fd_event(W_MEM_FD + i, 1, 1);
  }
}
static void w_mem_free(int fd);
/* An end connected to host:port. -1 with err and *kind set; -2 if the task was
   cancelled while the other side kept silent. */
static int w_mem_connect(const char *host, int port, char *err, size_t en, int *kind) {
  int lf;
  W_ORD(w_ord_net(W_ON_FIND, NULL));
  if (w_nnf && w_nf_find(host, port, W_NF_SILENT)) {
    int wait = w_mem_new(1);   /* nothing answers: it waits until the fault is cleared */
    w_mem_end(wait)->host = w_strdup(host); w_mem_end(wait)->port = port;
    int c = 0;
    while (c != -2 && w_nf_find(host, port, W_NF_SILENT)) c = w_wait_fd(wait, 1);
    w_mem_free(wait);
    if (c == -2) return -2;
  }
  if (w_nnf && w_nf_find(host, port, W_NF_REFUSE)) { snprintf(err, en, "%s", strerror(ECONNREFUSED)); *kind = W_IO_REFUSED; return -1; }
  WMemEnd *l = w_mem_at(host, port, &lf);
  if (!l) {
    if (w_mem_known(host)) { snprintf(err, en, "%s", strerror(ECONNREFUSED)); *kind = W_IO_REFUSED; } else snprintf(err, en, "cannot resolve %s", host);
    return -1;
  }
  W_ORD(w_ord_net(W_ON_CONNECT, l));
  int a = w_mem_new(1), b = w_mem_new(1);
  w_mem_end(a)->peer = b; w_mem_end(b)->peer = a;
  w_mem_end(a)->host = w_strdup(host); w_mem_end(b)->host = w_strdup(host);
  w_mem_end(a)->port = w_mem_end(b)->port = port;
  if (l->nback == l->cback) { l->cback = l->cback ? l->cback * 2 : 8; l->back = (int *)w_realloc(l->back, sizeof(int) * (size_t)l->cback); }
  l->back[l->nback++] = b;
  W_ORD(w_mem_end(b)->made = w_ord_step(); w_mem_end(a)->other = w_mem_end(b)->ord; w_mem_end(b)->other = w_mem_end(a)->ord);
  w_fd_event(lf, 1, 0);
  return a;
}
static int w_mem_accept(int fd) {
  WMemEnd *l = w_mem_end(fd);
  W_ORD(w_ord_net(W_ON_READ, l));
  if (l->shut) { errno = EINVAL; return -1; }
  if (l->nback == 0) { errno = EAGAIN; return -1; }
  int c = l->back[0];
  memmove(l->back, l->back + 1, sizeof(int) * (size_t)--l->nback);
  return c;
}
static ssize_t w_mem_read(int fd, char *b, size_t n) {
  WMemEnd *e = w_mem_end(fd);
  W_ORD(w_ord_net(W_ON_READ, e));
  if (e->shut) return 0;
  if (e->reset) { errno = ECONNRESET; return -1; }
  if (e->n == 0) {
    if (w_mem_ended(e)) return 0;
    if (e->n == 0) { errno = EAGAIN; return -1; }
  }
  if (n > e->n) n = e->n;
  if (w_mem_pieces && n > (size_t)w_mem_pieces) n = (size_t)w_mem_pieces;
  bool full = e->n + e->late == W_MEM_CAP;
  memcpy(b, e->buf + e->at, n);
  e->at += n; e->n -= n;
  if (full && e->peer >= 0) w_fd_event(e->peer, 0, 1);
  return (ssize_t)n;
}
static ssize_t w_mem_write(int fd, const char *b, size_t n) {
  WMemEnd *e = w_mem_end(fd);
  W_ORD(w_ord_net(W_ON_WRITE, e); w_ord_writes(b, n));
  if (e->reset) { errno = ECONNRESET; return -1; }
  if (!e->shut && e->peer < 0 && w_mem_arrive(e)) return (ssize_t)n;   /* gone, but it cannot know yet */
  if (e->shut || e->peer < 0) { errno = EPIPE; return -1; }
  if (n == 0) return 0;
  WMemEnd *p = w_mem_end(e->peer);
  w_mem_arrive(p);
  size_t held = p->n + p->late;
  if (held == W_MEM_CAP) { errno = EAGAIN; return -1; }
  if (!p->buf) p->buf = (char *)w_raw(W_MEM_CAP);
  if (p->at + held + n > W_MEM_CAP) { memmove(p->buf, p->buf + p->at, held); p->at = 0; }
  if (n > W_MEM_CAP - held) n = W_MEM_CAP - held;
  memcpy(p->buf + p->at + held, b, n);
  int64_t at = w_mem_when(p);
  if (!at) p->n += n;
  else {
    if (p->nway == p->cway) { p->cway = p->cway ? p->cway * 2 : 8; p->way = (WMemLate *)w_realloc(p->way, sizeof(WMemLate) * (size_t)p->cway); }
    p->way[p->nway++] = (WMemLate){ n, at };
    p->late += n;
  }
  w_fd_event(e->peer, 1, 0);
  return (ssize_t)n;
}
/* close() of an end: the other reads what was sent, then the end of the
   connection. A listener's connections nobody accepted end too. */
static void w_mem_shut(int fd) {
  WMemEnd *e = w_mem_end(fd);
  if (e->shut) return;
  W_ORD(w_ord_net(W_ON_SHUT, e));
  e->shut = true;
  if (e->peer >= 0) {
    int p = e->peer;
    e->peer = -1; w_mem_end(p)->peer = -1;
    w_mem_end(p)->end_at = w_mem_when(w_mem_end(p));
    w_fd_event(p, 1, 1);
  }
  while (e->nback > 0) w_sock_release_fd(e->back[--e->nback]);
}
static void w_mem_free(int fd) {
  w_mem_shut(fd);
  WMemEnd *e = w_mem_end(fd);
  free(e->buf); free(e->host); free(e->back); free(e->way);
  memset(e, 0, sizeof *e);
}

/* No connections and no names, as when the test began. */
static void w_mem_reset(void) {
  for (int i = 0; i < w_nmem; i++) { free(w_mem[i]->buf); free(w_mem[i]->host); free(w_mem[i]->back); free(w_mem[i]->way); free(w_mem[i]); }
  for (int i = 0; i < w_nmem_names; i++) free(w_mem_names[i]);
  for (int i = 0; i < w_nnf; i++) free(w_nf[i].host);
  free(w_mem); free(w_mem_names); free(w_nf);
  w_mem = NULL; w_mem_names = NULL; w_nf = NULL;
  w_nmem = w_nmem_names = w_nnf = 0;
  w_mem_port = 49152; w_mem_pieces = 0;
}

/* ---------- answers sent in batches (with LIMEN_URING=1) ----------
   A short write to a plain connection is copied into the worker's io_uring
   and sent with the others' when the worker has run what was ready, before it
   looks for more: one system call for all of them. The writer goes on at once,
   so a failure shows at its next read or write. Without io_uring (an older
   Linux, or a container that refuses it) nothing is queued. */
#ifdef W_UR
#include <linux/sock_diag.h>
#define W_UR_N 256
#define W_UR_BYTES 2048
#define W_UR_COST 8192      /* the most of a socket's buffer that such a write takes, with what the system keeps beside it */
typedef struct {
  int fd, lock; unsigned n, age;     /* the lock: the worker's, the monitor's, and of who closes a socket */
  unsigned *sq_tail, *sq_mask, *sq_array, *cq_head, *cq_tail, *cq_mask;
  struct io_uring_sqe *sqes; struct io_uring_cqe *cqes;
  struct { int fd; unsigned len; } q[W_UR_N];
  char buf[W_UR_N][W_UR_BYTES];
} WUring;
static WUring *w_urings[W_MAX_WORKERS];
static int w_uring_on;
static WUring *w_uring_make(void) {
  struct io_uring_params p;
  memset(&p, 0, sizeof p);
  p.flags = IORING_SETUP_R_DISABLED;
  int fd = (int)syscall(__NR_io_uring_setup, W_UR_N, &p);
  if (fd < 0) return NULL;
  if (!(p.features & IORING_FEAT_SINGLE_MMAP)) { close(fd); return NULL; }
  fcntl(fd, F_SETFD, FD_CLOEXEC);
  /* it can send on a socket the program has, and nothing else: a ring could
     otherwise open sockets and files behind the sandbox */
  struct io_uring_restriction only;
  memset(&only, 0, sizeof only);
  only.opcode = IORING_RESTRICTION_SQE_OP; only.sqe_op = IORING_OP_SEND;
  if (syscall(__NR_io_uring_register, fd, IORING_REGISTER_RESTRICTIONS, &only, 1) < 0
      || syscall(__NR_io_uring_register, fd, IORING_REGISTER_ENABLE_RINGS, NULL, 0) < 0) { close(fd); return NULL; }
  size_t sq = p.sq_off.array + p.sq_entries * sizeof(unsigned), cq = p.cq_off.cqes + p.cq_entries * sizeof(struct io_uring_cqe);
  char *m = (char *)mmap(NULL, sq > cq ? sq : cq, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, fd, IORING_OFF_SQ_RING);
  void *s = mmap(NULL, p.sq_entries * sizeof(struct io_uring_sqe), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, fd, IORING_OFF_SQES);
  if (m == (char *)MAP_FAILED || s == MAP_FAILED) { close(fd); return NULL; }
  WUring *r = (WUring *)w_raw(sizeof *r);
  r->fd = fd; r->n = r->age = 0; r->lock = 0;
  r->sq_tail = (unsigned *)(m + p.sq_off.tail); r->sq_mask = (unsigned *)(m + p.sq_off.ring_mask); r->sq_array = (unsigned *)(m + p.sq_off.array);
  r->cq_head = (unsigned *)(m + p.cq_off.head); r->cq_tail = (unsigned *)(m + p.cq_off.tail); r->cq_mask = (unsigned *)(m + p.cq_off.ring_mask);
  r->cqes = (struct io_uring_cqe *)(m + p.cq_off.cqes); r->sqes = (struct io_uring_sqe *)s;
  return r;
}
static void w_uring_init(void) {
  const char *e = getenv("LIMEN_URING");
  if (!e || *e != '1' || w_virtual) return;
  long n = w_pool_size();
  for (long i = 0; i < n; i++) if (!(w_urings[i] = w_uring_make())) break;
  w_uring_on = w_urings[0] != NULL;
}
/* What the ring did not send, to a client that does not read: left with the
   socket, for the connection's own task, which is told to look (w_uring_finish) */
static void w_uring_rest(int fd, const char *b, size_t n) {
  WFdState *st = w_fd_known(fd);
  w_fd_lock(st);
  st->rest = (char *)w_realloc(st->rest, (size_t)st->rest_n + n);
  memcpy(st->rest + st->rest_n, b, n);
  __atomic_store_n(&st->rest_n, st->rest_n + (int64_t)n, __ATOMIC_RELEASE);
  w_fd_unlock(st);
  w_fd_event(fd, 1, 0);
}
static bool w_uring_left(int fd) {
  if (!w_uring_on || fd < 0 || w_is_mem(fd)) return false;
  WFdState *st = w_fd_known(fd);
  return st && __atomic_load_n(&st->rest_n, __ATOMIC_ACQUIRE) > 0;
}
/* Send that, waiting for room: -2 if the task was cancelled. */
static int w_uring_finish(int fd) {
  if (!w_uring_left(fd)) return 0;
  WFdState *st = w_fd_known(fd);
  w_fd_lock(st);
  char *b = st->rest; int64_t n = st->rest_n, at = 0;
  st->rest = NULL; __atomic_store_n(&st->rest_n, 0, __ATOMIC_RELEASE);
  w_fd_unlock(st);
  int r = 0;
  while (at < n) {
    ssize_t k = send(fd, b + at, (size_t)(n - at), MSG_NOSIGNAL | MSG_DONTWAIT);
    if (k >= 0) { at += k; continue; }
    if (errno == EINTR) continue;
    if ((errno != EAGAIN && errno != EWOULDBLOCK) || (r = w_wait_fd(fd, 1)) < 0) break;   /* the next read or write says what failed */
  }
  free(b);
  return r == -2 ? -2 : 0;
}
static void w_uring_send(WUring *r) {
  if (!r->n) return;
  unsigned n = r->n, left = n, got = 0;
  int sent[W_UR_N];
  for (unsigned i = 0; i < n; i++) sent[i] = -EAGAIN;
  unsigned tail = *r->sq_tail;
  for (unsigned i = 0; i < n; i++) {
    struct io_uring_sqe *e = &r->sqes[i];
    memset(e, 0, sizeof *e);
    e->opcode = IORING_OP_SEND; e->fd = r->q[i].fd; e->addr = (uint64_t)(uintptr_t)r->buf[i]; e->len = r->q[i].len;
    e->msg_flags = MSG_NOSIGNAL | MSG_DONTWAIT; e->user_data = i;
    r->sq_array[(tail + i) & *r->sq_mask] = i;
  }
  __atomic_store_n(r->sq_tail, tail + n, __ATOMIC_RELEASE);
  while (got < n) {
    long k = syscall(__NR_io_uring_enter, r->fd, left, n - got, IORING_ENTER_GETEVENTS, NULL, (size_t)0);
    if (k < 0 && errno != EINTR && errno != EAGAIN && errno != EBUSY) w_fatal_c("io_uring stopped working", strerror(errno));
    if (k > 0) left -= (unsigned)k;
    unsigned h = *r->cq_head, t = __atomic_load_n(r->cq_tail, __ATOMIC_ACQUIRE);
    for (; h != t; h++, got++) { struct io_uring_cqe *e = &r->cqes[h & *r->cq_mask]; sent[e->user_data] = e->res; }
    __atomic_store_n(r->cq_head, h, __ATOMIC_RELEASE);
  }
  for (unsigned i = 0; i < n; i++) {
    int fd = r->q[i].fd;
    if (sent[i] == -EAGAIN || sent[i] == -EINTR) sent[i] = 0;
    /* before `queued` is cleared: until then nobody closes fd */
    if (sent[i] >= 0 && (unsigned)sent[i] < r->q[i].len) w_uring_rest(fd, r->buf[i] + sent[i], r->q[i].len - (unsigned)sent[i]);
    __atomic_store_n(&w_fd_known(fd)->queued, 0, __ATOMIC_RELEASE);
  }
  r->age = 0;
  __atomic_store_n(&r->n, 0, __ATOMIC_RELAXED);
}
static void w_uring_flush(WWorker *w) {
  WUring *r = w_urings[w->id];
  if (!r || !__atomic_load_n(&r->n, __ATOMIC_RELAXED)) return;
  while (__atomic_exchange_n(&r->lock, 1, __ATOMIC_ACQUIRE)) sched_yield();
  w_uring_send(r);
  __atomic_store_n(&r->lock, 0, __ATOMIC_RELEASE);
}
/* A worker whose ring is never empty sends what it has now and then too. */
static void w_uring_tick(WWorker *w) {
  WUring *r = w_urings[w->id];
  if (r && __atomic_load_n(&r->n, __ATOMIC_RELAXED) && (++r->age >= 4 || w->task_ns > W_SHARE_NS)) w_uring_flush(w);
}
/* Before anything else is done with fd: what is queued for it is sent. */
static void w_uring_settle(int fd) {
  if (!w_uring_on || fd < 0 || w_is_mem(fd)) return;
  WFdState *st = w_fd_known(fd);
  int k = st ? __atomic_load_n(&st->queued, __ATOMIC_ACQUIRE) : 0;
  if (k) w_uring_flush(W_LD(&w_workers[k - 1]));   /* whoever sends it now is done when this returns */
  while (st && __atomic_load_n(&st->queued, __ATOMIC_ACQUIRE)) sched_yield();
}
static int w_uring_queue(int fd, const char *b, int64_t n) {
  if (!w_uring_on) return 0;
  if (n <= 0 || n > W_UR_BYTES || fd >= W_MAX_FD || w_is_mem(fd)) return 0;
  WWorker *w = w_self();
  WFdState *st = w_fd_known(fd);
  if (!w || !st || !st->registered) return 0;
  WUring *r = w_urings[w->id];
  if (!r) return 0;
  /* only where the socket has room for all of it: asked of the system when
     what it had last time is used up, not for each answer */
  if (st->room < W_UR_COST) {
    uint32_t m[SK_MEMINFO_VARS];
    socklen_t sz = sizeof m;
    memset(m, 0, sizeof m);
    if (getsockopt(fd, SOL_SOCKET, SO_MEMINFO, m, &sz) < 0) return 0;
    int64_t left = (int64_t)m[SK_MEMINFO_SNDBUF] - (int64_t)m[SK_MEMINFO_WMEM_QUEUED];
    st->room = left < 0 ? 0 : left > 1 << 20 ? 1 << 20 : (int32_t)left;
    if (st->room < W_UR_COST) return 0;
  }
  st->room -= W_UR_COST;
  w_mon_start();
  while (__atomic_exchange_n(&r->lock, 1, __ATOMIC_ACQUIRE)) sched_yield();
  if (r->n == W_UR_N) w_uring_send(r);
  memcpy(r->buf[r->n], b, (size_t)n);
  r->q[r->n].fd = fd; r->q[r->n].len = (unsigned)n;
  __atomic_store_n(&st->queued, (int16_t)(w->id + 1), __ATOMIC_RELEASE);
  __atomic_store_n(&r->n, r->n + 1, __ATOMIC_RELAXED);
  __atomic_store_n(&r->lock, 0, __ATOMIC_RELEASE);
  return 1;
}
#elif !defined(LIMEN_ONE)
static void w_uring_flush(WWorker *w) { (void)w; }
static void w_uring_tick(WWorker *w) { (void)w; }
static void w_uring_settle(int fd) { (void)fd; }
static bool w_uring_left(int fd) { (void)fd; return false; }
static int w_uring_finish(int fd) { (void)fd; return 0; }
static int w_uring_queue(int fd, const char *b, int64_t n) { (void)fd; (void)b; (void)n; return 0; }
#endif
static WFdState *w_fd_state(int fd) { return w_is_mem(fd) ? &w_mem_end(fd)->st : w_fd_known(fd); }

/* Take the tasks waiting on fd that can go on: the reader in *wr and the
   writer in *ww, for the caller to wake. ended: the other side has closed,
   or the socket failed, and there may be no other event to say so (see
   w_conn_drained). */
static void w_fd_claim(int fd, int readable, int writable, int ended, WFiber **wr, WFiber **ww) {
  *wr = *ww = NULL;
  WFdState *st = fd < 0 ? NULL : w_fd_state(fd);
  if (!st) return;
  w_fd_lock(st);
  if (ended) __atomic_store_n(&st->ended, 1, __ATOMIC_RELEASE);
  /* a waiter whose token was claimed by its cancellation or its time does not
     read: what came is for who waits next, as the poller tells of it once */
  if (readable) { if (st->r && w_tok_claim(st->rt, 0)) *wr = st->r; else st->rready = 1; st->r = NULL; st->rt = NULL; }
  if (writable) { if (st->w && w_tok_claim(st->wt, 0)) *ww = st->w; else st->wready = 1; st->w = NULL; st->wt = NULL; }
  w_fd_unlock(st);
}
W_RT void w_fd_event(int fd, int readable, int writable) {
  WFiber *wr, *ww;
  w_fd_claim(fd, readable, writable, 0, &wr, &ww);
  if (wr) w_wake(wr);
  if (ww) w_wake(ww);
}

static bool w_poll_make(WWorker *w) {
#ifdef W_KQUEUE
#define W_KICK_ID ((uintptr_t)1)   /* w_poll_kick's event: a number of its own, as filters do not share them */
  int pfd = kqueue();
  struct kevent ev;
  EV_SET(&ev, W_KICK_ID, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, NULL);
  if (pfd >= 0 && kevent(pfd, &ev, 1, NULL, 0, NULL) < 0) { close(pfd); pfd = -1; }
#else
  int pfd = epoll_create1(EPOLL_CLOEXEC);
  w->kick_fd = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
  struct epoll_event ev;
  memset(&ev, 0, sizeof ev);
  ev.events = EPOLLIN | EPOLLET;
  ev.data.fd = w->kick_fd;
  if (pfd < 0 || w->kick_fd < 0 || epoll_ctl(pfd, EPOLL_CTL_ADD, w->kick_fd, &ev) < 0) {
    if (pfd >= 0) close(pfd);
    if (w->kick_fd >= 0) close(w->kick_fd);
    pfd = -1;
  }
#endif
  w->poll_fd = pfd;
  return pfd >= 0;
}
/* A worker whose thread did not start. */
static void w_worker_drop(WWorker *w) {
  close(w->poll_fd);
#ifndef W_KQUEUE
  close(w->kick_fd);
#endif
  pthread_mutex_destroy(&w->tm.mu);
  free(w);
}
static void w_poll_kick(WWorker *w) {
#ifdef W_KQUEUE
  struct kevent ev;
  EV_SET(&ev, W_KICK_ID, EVFILT_USER, 0, NOTE_TRIGGER, 0, NULL);
  kevent(w->poll_fd, &ev, 1, NULL, 0, NULL);
#else
  uint64_t one = 1;   /* edge-triggered: each write is an event, and nobody has to read it */
  ssize_t k = write(w->kick_fd, &one, sizeof one);
  (void)k;
#endif
}
#define W_POLL_BATCH 64
#ifdef W_KQUEUE
typedef struct kevent WPollEvent;
#else
typedef struct epoll_event WPollEvent;
#endif
/* Wait for events at most `ns`, for as long as it takes if that is negative. */
static int w_poll_wait(WWorker *w, WPollEvent *evs, int64_t ns) {
  struct timespec ts = { (time_t)(ns / 1000000000), (long)(ns % 1000000000) };
#ifdef W_KQUEUE
  return kevent(w->poll_fd, NULL, 0, evs, W_POLL_BATCH, ns < 0 ? NULL : &ts);
#else
  if (ns <= 0) return epoll_wait(w->poll_fd, evs, W_POLL_BATCH, ns < 0 ? -1 : 0);
#if defined(SYS_epoll_pwait2) && !defined(W_TSAN)
  static int refused;   /* Linux before 5.11, or a sandbox that does not know the call */
  if (!__atomic_load_n(&refused, __ATOMIC_RELAXED)) {
    int n = (int)syscall(SYS_epoll_pwait2, w->poll_fd, evs, W_POLL_BATCH, &ts, NULL, (size_t)0);
    if (n >= 0 || (errno != ENOSYS && errno != EPERM)) return n;
    __atomic_store_n(&refused, 1, __ATOMIC_RELAXED);
  }
#endif
  (void)ts;
  int64_t ms = (ns + 999999) / 1000000;
  return epoll_wait(w->poll_fd, evs, W_POLL_BATCH, ms > 1000000000 ? 1000000000 : (int)ms);
#endif
}
/* Put the tasks that n events wake on w's ring, behind those already there
   (its own thread calls this), or without w in the global queue. */
static void w_poll_take(WPollEvent *evs, int n, WWorker *w) {
  for (int i = 0; i < n; i++) {
    WFiber *t[2];
#ifdef W_KQUEUE
    if (evs[i].filter == EVFILT_USER) continue;
    int bad = (evs[i].flags & (EV_EOF | EV_ERROR)) != 0;
    w_fd_claim((int)evs[i].ident, evs[i].filter == EVFILT_READ || bad, evs[i].filter == EVFILT_WRITE || bad, bad, &t[0], &t[1]);
#else
    uint32_t e = evs[i].events;   /* the kick's descriptor has no state, and nobody waits on it */
    w_fd_claim(evs[i].data.fd, (e & (EPOLLIN | EPOLLRDHUP | EPOLLHUP | EPOLLERR)) != 0, (e & (EPOLLOUT | EPOLLHUP | EPOLLERR)) != 0,
               (e & (EPOLLRDHUP | EPOLLHUP | EPOLLERR)) != 0, &t[0], &t[1]);
#endif
    for (int j = 0; j < 2; j++) {
      if (!t[j] || !w_wake_claim(t[j])) continue;
      if (w) { t[j]->next = NULL; w_rq_put(w, t[j]); } else w_ready(t[j]);
    }
  }
}
/* The monitor, for a worker that has no time: whether there may be more. */
static int w_poll_for(WWorker *w) {
  WPollEvent evs[W_POLL_BATCH];
  int n = w_poll_wait(w, evs, 0);
  w_poll_take(evs, n, NULL);
  /* among them may have been the kick of one that has gone to sleep since */
  if (n > 0 && __atomic_load_n(&w->state, __ATOMIC_SEQ_CST) == W_TOLD) w_poll_kick(w);
  return n == W_POLL_BATCH;
}
/* The fibers this worker ran since it last looked took so long on average. */
static void w_note_time(WWorker *w, int64_t now) {
  uint32_t ran = w->ran - w->looked_ran;
  if (ran) w->task_ns += ((now - w->looked_at) / ran - w->task_ns) / 4;
  w->looked_at = now; w->looked_ran = w->ran;
}
/* The worker's timers that are due and the tasks whose sockets are ready go
   on its ring; the ring's next. No more than the ring has room for: what
   overflows goes to the global queue, which has to wait for as long as the
   ring is refilled. */
W_RT WFiber *w_poll_net(WWorker *w) {
  int timers = __atomic_load_n(&w->tm.next, __ATOMIC_RELAXED) != W_NEVER, fds = __atomic_load_n(&w->fds, __ATOMIC_RELAXED) > 0;
  if ((!timers && !fds) || w_rq_len(w) > W_RQ - 2 * W_POLL_BATCH) return NULL;
  if (!w_virtual) {
    int64_t now = w_mono_ns();
    w_note_time(w, now);
    if (timers) w_tm_ring(&w->tm, now, w);
  }
  if (fds) {
    WPollEvent evs[W_POLL_BATCH];
    w_poll_take(evs, w_poll_wait(w, evs, 0), w);
  }
  WFiber *f = w_take(w);
  if (f && w_worth_sharing(w)) w_wake_one();
  return f;
}
/* Nothing to run: sleep in the poller. Returns a fiber that is ready then,
   if one is; *counted: this worker was told to look for work, or found that
   it should. looked: it just did, while others may have relied on that. */
static WFiber *w_sleep(WWorker *w, int is_main, int looked, int *counted) {
  /* write out what was printed before going idle, so output is not held
     while the program waits */
  fflush(stdout);
  w_uring_flush(w);
  w->slept++;
  __atomic_store_n(&w_last_asleep, w->id, __ATOMIC_RELAXED);
  __atomic_store_n(&w->state, W_ASLEEP, __ATOMIC_SEQ_CST);
  int64_t idle = __atomic_add_fetch(&w_nidle, 1, __ATOMIC_SEQ_CST);
  __atomic_thread_fence(__ATOMIC_SEQ_CST);   /* see w_wake_one */
  if (__atomic_load_n(&w_missed, __ATOMIC_SEQ_CST) && __atomic_exchange_n(&w_missed, 0, __ATOMIC_SEQ_CST)) looked = 1;
  /* What others are looking for already is left to them: each wakes a
     worker if it finds more than it takes, and looks at the queues here,
     after this one, if it finds nothing. */
  int left = looked && w_any_work();
  int stay = (left && __atomic_load_n(&w_nspinning, __ATOMIC_SEQ_CST) == 0) || (is_main && __atomic_load_n(&w_main_done, __ATOMIC_SEQ_CST));
  WPollEvent evs[W_POLL_BATCH];
  int n = 0;
  if (!stay) {
    int64_t next = __atomic_load_n(&w->tm.next, __ATOMIC_RELAXED), wait = -1;
    int dead = 0;
    if (next != W_NEVER) { wait = next - w_mono_ns(); if (wait < 0) wait = 0; }
    /* Every worker idle, nothing runnable, nothing waiting on I/O or a
       timer: no task can ever wake another. Confirm after a short wait,
       then report the deadlock instead of hanging. */
    else if (!left && idle == __atomic_load_n(&w_nworkers, __ATOMIC_ACQUIRE) && !w_io_waiting() && !w_any_work()) {
      if (!w_tm_pending()) { dead = 1; wait = 100000000; }
      else if (w_virtual) {
        /* virtual time: every task is blocked and none on I/O, so the clock
           jumps to the next timer */
        __atomic_store_n(&w->state, W_AWAKE, __ATOMIC_SEQ_CST);
        __atomic_fetch_sub(&w_nidle, 1, __ATOMIC_SEQ_CST);
        w_tm_advance();
        return NULL;
      }
    }
    int trim = wait < 0 && (w->npool > W_POOL_KEEP || w_pool_spare());
    n = w_poll_wait(w, evs, trim ? W_POOL_NS : wait);
    if (trim && n == 0) w_pool_trim(w);
    if (dead && n == 0 && !w_any_work()
        && __atomic_load_n(&w_nidle, __ATOMIC_SEQ_CST) == __atomic_load_n(&w_nworkers, __ATOMIC_ACQUIRE)
        && !w_io_waiting() && !w_tm_pending() && !__atomic_load_n(&w_main_done, __ATOMIC_ACQUIRE))
      w_fatal_c("all tasks are blocked (deadlock)", "every task is waiting");
  }
  int was = __atomic_exchange_n(&w->state, W_AWAKE, __ATOMIC_SEQ_CST);
  __atomic_fetch_sub(&w_nidle, 1, __ATOMIC_SEQ_CST);
  if (was == W_TOLD) { __atomic_fetch_sub(&w_waking, 1, __ATOMIC_RELAXED); *counted = 1; }
  else if (stay) { __atomic_fetch_add(&w_nspinning, 1, __ATOMIC_SEQ_CST); *counted = 1; }
  if (__atomic_load_n(&w_mon_asleep, __ATOMIC_SEQ_CST)) w_mon_wake();
  if (w_virtual) { w_poll_take(evs, n, w); return w_take(w); }
  int64_t now = w_mono_ns();
  w->looked_at = now; w->looked_ran = w->ran;
  if (__atomic_load_n(&w->tm.next, __ATOMIC_RELAXED) <= now) w_tm_ring(&w->tm, now, w);
  w_poll_take(evs, n, w);
  WFiber *f = w_take(w);
  if (f && w_worth_sharing(w)) w_wake_one();
  return f;
}

/* The deadline of the waits on a descriptor in one direction. Setting a
   timer and taking it back for every read would cost more than the read, so
   the one set stays as it is while the deadlines move on, and when it rings
   it is set again for the one that holds by then. */
typedef struct WFdTimer {
  WTimer t;
  int fd, dir;
  int64_t at;      /* the deadline of the wait under way, 0 for none */
  int64_t armed;   /* when the timer rings, 0 when it is not set */
} WFdTimer;
static void w_fd_ring(void *p) {   /* with the lock of the timers it is in */
  WFdTimer *x = (WFdTimer *)p;
  WFdState *st = w_fd_known(x->fd);
  WFiber *f = NULL;
  w_fd_lock(st);
  WFiber *who = x->dir ? st->w : st->r;
  x->armed = 0;
  if (who && x->at) {
    if (x->at > w_mono_ns()) x->armed = x->at;
    else if (w_tok_claim(x->dir ? st->wt : st->rt, 1)) f = who;
  }
  w_fd_unlock(st);
  if (x->armed) { x->t.at = x->armed; w_tm_insert(x->t.in, &x->t); }
  if (f) w_wake(f);
}
/* Give a new connection to the workers in turn, before anything waits on it. */
static void w_fd_deal(int fd) {
  static uint32_t turn;
  if (fd >= W_MAX_FD) return;
  w_pool_all();
  WFdState *st = w_fd_make(fd);
  w_fd_lock(st);   /* whoever closed the number's last socket wrote to it too */
  st->home = (int16_t)(1 + __atomic_fetch_add(&turn, 1, __ATOMIC_RELAXED) % (uint32_t)W_LD(&w_nworkers));
  w_fd_unlock(st);
}

/* Park until fd may be ready in that direction. Returns -1 if another task
   is already waiting on it in that direction (or fd is out of range), -2
   if the task was cancelled (the caller cleans up, then calls
   w_cancel_unwind()), and -3 if the poller cannot watch fd. */
W_RT int w_wait_fd(int fd, int write) { return w_wait_fd_until(fd, write, 0); }
/* w_wait_fd with a deadline `at` (monotonic ns, 0 for none): -4 when it
   passes first. A timer claims the wait as the poller would; the timed-out
   task then takes itself off the descriptor, as a cancelled one does. */
W_RT int w_wait_fd_until(int fd, int write, int64_t at) {
  if (fd < 0 || (fd >= W_MAX_FD && !w_is_mem(fd))) return -1;
  int outside = w_is_mem(fd) ? 0 : 1;   /* a test's own network: only its tasks can wake this one */
  bool arrives = false;
  if (!outside && !write) {   /* or data that `Faults` made late */
    int64_t next = w_mem_arrive(w_mem_end(fd));
    if (w_mem_end(fd)->n) return 0;
    if (next && next != W_MEM_NEVER && (!at || next < at)) { at = next; arrives = true; }
  }
  w_mon_start();
  WFdState *st = outside ? w_fd_make(fd) : w_fd_state(fd);
  w_fd_lock(st);
  if (!st->registered) {
    int bad;
    if (!st->home) st->home = (int16_t)(w_self()->id + 1);
    int poll_fd = w_workers[st->home - 1]->poll_fd;
#ifdef W_KQUEUE
    /* one change per call, so a descriptor that cannot be written (stdin)
       still gets its read filter */
    struct kevent ev;
    EV_SET(&ev, (uintptr_t)fd, EVFILT_READ, EV_ADD | EV_CLEAR, 0, 0, NULL);
    bad = kevent(poll_fd, &ev, 1, NULL, 0, NULL) < 0;
    EV_SET(&ev, (uintptr_t)fd, EVFILT_WRITE, EV_ADD | EV_CLEAR, 0, 0, NULL);
    kevent(poll_fd, &ev, 1, NULL, 0, NULL);
#else
    struct epoll_event ev;
    ev.events = EPOLLIN | EPOLLOUT | EPOLLRDHUP | EPOLLET;
    ev.data.fd = fd;
    bad = epoll_ctl(poll_fd, EPOLL_CTL_ADD, fd, &ev) < 0;
#endif
    if (bad) { w_fd_unlock(st); return -3; }   /* the poller cannot watch it */
    st->registered = 1;
    __atomic_fetch_add(&w_workers[st->home - 1]->fds, 1, __ATOMIC_SEQ_CST);
  }
  uint8_t *ready = write ? &st->wready : &st->rready;
  WFiber **slot = write ? &st->w : &st->r;
  WSel **tslot = write ? &st->wt : &st->rt;
  if (*ready) { *ready = 0; w_fd_unlock(st); return 0; }
  if (*slot) { w_fd_unlock(st); return -1; }
  if (at && w_mono_ns() >= at) { W_ORD(if (!outside) w_ord_net(write ? W_ON_LEFT_FULL : W_ON_LEFT, w_mem_end(fd))); w_fd_unlock(st); return arrives ? 0 : -4; }
  WSel tok;
  WTimer t;
  if (!w_wait_begin(&tok)) { W_ORD(if (!outside) w_ord_net(write ? W_ON_LEFT_FULL : W_ON_LEFT, w_mem_end(fd))); w_fd_unlock(st); return -2; }
  int64_t *waits = outside ? &w_workers[st->home - 1]->fd_waits : NULL;
  if (waits) __atomic_fetch_add(waits, 1, __ATOMIC_ACQ_REL);
  *slot = w_current(); *tslot = &tok;
  int lasting = at && outside && !w_virtual, arm = 0;
  WFdTimer *x = st->tm[write];
  if (lasting && !x) {
    x = st->tm[write] = (WFdTimer *)w_raw(sizeof *x);
    memset(x, 0, sizeof *x);
    x->fd = fd; x->dir = write;
    x->t.pos = -1; x->t.quiet = true; x->t.fire = w_fd_ring; x->t.arg = x;
  }
  if (x) { x->at = lasting ? at : 0; arm = lasting && (!x->armed || at < x->armed); }
  w_fd_unlock(st);
  if (arm) {
    w_tm_remove(&x->t);
    x->armed = at; x->t.at = at;
    w_tm_add(&x->t);
  } else if (at && !lasting) {
    memset(&t, 0, sizeof t);
    t.at = at; t.pos = -1; t.f = w_current(); t.sel = &tok; t.idx = 1;
    w_tm_add(&t);
  }
  w_park_now(write ? W_FOR_WRITE : W_FOR_READ);
  if (waits) __atomic_fetch_sub(waits, 1, __ATOMIC_ACQ_REL);
  w_wait_end();
  if (at && !lasting) w_tm_remove(&t);
  int fired = w_tok_fired(&tok);
  if (fired == W_CANCEL || fired == 1) {
    w_fd_lock(st);
    if (*tslot == &tok) { *slot = NULL; *tslot = NULL; }
    w_fd_unlock(st);
    W_ORD(if (!outside) w_ord_net(write ? W_ON_LEFT_FULL : W_ON_LEFT, w_mem_end(fd)));
    return fired != 1 ? -2 : arrives ? 0 : -4;
  }
  return 0;
}

/* Wake whoever waits on fd (used when a socket is closed under them). */
W_RT void w_fd_wake_all(int fd) { w_fd_event(fd, 1, 1); }

/* Forget fd's waiter state and close it, so a new socket that reuses the
   number starts clean. */
W_RT void w_sock_release_fd(int fd) {
  if (w_is_mem(fd)) { w_mem_free(fd); return; }
  w_uring_settle(fd);
  WFdState *st = w_fd_known(fd);
  if (st) {
    w_fd_lock(st);
    if (st->registered) __atomic_fetch_sub(&w_workers[st->home - 1]->fds, 1, __ATOMIC_SEQ_CST);
    st->home = 0;
    st->r = st->w = NULL; st->rt = st->wt = NULL;
    st->rready = st->wready = st->registered = 0;
    free(st->rest); st->rest = NULL; st->rest_n = 0; st->room = 0;
    __atomic_store_n(&st->ended, 0, __ATOMIC_RELEASE);   /* w_conn_drained reads it without the lock */
    w_fd_unlock(st);
  }
  if (fd >= 0) close(fd);
}

#endif /* !LIMEN_ONE */
#if W_HAS_CONNS   /* and in a WebAssembly library, whose connections are JavaScript's */
/* Socket operations are bracketed by enter/leave. close() shuts the socket
   down at once (waking blocked tasks, which then see `closing`), but the
   descriptor is only released when no operation is in progress, so its
   number cannot be reused while a task still holds it. */
W_RT int w_sock_enter(WCap *c) {
  __atomic_fetch_add(&c->inflight, 1, __ATOMIC_SEQ_CST);
  if (__atomic_load_n(&c->closing, __ATOMIC_SEQ_CST)) { __atomic_fetch_sub(&c->inflight, 1, __ATOMIC_SEQ_CST); return -1; }
  return __atomic_load_n(&c->fd, __ATOMIC_SEQ_CST);
}
W_RT void w_sock_really_close(WCap *c) {
  int fd = __atomic_exchange_n(&c->fd, -1, __ATOMIC_SEQ_CST);
  if (fd >= 0) w_sock_release_fd(fd);
}
W_RT void w_sock_leave(WCap *c) {
  if (__atomic_sub_fetch(&c->inflight, 1, __ATOMIC_SEQ_CST) == 0 && __atomic_load_n(&c->closing, __ATOMIC_SEQ_CST))
    w_sock_really_close(c);
}
W_RT int w_sock_closing(WCap *c) { return __atomic_load_n(&c->closing, __ATOMIC_SEQ_CST); }
#ifndef LIMEN_ONE
/* What a batch left of c's answers, sent by its reader or by who closes it.
   A writer that is there does it itself: two at once would mix their data. */
static int w_uring_rest_of(WCap *c, int fd) {
  int held = 0;
  if (!w_uring_left(fd) || !w_sock_claim(&c->writing, &held)) return 0;
  int r = w_uring_finish(fd);
  w_sock_unclaim(&c->writing, held);
  return r;
}
/* What is still to be sent on c goes before it is closed, where a task can wait for it. */
static void w_uring_last(WCap *c) {
  WWorker *w = w_self();
  WFiber *f = w ? w->current : NULL;
  if (c->kind != CAP_CONN || c->pipe || !f || f->in_cb || f->in_update) return;
  int fd = w_sock_enter(c);
  if (fd < 0) return;
  w_uring_settle(fd);
  w_uring_rest_of(c, fd);
  w_sock_leave(c);
}
#endif
W_RT void Cap_sock_close(WCap *c) {
  if (!__atomic_load_n(&c->closing, __ATOMIC_SEQ_CST)) w_uring_last(c);
  w_sock_close_now(c);
}
static void w_sock_close_now(WCap *c) {
  if (__atomic_exchange_n(&c->closing, 1, __ATOMIC_SEQ_CST)) return;
  int fd = __atomic_load_n(&c->fd, __ATOMIC_SEQ_CST);
  if (fd >= 0) {
#ifdef LIMEN_ONE
    w_fd_wake_all(fd);
#else
    if (c->tls && c->kind == CAP_CONN) w_tls_close_notify(c);
    if (w_is_mem(fd)) { w_mem_shut(fd); w_fd_wake_all(fd); }
    else { w_uring_settle(fd); shutdown(fd, SHUT_RDWR); }
    if (!w_is_mem(fd)) w_fd_wake_all(fd);
#endif
  }
  if (__atomic_load_n(&c->inflight, __ATOMIC_SEQ_CST) == 0) w_sock_really_close(c);
}
#endif
#ifndef LIMEN_ONE

W_RT void w_nonblock(int fd) {
  fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
  fcntl(fd, F_SETFD, FD_CLOEXEC);
#ifdef SO_NOSIGPIPE
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
}

W_RT int w_resolve(const char *h, struct in_addr *out) {
  if (strcmp(h, "localhost") == 0) { out->s_addr = htonl(INADDR_LOOPBACK); return 1; }
  if (inet_pton(AF_INET, h, out) == 1) return 1;
  struct addrinfo hints, *res = NULL;
  memset(&hints, 0, sizeof hints);
  hints.ai_family = AF_INET; hints.ai_socktype = SOCK_STREAM;
  if (getaddrinfo(h, NULL, &hints, &res) != 0 || !res) return 0;
  *out = ((struct sockaddr_in *)res->ai_addr)->sin_addr;
  freeaddrinfo(res);
  return 1;
}
W_RT void *w_dns_thread(void *p) {
  WDns *d = (WDns *)p;
  struct addrinfo hints; memset(&hints, 0, sizeof hints);
  hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_STREAM; hints.ai_flags = AI_ADDRCONFIG;
  d->rc = getaddrinfo(d->host, NULL, &hints, &d->res);
  pthread_mutex_lock(&d->mu);
  if (d->state == 2) {
    pthread_mutex_unlock(&d->mu);
    if (d->rc == 0 && d->res) freeaddrinfo(d->res);
    close(d->fds[1]); pthread_mutex_destroy(&d->mu); free(d);
    return NULL;
  }
  d->state = 1;
  pthread_mutex_unlock(&d->mu);
  ssize_t k; do k = write(d->fds[1], "x", 1); while (k < 0 && errno == EINTR);
  return NULL;
}
/* The addresses for host (a name, an IPv4 address or a bracketed IPv6
   one) and port, in the order to try them; NULL with a message in err if
   there are none. A cancelled task unwinds. Free with freeaddrinfo. */
W_RT struct addrinfo *w_lookup(const char *h, int port, char *err, size_t en) {
  char hb[256];
  snprintf(hb, sizeof hb, "%s", strcmp(h, "localhost") == 0 ? "127.0.0.1" : h);
  if (hb[0] == '[') { size_t l = strlen(hb); memmove(hb, hb + 1, l); hb[l - 2] = 0; }
  char ps[8]; snprintf(ps, sizeof ps, "%d", port);
  struct addrinfo hints, *res = NULL;
  memset(&hints, 0, sizeof hints);
  hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_STREAM; hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV;
  if (getaddrinfo(hb, ps, &hints, &res) == 0 && res) return res;   /* an address: no lookup */
  WDns *d = (WDns *)calloc(1, sizeof(WDns));
  if (!d) w_oom();
  snprintf(d->host, sizeof d->host, "%s", hb);
  pthread_mutex_init(&d->mu, NULL);
  if (pipe(d->fds) != 0) { snprintf(err, en, "cannot resolve %s: %s", h, strerror(errno)); pthread_mutex_destroy(&d->mu); free(d); return NULL; }
  w_nonblock(d->fds[0]);
  pthread_t th; pthread_attr_t at;
  pthread_attr_init(&at); pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
  if (pthread_create(&th, &at, w_dns_thread, d) != 0) {
    pthread_attr_destroy(&at);
    close(d->fds[0]); close(d->fds[1]); pthread_mutex_destroy(&d->mu); free(d);
    snprintf(err, en, "cannot resolve %s: no thread for the lookup", h); return NULL;
  }
  pthread_attr_destroy(&at);
  for (;;) {
    char b;
    ssize_t k = read(d->fds[0], &b, 1);
    if (k == 1) break;
    if (k < 0 && errno == EINTR) continue;
    int wr = w_wait_fd(d->fds[0], 0);
    if (wr == -2 || wr == -1) {
      pthread_mutex_lock(&d->mu);
      int done = d->state == 1;
      if (!done) d->state = 2;
      pthread_mutex_unlock(&d->mu);
      w_sock_release_fd(d->fds[0]);
      if (done) {
        if (d->rc == 0 && d->res) freeaddrinfo(d->res);
        close(d->fds[1]); pthread_mutex_destroy(&d->mu); free(d);
      }
      if (wr == -2) w_cancel_unwind();
      snprintf(err, en, "cannot resolve %s: cannot wait for the lookup", h); return NULL;
    }
  }
  w_sock_release_fd(d->fds[0]); close(d->fds[1]);
  int rc = d->rc; res = d->res;
  pthread_mutex_destroy(&d->mu); free(d);
  if (rc != 0 || !res) { snprintf(err, en, "cannot resolve %s", h); return NULL; }
  /* port into every address */
  for (struct addrinfo *a = res; a; a = a->ai_next) {
    if (a->ai_family == AF_INET) ((struct sockaddr_in *)a->ai_addr)->sin_port = htons((uint16_t)port);
    else if (a->ai_family == AF_INET6) ((struct sockaddr_in6 *)a->ai_addr)->sin6_port = htons((uint16_t)port);
  }
  return res;
}
#define W_MEM_NO_UDP "a test's virtual network has no UDP"
W_RT WIo w_errno_io(void) { return w_sys_io(errno); }

/* What every TCP connection starts with (one accepted takes the keep-alive
   settings of its listener). TCP_NODELAY: without it a small
   write waits, up to 40 ms, for the peer to acknowledge the one before, as
   after a TLS handshake. Keep-alive probes, 15 s apart once it is idle: a
   peer that went away without a word (its machine lost, a firewall that
   forgot the connection) is an error to whoever waits for it within three
   minutes, where it would be waited for for good. Go's are the same. */
W_RT void w_tcp_options(int fd) {
  int one = 1, secs = 15, tries = 9;
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
  setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof one);
#ifdef TCP_KEEPIDLE
  setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &secs, sizeof secs);
#elif defined(TCP_KEEPALIVE)
  setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &secs, sizeof secs);
#endif
#ifdef TCP_KEEPINTVL
  setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &secs, sizeof secs);
#endif
#ifdef TCP_KEEPCNT
  setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &tries, sizeof tries);
#endif
  (void)secs; (void)tries;
}
/* A socket of the given type bound to addr, if l grants it: *port is the
   port it got. -1 with the error in *r. A UDP socket does not set
   SO_REUSEADDR: on Linux that lets a second program take its port. */
static int w_bind(WCap *l, WStr *addr, int type, int *port, WIo *r) {
  bool udp = type == SOCK_DGRAM;
  if (w_revoked(l)) { *r = io_err(1, "listen: revoked"); return -1; }
  char h[256], m[400];
  if (!w_parse_addr(addr, h, sizeof h, port)) { *r = io_err(2, "address must be HOST:PORT"); return -1; }
  if (!(udp ? net_permits_udp(l, h, *port) : net_permits(l, h, *port))) {
    snprintf(m, sizeof m, "listen: %s:%d%s is not granted", h, *port, udp ? "/udp" : "");
    *r = io_err(1, m);
    return -1;
  }
  if (w_mem_net) {
    if (udp) { *r = io_err(2, W_MEM_NO_UDP); return -1; }
    int fd = w_mem_listen(h, port);
    if (fd < 0) *r = w_errno_io();
    return fd;
  }
  union { struct sockaddr a; struct sockaddr_in v4; struct sockaddr_in6 v6; } sa;
  memset(&sa, 0, sizeof sa);
  bool v6 = h[0] == '[';
  socklen_t sl = v6 ? sizeof sa.v6 : sizeof sa.v4;
  if (v6) {
    sa.v6.sin6_family = AF_INET6; sa.v6.sin6_port = htons((uint16_t)*port);
    h[strlen(h) - 1] = 0;
    inet_pton(AF_INET6, h + 1, &sa.v6.sin6_addr);
  } else {
    sa.v4.sin_family = AF_INET; sa.v4.sin_port = htons((uint16_t)*port);
    if (!w_resolve(h, &sa.v4.sin_addr)) { snprintf(m, sizeof m, "cannot resolve %s", h); *r = io_err(2, m); return -1; }
  }
  int fd = socket(v6 ? AF_INET6 : AF_INET, type, 0);
  if (fd < 0) { *r = w_errno_io(); return -1; }
  int one = 1, zero = 0;
  if (!udp) { setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one); w_tcp_options(fd); }
  /* IPv6, and IPv4 too through mapped addresses: `[::]` serves both, as
     platforms that probe over IPv6 and forward over IPv4 need */
  if (v6) setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof zero);
  if (bind(fd, &sa.a, sl) < 0 || (!udp && listen(fd, 4096) < 0)) { *r = w_errno_io(); close(fd); return -1; }
  w_nonblock(fd);
  getsockname(fd, &sa.a, &sl);
  *port = ntohs(v6 ? sa.v6.sin6_port : sa.v4.sin_port);
  return fd;
}
W_RT WIo Cap_listen_on(WCap *l, WStr *addr) {
  WIo r; int port;
  int fd = w_bind(l, addr, SOCK_STREAM, &port, &r);
  if (fd < 0) return r;
  WCap *c = cap_new(CAP_LISTENER);
  c->fd = fd; c->port = port;
  w_rv_inherit(c, l);
  return io_ok_ptr(c);
}
/* Another socket on the address of l, which is bound: Linux deals what comes
   out to all of them. -1 where there is none to be had. l lets others in only
   now, after it was bound alone, so that a second program finds the port
   taken. */
static int w_bind_again(WCap *l, int type) {
#if defined(__linux__) && defined(SO_REUSEPORT)
  int have = w_revoked(l) ? -1 : w_sock_enter(l), fd = -1, one = 1;
  if (have < 0) return -1;
  union { struct sockaddr a; struct sockaddr_in v4; struct sockaddr_in6 v6; } sa;
  socklen_t sl = sizeof sa;
  int only = 0; socklen_t ol = sizeof only;
  if (!w_is_mem(have) && getsockname(have, &sa.a, &sl) == 0 && setsockopt(have, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one) == 0)
    fd = socket(sa.a.sa_family, type | SOCK_CLOEXEC, 0);
  if (fd >= 0) {
    if (sa.a.sa_family == AF_INET6 && getsockopt(have, IPPROTO_IPV6, IPV6_V6ONLY, &only, &ol) == 0) setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &only, sizeof only);
    if (type == SOCK_STREAM) { setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one); w_tcp_options(fd); }
    if (setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one) < 0 || bind(fd, &sa.a, sl) < 0 || (type == SOCK_STREAM && listen(fd, 4096) < 0)) { close(fd); fd = -1; }
    else w_nonblock(fd);
  }
  w_sock_leave(l);
  return fd;
#else
  (void)l; (void)type;
  return -1;
#endif
}
/* The n-th further socket for a server that accepts from several, one for
   every four threads: a task accepts some 130,000 connections a second, and
   with many processors that is what a server waits for. Where there are
   enough, or no other can be had, the one that comes back is closed, with
   port 0. */
W_RT WCap *w_listen_again(WCap *l, int64_t n) {
  int fd = n < w_pool_size() / 4 ? w_bind_again(l, SOCK_STREAM) : -1;
  WCap *c = cap_new(CAP_LISTENER);
  c->fd = fd; c->port = fd < 0 ? 0 : l->port;
  if (fd >= 0) {
    w_rv_inherit(c, l);
    if (l->tls) c->tls = w_tls_server_dup(l->tls);
  }
  return c;
}
#endif /* !LIMEN_ONE */
#if W_HAS_CONNS   /* and in a WebAssembly library, whose connections are JavaScript's */
/* One task at a time may wait to read (or accept) and one to write: an
   operation takes the slot when it first has to wait and keeps it until it
   returns, and another that has to wait meanwhile fails. The interpreter
   does the same, so both backends give the same error. */
W_RT int w_sock_claim(int *slot, int *held) {
  if (*held) return 1;
  int zero = 0;
  if (!__atomic_compare_exchange_n(slot, &zero, 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return 0;
  *held = 1;
  return 1;
}
W_RT void w_sock_unclaim(int *slot, int held) { if (held) __atomic_store_n(slot, 0, __ATOMIC_RELEASE); }
#endif
#ifndef LIMEN_ONE
#ifdef __APPLE__
/* accept, but with no descriptor left the connection stays in the queue:
   macOS takes it out first and then closes it. So one is tried before. */
static int accept_kept(int fd) {
  int spare = fcntl(fd, F_DUPFD_CLOEXEC, 0);
  if (spare < 0) return -1;
  close(spare);
  return accept(fd, NULL, NULL);
}
#endif
W_RT WIo Cap_accept(WCap *l) {
  int fd = w_sock_enter(l);
  if (fd < 0) return io_err(2, "listener is closed");
  int held = 0, cancelled = 0;
  WIo r;
  for (;;) {
#ifdef __linux__   /* the listener's TCP_NODELAY holds for it too */
    int c = w_is_mem(fd) ? w_mem_accept(fd) : accept4(fd, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
#elif defined __APPLE__
    int c = w_is_mem(fd) ? w_mem_accept(fd) : accept_kept(fd);
#else
    int c = w_is_mem(fd) ? w_mem_accept(fd) : accept(fd, NULL, NULL);
#endif
    if (c >= 0) {
      if (!w_is_mem(c)) {
#ifndef __linux__
        w_nonblock(c);
        int one = 1;
        setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
#endif
        w_fd_deal(c);
      }
      WCap *conn = cap_new(CAP_CONN);
      conn->fd = c;
      w_rv_inherit(conn, l);
      if (l->tls && !w_tls_accept(l, conn, &r)) break;
      r = io_ok_ptr(conn);
      break;
    }
    if (errno == EINTR || errno == ECONNABORTED || w_more_fds()) continue;
    if ((errno == EAGAIN || errno == EWOULDBLOCK) && !w_sock_closing(l)) {
      if (__atomic_load_n(&l->drained, __ATOMIC_RELAXED)) { r = io_err(2, "listener is closed"); break; }
      if (!w_sock_claim(&l->reading, &held)) { r = io_err(2, "another task is already accepting on this listener"); break; }
      int wr = w_wait_fd(fd, 0);
      if (wr == -2) { cancelled = 1; break; }
      if (wr < 0) { r = io_err(2, "another task is already accepting on this listener"); break; }
      if (w_sock_closing(l)) { r = io_err(2, "listener is closed"); break; }
      continue;
    }
    /* The program or the system has no descriptor (or memory) left for it:
       the connection stays in the system's queue until another one closes.
       A server that got an error here would end over one busy moment.
       Nothing says when a descriptor is free, so it looks every 10 ms: a
       listener never becomes writable, which makes this a sleep that
       closing it ends. */
    if ((errno == EMFILE || errno == ENFILE || errno == ENOBUFS || errno == ENOMEM) && !w_sock_closing(l)
        && !__atomic_load_n(&l->drained, __ATOMIC_RELAXED)) {
      int e = errno;
      if (!w_sock_claim(&l->reading, &held)) { r = io_err(2, "another task is already accepting on this listener"); break; }
      int wr = w_wait_fd_until(fd, 1, w_mono_ns() + 10000000);
      if (wr == -2) { cancelled = 1; break; }
      if (wr == 0 || wr == -4) continue;   /* closed meanwhile: the next accept fails */
      errno = e;
    }
    r = w_sock_closing(l) ? io_err(2, "listener is closed") : w_errno_io();
    break;
  }
  w_sock_unclaim(&l->reading, held);
  w_sock_leave(l);
  if (cancelled) w_cancel_unwind();
  return r;
}
/* From here on accept takes the connections that are waiting and fails once
   there are none: for a server that is about to close l, which would reset
   them. */
W_RT void w_listen_last(WCap *l) { __atomic_store_n(&l->drained, 1, __ATOMIC_RELAXED); }
/* One connection attempt: the connected fd, -1 with err and *kind set, or it unwinds
   if the task is cancelled. */
W_RT int w_connect_one(struct addrinfo *a, char *err, size_t en, int *kind) {
  *kind = W_IO_FAILED;
  int fd = socket(a->ai_family, SOCK_STREAM, 0);
  if (fd < 0) { snprintf(err, en, "%s", strerror(errno)); return -1; }
  w_nonblock(fd);
  w_tcp_options(fd);
  if (connect(fd, a->ai_addr, a->ai_addrlen) == 0) return fd;
  if (errno != EINPROGRESS) { int e = errno; *kind = w_io_kind(e); snprintf(err, en, "%s", strerror(e)); close(fd); return -1; }
  for (;;) {
    int wr = w_wait_fd(fd, 1);
    if (wr == -2) { w_sock_release_fd(fd); return -2; }
    if (wr < 0) { w_sock_release_fd(fd); snprintf(err, en, "cannot wait on socket"); return -1; }
    int e = 0; socklen_t el = sizeof e;
    getsockopt(fd, SOL_SOCKET, SO_ERROR, &e, &el);
    if (e) { w_sock_release_fd(fd); *kind = w_io_kind(e); snprintf(err, en, "%s", strerror(e)); return -1; }
    struct sockaddr_storage peer; socklen_t pl = sizeof peer;
    if (getpeername(fd, (struct sockaddr *)&peer, &pl) == 0) return fd;   /* connected */
    if (errno != ENOTCONN) { int e = errno; *kind = w_io_kind(e); snprintf(err, en, "%s", strerror(e)); w_sock_release_fd(fd); return -1; }
  }
}
W_RT WIo Cap_net_connect(WCap *n, WStr *addr) {
  if (w_revoked(n)) return io_err(1, "net: revoked");
  char h[256]; int port;
  if (!w_parse_addr(addr, h, sizeof h, &port)) return io_err(2, "address must be HOST:PORT");
  if (!net_permits(n, h, port)) { char m[400]; snprintf(m, sizeof m, "net: %s:%d is not granted", h, port); return io_err(1, m); }
  char err[400];
  struct addrinfo *res = w_mem_net ? NULL : w_lookup(n->at ? n->at : h, port, err, sizeof err);
  if (!res && !w_mem_net) return io_err(2, err);
  /* each address in turn, as the resolver ordered them (IPv6 first where
     the host has a route for it); the last failure is the error */
  int kind = W_IO_FAILED;
  int fd = w_mem_net ? w_mem_connect(h, port, err, sizeof err, &kind) : -1;
  if (fd == -2) w_cancel_unwind();
  for (struct addrinfo *a = res; a && fd < 0; a = a->ai_next) {
    if (a->ai_family != AF_INET && a->ai_family != AF_INET6) continue;
    fd = w_connect_one(a, err, sizeof err, &kind);
    if (fd == -2) { freeaddrinfo(res); w_cancel_unwind(); }
  }
  if (res) freeaddrinfo(res);
  if (fd < 0) return io_err(kind, err);
  WCap *c = cap_new(CAP_CONN);
  c->fd = fd;
  w_rv_inherit(c, n);
  if (n->client) c->client = w_tls_client_dup(n->client);   /* for connect_tls and start_tls */
  return io_ok_ptr(c);
}
/* The addresses that HOST:PORT's name resolves to, each once, in the order
   the resolver gives, joined by spaces, IPv6 ones in brackets: `10.42.0.7
   [fd00::7]`. The name must be granted, as to connect to it. An error
   starts with `!`. On a test's network a name is its own one address. */
W_RT WStr *w_net_addresses(WCap *n, WStr *addr) {
  char h[256], m[420]; int port;
  if (w_revoked(n)) return Str_from("!net: revoked", 13);
  if (!w_parse_addr(addr, h, sizeof h, &port)) return Str_from("!address must be HOST:PORT", 26);
  if (!net_permits(n, h, port)) { snprintf(m, sizeof m, "!net: %s:%d is not granted", h, port); return Str_from(m, (int64_t)strlen(m)); }
  if (w_mem_net) return Str_from(h, (int64_t)strlen(h));
  m[0] = '!';
  struct addrinfo *res = w_lookup(h, port, m + 1, sizeof m - 1);
  if (!res) return Str_from(m, (int64_t)strlen(m));
  WBuf b;
  buf_init(&b);
  for (struct addrinfo *a = res; a; a = a->ai_next) {
    char ip[INET6_ADDRSTRLEN + 2];
    if (a->ai_family == AF_INET) {
      if (!inet_ntop(AF_INET, &((struct sockaddr_in *)a->ai_addr)->sin_addr, ip, sizeof ip)) continue;
    } else if (a->ai_family == AF_INET6) {
      ip[0] = '[';
      if (!inet_ntop(AF_INET6, &((struct sockaddr_in6 *)a->ai_addr)->sin6_addr, ip + 1, sizeof ip - 2)) continue;
      strcat(ip, "]");
    } else continue;
    bool seen = false;
    for (struct addrinfo *o = res; o != a && !seen; o = o->ai_next)
      seen = o->ai_family == a->ai_family && o->ai_addrlen == a->ai_addrlen && memcmp(o->ai_addr, a->ai_addr, a->ai_addrlen) == 0;
    if (seen) continue;
    if (b.len) buf_puts(&b, " ");
    buf_puts(&b, ip);
  }
  freeaddrinfo(res);
  return buf_take(&b);
}
/* One step of a read or a write: how many bytes; -1 when it has to wait,
   with *dir the direction; -2 for an error, with err its text and *dir its
   kind. */
W_RT ssize_t w_conn_step(WCap *c, int fd, int wr, char *buf, size_t n, int *dir, char *err, size_t en) {
  if (!wr && w_mem_pieces && n > (size_t)w_mem_pieces) n = (size_t)w_mem_pieces;
  if (c->tls) return w_tls_step(c, wr, buf, n, dir, err, en);
  for (;;) {
#if defined(__linux__) && !defined(W_TSAN)
    /* the socket calls, which cost less than read and write, and without
       the C library's part: a check for pthread_cancel, never used here */
    ssize_t k = w_is_mem(fd) ? (wr ? w_mem_write(fd, buf, n) : w_mem_read(fd, buf, n)) :
      c->pipe ? (wr ? write(fd, buf, n) : read(fd, buf, n)) :
      wr ? syscall(SYS_sendto, fd, buf, n, MSG_NOSIGNAL, NULL, 0) : syscall(SYS_recvfrom, fd, buf, n, 0, NULL, NULL);
#else
    ssize_t k = w_is_mem(fd) ? (wr ? w_mem_write(fd, buf, n) : w_mem_read(fd, buf, n)) : wr ? write(fd, buf, n) : read(fd, buf, n);
#endif
    if (k >= 0) return k;
    if (errno == EINTR) continue;
    if (errno == EAGAIN || errno == EWOULDBLOCK) { *dir = wr; return -1; }
    int e = errno;
    snprintf(err, en, "%s", strerror(e));
    *dir = w_io_kind_conn(e);
    return -2;
  }
}
#endif /* !LIMEN_ONE */
#if W_HAS_CONNS   /* and in a WebAssembly library, whose connections are JavaScript's */
/* Park a connection's reader (own 0) or writer (own 1) until the socket is
   ready in direction dir: 0 when it may be, -1 if another task holds that
   side, -2 if cancelled, -4 once the deadline `at` (0 for none) has passed.
   In a TLS handshake a writer may have to read, and now and then a reader to
   write. That side belongs to another task, whose wait must not lose its
   event to this one, and which may finish the handshake for both, after
   which no event would come. So this one looks again after a nap, longer
   each time (*naps counts them) for a peer that takes its time. */
W_RT int w_conn_wait_until(int fd, int own, int dir, int64_t at, int *naps) {
  if (dir != own) {
    if (at && w_mono_ns() >= at) return -4;
    int ms = *naps < 6 ? 1 << *naps : 64;
    ++*naps;
    return w_nap(ms);
  }
  int wr = w_wait_fd_until(fd, dir, at);
  return wr == -2 ? -2 : wr == -4 ? -4 : wr < 0 ? -1 : 0;
}
W_RT WIo Cap_conn_read(WCap *c) { return Cap_conn_read_until(c, 0, 0); }
W_RT WIo Cap_conn_write(WCap *c, WStr *s) { return Cap_conn_write_until(c, s, 0, 0); }
static WIo w_timed_out(int64_t ms) {
  char m[64];
  snprintf(m, sizeof m, "timed out after %lld ms", (long long)ms);
  return io_err(W_IO_TIMED_OUT, m);
}
/* Conn.read_within(clock, ms) and write_within(clock, ms, s): as read and
   write, but an error once ms milliseconds have passed while waiting. The
   time is only looked at when it has to wait: a deadline below 0 is one
   that starts then. */
W_RT WIo Cap_conn_read_within(WCap *c, WCap *clock, int64_t ms) {
  (void)clock;
  return Cap_conn_read_until(c, -1, ms < 0 ? 0 : ms);
}
W_RT WIo Cap_conn_write_within(WCap *c, WCap *clock, int64_t ms, WStr *s) {
  (void)clock;
  return Cap_conn_write_until(c, s, -1, ms < 0 ? 0 : ms);
}
#define W_READ_BYTES 65536
/* This thread's buffer for reading into. Only until the task waits: it may
   go on on another thread. */
static __thread char *w_read_buf_tls;
W_TLS_FN char *w_read_buf(void) {
  if (!w_read_buf_tls) w_read_buf_tls = (char *)w_raw(W_READ_BYTES);
  return w_read_buf_tls;
}
/* The last read took everything the socket had, and what comes later is an
   event for the poller to report: wait for it, rather than ask for data
   that is not there. Not once the other side has closed, which may have
   been reported together with that data. */
static int w_conn_drained(WCap *c, int fd) {
#ifdef LIMEN_ONE
  (void)c; (void)fd;
  return 0;
#else
  if (c->pipe || !__atomic_load_n(&c->drained, __ATOMIC_RELAXED)) return 0;
  WFdState *st = w_fd_known(fd);
  return st && !__atomic_load_n(&st->ended, __ATOMIC_ACQUIRE);
#endif
}
W_RT WIo Cap_conn_read_until(WCap *c, int64_t at, int64_t ms) {
  int fd = w_sock_enter(c);
  if (fd < 0) return io_err(2, "connection is closed");
  int held = 0, cancelled = 0, naps = 0;
  WIo r;
  char err[300];
  for (;;) {
    int dir = 0;
#ifndef LIMEN_ONE
    if (w_uring_rest_of(c, fd) == -2) { cancelled = 1; break; }
#endif
    /* the thread's own buffer: a waiting task holds none */
    char *buf = w_read_buf();
    ssize_t n = w_conn_drained(c, fd) ? -1 : w_conn_step(c, fd, 0, buf, W_READ_BYTES, &dir, err, sizeof err);
    if (n >= 0 && !w_sock_closing(c)) {
      __atomic_store_n(&c->drained, n > 0 && n < W_READ_BYTES && (!c->tls || w_tls_drained(c)), __ATOMIC_RELAXED);
      r = io_ok(Str_from(buf, n));
      break;
    }
    if (n == -1 && !w_sock_closing(c)) {
      if (!w_sock_claim(&c->reading, &held)) { r = io_err(2, "another task is already reading this connection"); break; }
      if (at < 0) at = w_deadline_ms(ms);
      int wr = w_conn_wait_until(fd, 0, dir, at, &naps);
      if (wr == -2) { cancelled = 1; break; }
      if (wr == -4) { r = w_timed_out(ms); break; }
      if (wr < 0) { r = io_err(2, "another task is already reading this connection"); break; }
      __atomic_store_n(&c->drained, 0, __ATOMIC_RELAXED);
      continue;
    }
    r = w_sock_closing(c) ? io_err(2, "connection is closed") : io_err(dir, err);
    break;
  }
  w_sock_unclaim(&c->reading, held);
  w_sock_leave(c);
  if (cancelled) w_cancel_unwind();
  return r;
}
/* Whether an open connection has nothing to say, so that a request may go out
   on it: false when the other side closed it, or sent what nobody asked for.
   That may have been read, so then the connection is only good to close. */
W_RT bool w_conn_idle(WCap *c) {
#ifdef LIMEN_WASM
  (void)c;
  return false;   /* a page's connection is one request */
#else
  int fd = w_sock_enter(c);
  if (fd < 0) return false;
  char buf[1], err[300];
  int dir = 0;
  ssize_t n = w_conn_step(c, fd, 0, buf, 1, &dir, err, sizeof err);
  bool idle = n == -1 && dir == 0 && !w_sock_closing(c);
  w_sock_leave(c);
  return idle;
#endif
}
W_RT WIo Cap_conn_write_until(WCap *c, WStr *s, int64_t at, int64_t ms) {
  int fd = w_sock_enter(c);
  if (fd < 0) return io_err(2, "connection is closed");
  int64_t off = 0;
  int held = 0, cancelled = 0, naps = 0;
  WIo r = io_ok(NULL);
  char err[300];
  /* a writer holds the slot from its first byte: a second writer that sent
     part of its data before finding the slot taken would mix the two */
  if (!w_sock_claim(&c->writing, &held)) { w_sock_leave(c); return io_err(2, "another task is already writing this connection"); }
#ifndef LIMEN_ONE
  if (!c->tls && !c->pipe) {
    w_uring_settle(fd);
    if (w_uring_finish(fd) == -2) cancelled = 1;
    else if (!w_sock_closing(c) && w_uring_queue(fd, s->data, s->len)) off = s->len;
  }
#endif
  while (!cancelled && (off < s->len || (c->tls && w_tls_holds(c)))) {
    if (w_sock_closing(c)) { r = io_err(2, "connection is closed"); break; }
    int dir = 1;
    ssize_t n = w_conn_step(c, fd, 1, s->data + off, (size_t)(s->len - off), &dir, err, sizeof err);
    if (n >= 0) { off += n; continue; }
    if (n == -1) {
      if (!w_sock_claim(&c->writing, &held)) { r = io_err(2, "another task is already writing this connection"); break; }
      if (at < 0) at = w_deadline_ms(ms);
      int wr = w_conn_wait_until(fd, 1, dir, at, &naps);
      if (wr == -2) { cancelled = 1; break; }
      if (wr == -4) { r = w_timed_out(ms); break; }
      if (wr < 0) { r = io_err(2, "another task is already writing this connection"); break; }
      continue;
    }
    r = io_err(dir, err);
    break;
  }
  w_sock_unclaim(&c->writing, held);
  w_sock_leave(c);
  if (cancelled) w_cancel_unwind();
  return r;
}

#endif
#ifndef LIMEN_ONE

/* ---------- UDP ---------- */

/* Where a UdpPeer sends: the listener that heard from it, and its address */
typedef struct { WCap *via; socklen_t len; union { struct sockaddr a; struct sockaddr_in v4; struct sockaddr_in6 v6; } to; } WUdpTo;
W_RT void w_udp_to_free(void *to) { Cap_drop(((WUdpTo *)to)->via); free(to); }
/* A UDP socket's capability. The poller runs from the start: shutdown does
   not wake a receiver on an unconnected UDP socket, so close() relies on
   w_fd_wake_all, which needs it. */
static WCap *w_udp_cap(int kind, int fd, WCap *from) {
  /* macOS sends at most 9,216 bytes at a time unless asked for more */
  int n = 0, want = 65535; socklen_t nl = sizeof n;
  if (getsockopt(fd, SOL_SOCKET, SO_SNDBUF, &n, &nl) == 0 && n < want) setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &want, sizeof want);
  WCap *c = cap_new(kind);
  c->fd = fd;
  /* the Net's trust and certificate, for QUIC over it */
  if (kind == CAP_UDP_CONN && from->client) c->client = w_tls_client_dup(from->client);
  w_rv_inherit(c, from);
  return c;
}
W_RT WIo Cap_net_udp(WCap *n, WStr *addr) {
  if (w_revoked(n)) return io_err(1, "net: revoked");
  char h[256]; int port;
  if (!w_parse_addr(addr, h, sizeof h, &port)) return io_err(2, "address must be HOST:PORT");
  if (!net_permits_udp(n, h, port)) { char m[400]; snprintf(m, sizeof m, "net: %s:%d/udp is not granted", h, port); return io_err(1, m); }
  if (w_mem_net) return io_err(2, W_MEM_NO_UDP);
  char err[400];
  struct addrinfo *res = w_lookup(h, port, err, sizeof err);
  if (!res) return io_err(2, err);
  /* the first address there is a route to: connecting sends nothing */
  int fd = -1;
  for (struct addrinfo *a = res; a && fd < 0; a = a->ai_next) {
    if (a->ai_family != AF_INET && a->ai_family != AF_INET6) continue;
    fd = socket(a->ai_family, SOCK_DGRAM, 0);
    if (fd >= 0 && connect(fd, a->ai_addr, a->ai_addrlen) == 0) break;
    snprintf(err, sizeof err, "%s", strerror(errno));
    if (fd >= 0) { close(fd); fd = -1; }
  }
  freeaddrinfo(res);
  if (fd < 0) return io_err(2, err);
  w_nonblock(fd);
  return io_ok_ptr(w_udp_cap(CAP_UDP_CONN, fd, n));
}
W_RT WIo Cap_listen_udp(WCap *l, WStr *addr) {
  WIo r; int port;
  int fd = w_bind(l, addr, SOCK_DGRAM, &port, &r);
  if (fd < 0) return r;
  WCap *c = w_udp_cap(CAP_UDP_LISTENER, fd, l);
  c->port = port;
  return io_ok_ptr(c);
}
/* Another socket on the address of the UDP listener `l`, its n-th, so that
   several tasks can receive: Linux gives each sender's datagrams to one of
   them. There are as many as threads that run tasks; past that, elsewhere,
   and if it cannot be had, the one that comes back is closed, with port 0.
   The first is bound before it lets others in, so that a second program finds
   the port taken. */
W_RT WCap *w_udp_again(WCap *l, int64_t n) {
  int fd = n < w_pool_size() ? w_bind_again(l, SOCK_DGRAM) : -1;
  if (fd >= 0) {
    WCap *c = w_udp_cap(CAP_UDP_LISTENER, fd, l);
    c->port = l->port;
    return c;
  }
  WCap *c = cap_new(CAP_UDP_LISTENER);
  c->fd = -1; c->port = 0;
  return c;
}
#if defined(__linux__) && !defined(UDP_GRO)
#define UDP_GRO 104
#endif
/* Datagrams of one sender that Linux gives in one piece, of seg bytes each
   but for the last: a socket QUIC runs over asks for them (w_udp_whole), and
   each receive takes the next. */
typedef struct { pthread_mutex_t mu; int64_t at, len, seg; WUdpTo from; char buf[65536]; } WUdpTrain;
W_RT void w_udp_train_free(void *p) { pthread_mutex_destroy(&((WUdpTrain *)p)->mu); free(p); }
/* recvfrom for such a socket: as it, but that *s is the datagram. */
static ssize_t w_udp_next(WUdpTrain *t, int fd, WUdpTo *from, WStr **s) {
  pthread_mutex_lock(&t->mu);
  if (t->at >= t->len) {
    struct iovec v = { t->buf, sizeof t->buf };
    union { char b[CMSG_SPACE(sizeof(int))]; struct cmsghdr h; } u;
    struct msghdr m;
    memset(&m, 0, sizeof m);
    m.msg_name = &t->from.to; m.msg_namelen = sizeof t->from.to;
    m.msg_iov = &v; m.msg_iovlen = 1; m.msg_control = u.b; m.msg_controllen = sizeof u.b;
    ssize_t n = recvmsg(fd, &m, 0);
    if (n < 0) { int e = errno; pthread_mutex_unlock(&t->mu); errno = e; return n; }
    t->from.len = m.msg_namelen;
    t->at = 0; t->len = t->seg = n;
#ifdef __linux__
    for (struct cmsghdr *h = CMSG_FIRSTHDR(&m); h; h = CMSG_NXTHDR(&m, h))
      if (h->cmsg_level == IPPROTO_UDP && h->cmsg_type == UDP_GRO) {
        int g;
        memcpy(&g, CMSG_DATA(h), sizeof g);
        if (g > 0) t->seg = g;
      }
#endif
  }
  ssize_t n = (ssize_t)(t->len - t->at < t->seg ? t->len - t->at : t->seg);
  *s = Str_from(t->buf + t->at, n);
  if (from) { from->len = t->from.len; from->to = t->from.to; }
  t->at += n;
  pthread_mutex_unlock(&t->mu);
  return n;
}
/* The next datagram, whole: the buffer holds the largest there is. With
   `from`, its sender's address. */
static WIo w_udp_recv(WCap *c, WUdpTo *from, int64_t at, int64_t ms) {
  int fd = w_sock_enter(c);
  if (fd < 0) return io_err(2, "socket is closed");
  int held = 0, cancelled = 0;
  WIo r;
  for (;;) {
    WUdpTrain *t = (WUdpTrain *)__atomic_load_n(&c->train, __ATOMIC_ACQUIRE);
    WStr *s = NULL;
    ssize_t n;
    int e;
    if (t) {
      n = w_udp_next(t, fd, from, &s);
      e = errno;
    } else {
      /* the thread's own buffer: a waiting task holds none */
      char *buf = w_read_buf();
      if (from) from->len = sizeof from->to;
      n = from ? recvfrom(fd, buf, W_READ_BYTES, 0, &from->to.a, &from->len) : recv(fd, buf, W_READ_BYTES, 0);
      e = errno;
      if (n >= 0) s = Str_from(buf, n);
    }
    /* a closed socket reads as an empty datagram */
    if (w_sock_closing(c)) { if (s) Str_drop(s); r = io_err(2, "socket is closed"); break; }
    if (n >= 0) { r = io_ok(s); break; }
    if (e == EINTR) continue;
    if (e != EAGAIN && e != EWOULDBLOCK) { r = w_sys_io(e); break; }
    if (at && __atomic_exchange_n(&c->poked, 0, __ATOMIC_SEQ_CST)) { r = w_timed_out(ms); break; }
    int wr = w_sock_claim(&c->reading, &held) ? w_wait_fd_until(fd, 0, at) : -1;
    if (wr == -2) { cancelled = 1; break; }
    if (wr == -4) { r = w_timed_out(ms); break; }
    if (wr < 0) { r = io_err(2, "another task is already receiving on this socket"); break; }
  }
  w_sock_unclaim(&c->reading, held);
  w_sock_leave(c);
  if (cancelled) w_cancel_unwind();
  return r;
}
static WIo w_udp_recv_from(WCap *c, int64_t at, int64_t ms) {
  WUdpTo from;
  WIo r = w_udp_recv(c, &from, at, ms);
  if (r.kind != 0) return r;
  WUdpTo *to = (WUdpTo *)w_raw(sizeof *to);
  *to = from;
  /* the peer keeps the listener, which another task may then hold */
  Cap_share(c);
  to->via = Cap_dup(c);
  WDatagram *d = (WDatagram *)w_raw(sizeof *d);
  d->data = r.val;
  d->peer = cap_new(CAP_UDP_PEER);
  d->peer->to = to;
  return io_ok_ptr(d);
}
W_RT WIo Cap_udp_recv(WCap *c) { return w_udp_recv(c, NULL, 0, 0); }
W_RT WIo Cap_udp_recv_within(WCap *c, WCap *clock, int64_t ms) { (void)clock; return w_udp_recv(c, NULL, w_deadline_ms(ms < 0 ? 0 : ms), ms); }
W_RT WIo Cap_udp_recv_from(WCap *c) { return w_udp_recv_from(c, 0, 0); }
W_RT WIo Cap_udp_recv_from_within(WCap *c, WCap *clock, int64_t ms) { (void)clock; return w_udp_recv_from(c, w_deadline_ms(ms < 0 ? 0 : ms), ms); }
W_RT WIo Cap_udp_send(WCap *c, WStr *s) {
  WUdpTo *to = (WUdpTo *)c->to;
  WCap *sock = to ? to->via : c;
  int fd = w_sock_enter(sock);
  if (fd < 0) return io_err(2, "socket is closed");
  int cancelled = 0, full = 0;
  WIo r;
  for (;;) {
    ssize_t n = to ? sendto(fd, s->data, (size_t)s->len, 0, &to->to.a, to->len) : send(fd, s->data, (size_t)s->len, 0);
    int e = errno;
    if (n >= 0) { r = io_ok(NULL); break; }
    if (w_sock_closing(sock)) { r = io_err(2, "socket is closed"); break; }
    if (e == EINTR) continue;
    int wr;
    if (e == EAGAIN || e == EWOULDBLOCK) {
      wr = w_wait_fd(fd, 1);
      if (wr == -1) wr = w_nap(1);   /* another task waits to send: after it */
    } else if (e == ENOBUFS && ++full <= 1000) {
      wr = w_nap(1);   /* the interface's queue is full, which nothing reports the end of */
    } else { r = w_sys_io(e); break; }
    if (wr == -2) { cancelled = 1; break; }
    if (wr < 0) { r = io_err(2, "cannot wait on socket"); break; }
  }
  w_sock_leave(sock);
  if (cancelled) w_cancel_unwind();
  return r;
}
#if defined(__linux__) && !defined(UDP_SEGMENT)
#define UDP_SEGMENT 103
#endif
/* Several datagrams for one peer (a UdpPeer, or the one a UdpConn is
   connected to): s in pieces of seg bytes, the last one with what is left.
   Linux takes them in one call, up to 64 and what one IP packet holds, and
   splits them itself, as late as it can; elsewhere, and where the interface
   does not take that, each goes by itself. Empty, or why one was not sent;
   the ones after it are tried all the same, but for a refused connection. */
W_RT WStr *w_udp_train(WCap *c, WStr *s, int64_t seg) {
  WUdpTo *to = (WUdpTo *)c->to;
  WCap *sock = to ? to->via : c;
  int fd = w_sock_enter(sock);
  if (fd < 0) return Str_from("socket is closed", 16);
  int cancelled = 0, full = 0, why = 0;
  static int no_trains;
  bool train = !__atomic_load_n(&no_trains, __ATOMIC_RELAXED);
  if (seg <= 0) seg = s->len > 0 ? s->len : 1;
  for (int64_t at = 0; at < s->len;) {
    int64_t n = s->len - at < seg ? s->len - at : seg;
    ssize_t r;
#ifdef __linux__
    int64_t most = 65000 / seg < 64 ? 65000 / seg : 64;
    if (train && most > 1 && s->len - at > seg) {
      n = s->len - at < most * seg ? s->len - at : most * seg;
      struct iovec v = { s->data + at, (size_t)n };
      union { char b[CMSG_SPACE(sizeof(uint16_t))]; struct cmsghdr h; } u;
      memset(&u, 0, sizeof u);
      struct msghdr m;
      memset(&m, 0, sizeof m);
      if (to) { m.msg_name = &to->to.a; m.msg_namelen = to->len; }
      m.msg_iov = &v; m.msg_iovlen = 1; m.msg_control = u.b; m.msg_controllen = sizeof u.b;
      struct cmsghdr *h = CMSG_FIRSTHDR(&m);
      h->cmsg_level = IPPROTO_UDP; h->cmsg_type = UDP_SEGMENT; h->cmsg_len = CMSG_LEN(sizeof(uint16_t));
      uint16_t g = (uint16_t)seg;
      memcpy(CMSG_DATA(h), &g, sizeof g);
      r = sendmsg(fd, &m, 0);
    } else
#endif
    r = to ? sendto(fd, s->data + at, (size_t)n, 0, &to->to.a, to->len) : send(fd, s->data + at, (size_t)n, 0);
    int e = errno;
    if (r >= 0) { at += n; full = 0; continue; }
    if (w_sock_closing(sock)) { w_sock_leave(sock); return Str_from("socket is closed", 16); }
    if (e == EINTR) continue;
    if (e == EAGAIN || e == EWOULDBLOCK || (e == ENOBUFS && ++full <= 1000)) {
      int wr = e == ENOBUFS ? w_nap(1) : w_wait_fd(fd, 1);
      if (wr == -1) wr = w_nap(1);   /* another task waits to send: after it */
      if (wr == -2) { cancelled = 1; break; }
      if (wr < 0) { why = e; break; }
      continue;
    }
    if (e == ECONNREFUSED) { why = e; break; }
    if (n > seg) {
      /* one of them may be too large for the path, or none of them can go
         like this: from here on each by itself */
      if (e == EIO || e == ENOPROTOOPT || e == EOPNOTSUPP) __atomic_store_n(&no_trains, 1, __ATOMIC_RELAXED);
      train = false;
      continue;
    }
    why = e;
    at += n;
  }
  w_sock_leave(sock);
  if (cancelled) w_cancel_unwind();
  if (!why) return Str_from("", 0);
  const char *m = strerror(why);
  return Str_from(m, (int64_t)strlen(m));
}
/* `ip:port` or `[ipv6]:port`; an IPv4 sender that a `[::]` listener heard
   from is shown as IPv4 */
/* whether two peers of one socket are at the same address and port */
W_RT int64_t w_udp_same(WCap *a, WCap *b) {
  WUdpTo *x = (WUdpTo *)a->to, *y = (WUdpTo *)b->to;
  if (x->to.a.sa_family != y->to.a.sa_family) return 0;
  if (x->to.a.sa_family == AF_INET6)
    return x->to.v6.sin6_port == y->to.v6.sin6_port && !memcmp(&x->to.v6.sin6_addr, &y->to.v6.sin6_addr, sizeof x->to.v6.sin6_addr);
  return x->to.v4.sin_port == y->to.v4.sin_port && x->to.v4.sin_addr.s_addr == y->to.v4.sin_addr.s_addr;
}
/* `address()` of a UdpPeer and of a Conn: the other side's `ip:port`; "" for a
   Conn that is no socket, or whose other side has gone. */
W_RT WStr *Cap_udp_address(WCap *peer) {
  union { struct sockaddr a; struct sockaddr_in v4; struct sockaddr_in6 v6; } at;
  socklen_t n = sizeof at;
  memset(&at, 0, sizeof at);
  if (peer->to) {
    WUdpTo *to = (WUdpTo *)peer->to;
    if (to->to.a.sa_family == AF_INET6) at.v6 = to->to.v6; else at.v4 = to->to.v4;
  } else {
    int fd = w_sock_enter(peer);
    if (fd >= 0) {
      if (w_is_mem(fd)) { at.v4.sin_family = AF_INET; at.v4.sin_addr.s_addr = htonl(INADDR_LOOPBACK); }
      else if (getpeername(fd, &at.a, &n) != 0) at.a.sa_family = AF_UNSPEC;
      w_sock_leave(peer);
    }
  }
  char ip[INET6_ADDRSTRLEN] = "", m[INET6_ADDRSTRLEN + 16] = "";
  if (at.a.sa_family == AF_INET6) {
    struct in6_addr *a = &at.v6.sin6_addr;
    bool v4 = IN6_IS_ADDR_V4MAPPED(a);
    inet_ntop(v4 ? AF_INET : AF_INET6, v4 ? (void *)&a->s6_addr[12] : (void *)a, ip, sizeof ip);
    snprintf(m, sizeof m, v4 ? "%s:%d" : "[%s]:%d", ip, ntohs(at.v6.sin6_port));
  } else if (at.a.sa_family == AF_INET) {
    inet_ntop(AF_INET, &at.v4.sin_addr, ip, sizeof ip);
    snprintf(m, sizeof m, "%s:%d", ip, ntohs(at.v4.sin_port));
  }
  return Str_from(m, (int64_t)strlen(m));
}
#ifdef LIMEN_TLS
W_RT void w_tls_release(WCap *c) {
  if (c->kind == CAP_LISTENER) SSL_CTX_free((SSL_CTX *)c->tls);
  else if (c->kind == CAP_UDP_CONN) vquic_free((VQuic *)c->tls);
  else if (c->kind == CAP_UDP_LISTENER) vquic_server_free((VQuicServer *)c->tls);
  else vtls_free((VTls *)c->tls);
  c->tls = NULL;
}
/* A Net's client context, counted among the live objects so the leak check
   sees one that is never dropped */
W_RT void *w_tls_client_dup(void *v) { return vtls_client_dup((VTlsClient *)v); }
/* a listener's certificate and key, for another one */
W_RT void *w_tls_server_dup(void *v) { SSL_CTX_up_ref((SSL_CTX *)v); return v; }
W_RT void w_tls_client_drop(void *v) { if (vtls_client_drop((VTlsClient *)v)) w_count_live(-1); }
/* A Net like n (allowlist, switch) whose TLS clients use the context v */
static WIo w_net_with_client(WCap *n, VTlsClient *v) {
  w_count_live(1);
  WCap *c = cap_new(CAP_NET);
  c->hosts = (char **)w_raw(sizeof(char *) * (size_t)(n->nhosts + 1));
  for (int i = 0; i < n->nhosts; i++) c->hosts[i] = w_strdup(n->hosts[i]);
  c->nhosts = n->nhosts;
  c->at = n->at ? w_strdup(n->at) : NULL;
  c->client = v;
  w_rv_inherit(c, n);
  return io_ok_ptr(c);
}
/* `net.trusting(ca)`: a Net with the same allowlist and switch whose TLS
   clients trust the certificates in ca only (vtls_trusting), and present
   n's certificate if it has one. Calling it on a trusting Net replaces the
   trust. */
W_RT WIo Cap_net_trusting(WCap *n, WStr *pem) {
  if (w_revoked(n)) return io_err(1, "net: revoked");
  char err[300];
  w_from_outside();
  VTlsClient *v = vtls_trusting((VTlsClient *)n->client, pem->data, (size_t)pem->len, err, sizeof err);
  if (!v) return io_err(2, err);
  return w_net_with_client(n, v);
}
/* `net.presenting(cert, key)`: the same, keeping n's trust, whose TLS
   clients present cert with key when the server asks (vtls_presenting). */
W_RT WIo Cap_net_presenting(WCap *n, WStr *cert, WStr *key) {
  if (w_revoked(n)) return io_err(1, "net: revoked");
  char err[300];
  w_from_outside();
  VTlsClient *v = vtls_presenting((VTlsClient *)n->client, cert->data, (size_t)cert->len, key->data, (size_t)key->len, err, sizeof err);
  if (!v) return io_err(2, err);
  return w_net_with_client(n, v);
}
/* `net.offering(protos)`: the same, keeping n's trust and certificate,
   whose TLS clients offer protos (ALPN) in that order; an empty list
   offers none. It replaces what n offered. */
W_RT WIo Cap_net_offering(WCap *n, L_Str *protos) {
  if (w_revoked(n)) return io_err(1, "net: revoked");
  int wn; const char *why;
  char *w = w_alpn_wire(protos, &wn, &why);
  if (why) return io_err(2, why);
  char err[300];
  w_from_outside();
  VTlsClient *v = vtls_offering((VTlsClient *)n->client, (const unsigned char *)w, (size_t)wn, err, sizeof err);
  free(w);
  if (!v) return io_err(2, err);
  return w_net_with_client(n, v);
}
/* `conn.protocol()`: what the TLS handshake agreed on (ALPN), "" when
   nothing was, on plain TCP, or once the connection is closed. */
W_RT WStr *Cap_conn_protocol(WCap *c) {
  int fd = w_sock_enter(c);
  if (fd < 0) return Str_from("", 0);
  char p[256];
  int n = c->tls ? vtls_protocol((VTls *)c->tls, p) : 0;
  w_sock_leave(c);
  return Str_from(p, n);
}
W_RT void w_tls_close_notify(WCap *c) { vtls_close_notify((VTls *)c->tls); }
W_RT bool w_tls_holds(WCap *c) { return vtls_holds((VTls *)c->tls); }
W_RT bool w_tls_drained(WCap *c) { return vtls_drained((VTls *)c->tls); }
W_RT int w_tls_step(WCap *c, int wr, char *buf, size_t n, int *dir, char *err, size_t en) {
  int k = vtls_step((VTls *)c->tls, wr ? VTLS_WRITE : VTLS_READ, buf, n > (size_t)INT_MAX ? INT_MAX : (int)n, err, en);
  if (k >= 0) return k;
  if (k == VTLS_WANT_READ) { *dir = 0; return -1; }
  if (k == VTLS_WANT_WRITE) { *dir = 1; return -1; }
  *dir = w_io_kind_conn(vtls_why());
  return -2;
}
/* A session on an end of a test's own network (w_mem_net): OpenSSL reads
   and writes it as it does a socket. */
static int w_mem_bio_read(BIO *b, char *p, int n) {
  BIO_clear_retry_flags(b);
  ssize_t k = w_mem_read((int)(intptr_t)BIO_get_data(b), p, (size_t)n);
  if (k < 0 && errno == EAGAIN) BIO_set_retry_read(b);
  return (int)k;
}
static int w_mem_bio_write(BIO *b, const char *p, int n) {
  BIO_clear_retry_flags(b);
  ssize_t k = w_mem_write((int)(intptr_t)BIO_get_data(b), p, (size_t)n);
  if (k < 0 && errno == EAGAIN) BIO_set_retry_write(b);
  return (int)k;
}
static long w_mem_bio_ctrl(BIO *b, int cmd, long n, void *p) {
  (void)n; (void)p;
  if (cmd == BIO_CTRL_FLUSH) return 1;
  if (cmd == BIO_CTRL_EOF) return w_mem_ended(w_mem_end((int)(intptr_t)BIO_get_data(b)));
  return 0;
}
static VTls *w_mem_tls(VTls *t, int fd) {
  static BIO_METHOD *m;   /* made once and kept */
  if (!t || !w_is_mem(fd)) return t;
  if (!m) {
    m = BIO_meth_new(BIO_get_new_index() | BIO_TYPE_SOURCE_SINK, "limen test network");
    if (!m) w_oom();
    BIO_meth_set_read(m, w_mem_bio_read);
    BIO_meth_set_write(m, w_mem_bio_write);
    BIO_meth_set_ctrl(m, w_mem_bio_ctrl);
  }
  BIO *b = BIO_new(m);
  if (!b) w_oom();
  BIO_set_data(b, (void *)(intptr_t)fd);
  BIO_set_init(b, 1);
  SSL_set_bio(t->ssl, b, b);
  return t;
}
W_RT int w_tls_accept(WCap *l, WCap *conn, WIo *r) {
  char err[300];
  SSL_CTX *ctx = vtls_now((SSL_CTX *)l->tls);
  conn->tls = w_mem_tls(vtls_new(ctx, conn->fd, 1, err, sizeof err), conn->fd);
  SSL_CTX_free(ctx);   /* the session holds it */
  if (conn->tls) return 1;
  Cap_sock_close(conn); Cap_drop(conn);
  *r = io_err(2, err);
  return 0;
}
/* connect_tls, offering the Net's protocols when offer is 1 (Net.get
   passes 0: it speaks HTTP/1.1 whatever the Net offers) */
W_RT WIo w_net_connect_tls(WCap *n, WStr *addr, int offer) {
  char h[256]; int port;
  if (!w_parse_addr(addr, h, sizeof h, &port)) return io_err(2, "address must be HOST:PORT");
  WIo r = Cap_net_connect(n, addr);
  if (r.kind != 0) return r;
  WCap *c = (WCap *)r.ptr;
  char err[300];
  if (h[0] == '[') { size_t l = strlen(h); memmove(h, h + 1, l); h[l - 2] = 0; }
  VTls *t = w_mem_tls(vtls_client((VTlsClient *)c->client, c->fd, h, offer, err, sizeof err), c->fd);
  if (!t) { Cap_sock_close(c); Cap_drop(c); return io_err(2, err); }
  c->tls = t;
  for (;;) {
    int k = vtls_step(t, VTLS_HANDSHAKE, NULL, 0, err, sizeof err);
    if (k == 0) return io_ok_ptr(c);
    if (k == VTLS_ERROR) { int kind = w_io_kind_conn(vtls_why()); Cap_sock_close(c); Cap_drop(c); return io_err(kind, err); }
    int wr = w_wait_fd(c->fd, k == VTLS_WANT_WRITE);
    if (wr == -2) { Cap_sock_close(c); Cap_drop(c); w_cancel_unwind(); }
    if (wr < 0) { Cap_sock_close(c); Cap_drop(c); return io_err(2, "cannot wait on socket"); }
  }
}
W_RT WIo Cap_net_connect_tls(WCap *n, WStr *addr) { return w_net_connect_tls(n, addr, 1); }
/* The crypto module's runtime helper (vcrypto in limen_tls.h): the result
   after a status byte, 0 for success, 1 for an error message. scrypt takes
   long and much memory by design, so it is a heavy blocking call. */
typedef struct { WBlock h; WStr *a, *b, *c, *d; int op; } WCryptoJob;
static void w_crypto_run(WBlock *h) {
  WCryptoJob *j = (WCryptoJob *)h;
  unsigned char *out = NULL; size_t n = 0; char err[300];
  int r = vcrypto(j->op, (const unsigned char *)j->a->data, (size_t)j->a->len, (const unsigned char *)j->b->data, (size_t)j->b->len,
                  (const unsigned char *)j->c->data, (size_t)j->c->len, (const unsigned char *)j->d->data, (size_t)j->d->len, &out, &n, err, sizeof err);
  if (r != 0) { size_t m = strlen(err); WStr *s = Str_new((int64_t)m + 1); s->data[0] = 1; memcpy(s->data + 1, err, m); h->res = s; return; }
  WStr *s = Str_new((int64_t)n + 1);
  s->data[0] = 0;
  if (n) memcpy(s->data + 1, out, n);
  OPENSSL_cleanse(out, n);
  free(out);
  h->res = s;
}
W_RT WStr *w_crypto(int64_t op, WStr *a, WStr *b, WStr *c, WStr *d) {
  w_from_outside();
  if (op != 12) {
    WCryptoJob j = { .a = a, .b = b, .c = c, .d = d, .op = (int)op };
    w_crypto_run(&j.h);
    return j.h.res;
  }
  WCryptoJob *j __attribute__((cleanup(w_block_end))) = (WCryptoJob *)w_block_new(sizeof(WCryptoJob), w_crypto_run);
  j->op = (int)op;
  j->a = a; j->b = b; j->c = c; j->d = d;
  (void)w_block_keep(&j->h, a); (void)w_block_keep(&j->h, b); (void)w_block_keep(&j->h, c); (void)w_block_keep(&j->h, d);
  j->h.heavy = 1;
  w_block_wait(&j->h);
  return w_block_str(&j->h);
}
/* A QUIC packet protected: buf from `from` on is its header, with the last pl
   bytes the packet number pn, at `at`, its payload, and 16 bytes of room for
   the tag. It is done in place when nobody else holds buf, which then comes
   back as it is, and in a copy otherwise. Empty when it cannot be. */
W_TLS_FN WStr *w_quic_seal(WStr *keys, int64_t pn, int64_t from, int64_t at, int64_t pl, WStr *buf) {
  if (from < 0 || at < from || at > buf->len) return Str_from("", 0);
  WStr *b = w_rc_unique(&buf->rc) ? Str_dup(buf) : Str_from(buf->data, buf->len);
  if (vquic_seal((const unsigned char *)keys->data, (size_t)keys->len, (uint64_t)pn, (unsigned char *)b->data + from, (size_t)(b->len - from), (size_t)(at - from), (int)pl) == 0) return b;
  Str_drop(b);
  return Str_from("", 0);
}
/* The packet in d from `from` to `end` opened, its number at `at`: a byte
   that is 0, its first byte, its number in 8 bytes and its payload; or a byte
   1 when it does not open, or 2 when it is of the other key phase (see
   vquic_open). */
W_TLS_FN WStr *w_quic_open(WStr *keys, WStr *d, int64_t from, int64_t at, int64_t end, int64_t largest, int64_t phase) {
  if (from < 0 || at < from || end < at || end > d->len) return Str_from("\1", 1);
  WStr *s = Str_new(end - from + 10);
  unsigned char *o = (unsigned char *)s->data;
  uint64_t pn = 0; size_t n = 0;
  int r = vquic_open((const unsigned char *)keys->data, (size_t)keys->len, (const unsigned char *)d->data + from, (size_t)(end - from), (size_t)(at - from), largest, (int)phase, o + 1, &pn, o + 10, &n);
  o[0] = (unsigned char)r;
  w_store(s->data + 2, pn, 8, true);
  s->len = r == 0 ? (int64_t)n + 10 : 1;
  s->data[s->len] = 0;
  return s;
}
/* The quic module's runtime helper: the TLS handshakes of the connection
   over a UdpConn, or of those over a UdpListener, told apart by id (see
   limen_tls.h). op 1 starts a client's (a: the host to check the server
   against, b: ALPN in wire form, c: transport parameters) and 2 a server's
   (a: certificate, b: key, c: ALPN); 3 starts the server's handshake id
   (c: transport parameters) and 4 ends it. 5 is a step: a holds the peer's
   messages of the level, and the events come back. 6 ends the wait of a
   recv_within under way, or of the next, as if its time were up, and 7 moves
   a client's socket to the address this machine now has, if that changed
   (then a byte 1 comes back). A status byte is first, 0 for success and 1
   for an error message. */
static WStr *w_status(int bad, const void *p, size_t n) {
  WStr *s = Str_new((int64_t)n + 1);
  s->data[0] = (char)bad;
  if (n) memcpy(s->data + 1, p, n);
  return s;
}
/* datagrams go out whole or not at all (RFC 9000, section 14), and may come
   several at a time */
static void w_udp_whole(WCap *c, int fd) {
  int one = 1;
#ifdef __linux__
  if (!c->train && setsockopt(fd, IPPROTO_UDP, UDP_GRO, &one, sizeof one) == 0) {
    WUdpTrain *t = (WUdpTrain *)w_raw(sizeof *t);
    pthread_mutex_init(&t->mu, NULL);
    t->at = t->len = t->seg = 0;
    __atomic_store_n(&c->train, t, __ATOMIC_RELEASE);
  }
#endif
#if defined(IP_MTU_DISCOVER) && defined(IP_PMTUDISC_PROBE)
  int probe = IP_PMTUDISC_PROBE;
  setsockopt(fd, IPPROTO_IP, IP_MTU_DISCOVER, &probe, sizeof probe);
#elif defined(IP_DONTFRAG)
  setsockopt(fd, IPPROTO_IP, IP_DONTFRAG, &one, sizeof one);
#endif
#ifdef IPV6_DONTFRAG
  setsockopt(fd, IPPROTO_IPV6, IPV6_DONTFRAG, &one, sizeof one);
#endif
  (void)one;
  /* one socket carries every stream, so a burst must fit; the system caps
     what it gives */
  int room = 4 << 20;
  setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &room, sizeof room);
  setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &room, sizeof room);
}
/* This machine left the network the socket was connected from (a laptop that
   changed its Wi-Fi): connect it again, from the address the system would
   take now. 1 when it did, 0 when that is the one it has. */
static int w_udp_move(int fd) {
  union { struct sockaddr a; struct sockaddr_in v4; struct sockaddr_in6 v6; } peer, had, has;
  socklen_t pn = sizeof peer, hn = sizeof had, n = sizeof has;
  if (getpeername(fd, &peer.a, &pn) != 0 || getsockname(fd, &had.a, &hn) != 0) return 0;
  int t = socket(peer.a.sa_family, SOCK_DGRAM, 0);
  if (t < 0) return 0;
  int ok = connect(t, &peer.a, pn) == 0 && getsockname(t, &has.a, &n) == 0 && has.a.sa_family == had.a.sa_family;
  close(t);
  if (!ok) return 0;
  if (had.a.sa_family == AF_INET ? had.v4.sin_addr.s_addr == has.v4.sin_addr.s_addr : memcmp(&had.v6.sin6_addr, &has.v6.sin6_addr, sizeof has.v6.sin6_addr) == 0) return 0;
  struct sockaddr none;
  memset(&none, 0, sizeof none);
  none.sa_family = AF_UNSPEC;
  (void)connect(fd, &none, sizeof none);   /* macOS does it, and calls it an error */
  return connect(fd, &peer.a, pn) == 0;
}
W_RT WStr *w_quic(WCap *s, int64_t op, int64_t id, int64_t level, WStr *a, WStr *b, WStr *c) {
  char err[400] = "";
  bool server = s->kind == CAP_UDP_LISTENER;
  int fd = w_sock_enter(s);
  if (fd < 0) return w_status(1, "socket is closed", 16);
  WStr *r = NULL;
  if (op == 6) {
    __atomic_store_n(&s->poked, 1, __ATOMIC_SEQ_CST);
    w_fd_wake_all(fd);
  } else if (op == 7 && !server) {
    char moved = (char)w_udp_move(fd);
    r = w_status(0, &moved, 1);
  } else if ((op == 1 && !server) || (op == 2 && server)) {
    if (s->tls) snprintf(err, sizeof err, "quic: the socket already has its handshake");
    else if (server) s->tls = vquic_server(a->data, (size_t)a->len, b->data, (size_t)b->len, (const unsigned char *)c->data, (size_t)c->len, err, sizeof err);
    else if (a->len <= 0 || a->len >= 256 || memchr(a->data, 0, (size_t)a->len)) snprintf(err, sizeof err, "quic: no server name to check");
    else {
      char h[256];
      memcpy(h, a->data, (size_t)a->len); h[a->len] = 0;
      s->tls = vquic_client((VTlsClient *)s->client, h, (const unsigned char *)b->data, (size_t)b->len, (const unsigned char *)c->data, (size_t)c->len, err, sizeof err);
    }
    if (!err[0]) w_udp_whole(s, fd);
  } else if (!s->tls) snprintf(err, sizeof err, "quic: the socket has no handshake");
  else if (op == 3 && server) (void)vquic_accept((VQuicServer *)s->tls, id, (const unsigned char *)c->data, (size_t)c->len, err, sizeof err);
  else if (op == 4 && server) vquic_free(vquic_find((VQuicServer *)s->tls, id, 1));
  else if (op == 5) {
    VQuic *q = server ? vquic_find((VQuicServer *)s->tls, id, 0) : (VQuic *)s->tls;
    if (q) {
      vquic_step(q, (int)level, (const unsigned char *)a->data, (size_t)a->len);
      r = w_status(0, q->ev.p, q->ev.n);
    } else snprintf(err, sizeof err, "quic: the connection has no handshake");
  } else snprintf(err, sizeof err, "quic: unknown operation %d", (int)op);
  w_sock_leave(s);
  if (r) return r;
  return err[0] ? w_status(1, err, strlen(err)) : w_status(0, NULL, 0);
}
/* Conn.start_tls(host): a client TLS handshake on a connection that is
   already open, for protocols that start TLS inside plain TCP (Postgres's
   SSLRequest, Redis behind a proxy, SMTP's STARTTLS). The server's
   certificate is checked against host, as in connect_tls. The handshake
   holds both the reading and the writing slot, so no other task's bytes
   can land in the middle of it; a failed handshake closes the
   connection, which can no longer be trusted. */
W_RT WIo Cap_conn_start_tls(WCap *c, WStr *host) {
  int fd = w_sock_enter(c);
  if (fd < 0) return io_err(2, "connection is closed");
  if (c->tls) { w_sock_leave(c); return io_err(2, "tls: the connection already speaks TLS"); }
  if (host->len <= 0 || host->len >= 256 || memchr(host->data, 0, (size_t)host->len)) { w_sock_leave(c); return io_err(2, "tls: start_tls needs the server's host name"); }
  int rh = 0, wh = 0;
  if (!w_sock_claim(&c->reading, &rh) || !w_sock_claim(&c->writing, &wh)) {
    w_sock_unclaim(&c->reading, rh); w_sock_unclaim(&c->writing, wh); w_sock_leave(c);
    return io_err(2, "another task is using this connection");
  }
  char h[256], err[300];
  memcpy(h, host->data, (size_t)host->len); h[host->len] = 0;
  WIo r = io_ok(NULL);
  int cancelled = 0;
  VTls *t = w_mem_tls(vtls_client((VTlsClient *)c->client, fd, h, 1, err, sizeof err), fd);
  if (!t) r = io_err(2, err);
  else {
    c->tls = t;
    for (;;) {
      if (w_sock_closing(c)) { r = io_err(2, "connection is closed"); break; }
      int k = vtls_step(t, VTLS_HANDSHAKE, NULL, 0, err, sizeof err);
      if (k == 0) break;
      if (k == VTLS_ERROR) { r = io_err(w_io_kind_conn(vtls_why()), err); break; }
      int wr = w_wait_fd(fd, k == VTLS_WANT_WRITE);
      if (wr == -2) { cancelled = 1; break; }
      if (wr < 0) { r = io_err(2, "cannot wait on socket"); break; }
    }
  }
  w_sock_unclaim(&c->reading, rh); w_sock_unclaim(&c->writing, wh);
  w_sock_leave(c);
  if (r.kind != 0 || cancelled) Cap_sock_close(c);
  if (cancelled) w_cancel_unwind();
  return r;
}
W_RT WIo Cap_listen_on_tls(WCap *l, WStr *addr, WStr *cert, WStr *key) {
  WIo r = Cap_listen_on(l, addr);
  if (r.kind != 0) return r;
  char err[300];
  w_from_outside();
  SSL_CTX *ctx = vtls_server_ctx(cert->data, (size_t)cert->len, key->data, (size_t)key->len, (const unsigned char *)l->alpn, (size_t)l->nalpn, err, sizeof err);
  WCap *c = (WCap *)r.ptr;
  if (ctx && !vtls_now_add(ctx)) { SSL_CTX_free(ctx); ctx = NULL; snprintf(err, sizeof err, "tls: out of memory"); }
  if (!ctx) { Cap_sock_close(c); Cap_drop(c); return io_err(2, err); }
  c->tls = ctx;
  return r;
}
/* Listener.replace_certificate(cert, key): connections accepted from now on
   get this certificate, on every socket of the listener. */
W_RT WIo Cap_listener_replace(WCap *l, WStr *cert, WStr *key) {
  char err[300];
  if (!l->tls) return io_err(2, "tls: the listener does not speak TLS");
  /* the protocols it offers stay as they were */
  VTlsAlpn *a = vtls_alpn_index < 0 ? NULL : (VTlsAlpn *)SSL_CTX_get_ex_data((SSL_CTX *)l->tls, vtls_alpn_index);
  w_from_outside();
  SSL_CTX *ctx = vtls_server_ctx(cert->data, (size_t)cert->len, key->data, (size_t)key->len, a ? a->data : NULL, a ? a->len : 0, err, sizeof err);
  if (!ctx) return io_err(2, err);
  vtls_now_set((SSL_CTX *)l->tls, ctx);
  return io_ok(NULL);
}
/* Listener.replace_certificates(all): the same with several, each one text
   of a certificate, its chain and its key. A connection gets the first that
   is for the name its client asks for, or else the first of all. */
W_RT WIo Cap_listener_replace_all(WCap *l, L_Str *all) {
  char err[300], why[400];
  if (!l->tls) return io_err(2, "tls: the listener does not speak TLS");
  if (all->len == 0) return io_err(2, "tls: no certificate");
  VTlsAlpn *a = vtls_alpn_index < 0 ? NULL : (VTlsAlpn *)SSL_CTX_get_ex_data((SSL_CTX *)l->tls, vtls_alpn_index);
  VTlsNames *others = (VTlsNames *)w_raw(sizeof *others + (size_t)all->len * sizeof(SSL_CTX *));
  others->n = 0;
  SSL_CTX *first = NULL;
  for (int64_t i = 0; i < all->len; i++) {
    WStr *t = all->data[i];
    w_from_outside();
    SSL_CTX *c = vtls_server_ctx(t->data, (size_t)t->len, t->data, (size_t)t->len, a ? a->data : NULL, a ? a->len : 0, err, sizeof err);
    if (!c) {
      if (first) SSL_CTX_free(first);
      vtls_names_drop(others);
      if (all->len == 1) return io_err(2, err);
      snprintf(why, sizeof why, "%s (certificate %lld)", err, (long long)i + 1);
      return io_err(2, why);
    }
    if (first) others->c[others->n++] = c; else first = c;
  }
  if (!vtls_names_add(first, others)) { SSL_CTX_free(first); return io_err(2, "tls: out of memory"); }
  vtls_now_set((SSL_CTX *)l->tls, first);
  return io_ok(NULL);
}
#else
#define W_NO_TLS "tls: this program was built without TLS (OpenSSL was not found when it was compiled)"
W_RT void w_tls_release(WCap *c) { c->tls = NULL; }
/* without TLS no Net gets a client context */
W_RT void *w_tls_client_dup(void *v) { return v; }
W_RT void *w_tls_server_dup(void *v) { return v; }
W_RT void w_tls_client_drop(void *v) { (void)v; }
W_RT WIo Cap_net_trusting(WCap *n, WStr *pem) {
  (void)pem;
  if (w_revoked(n)) return io_err(1, "net: revoked");
  return io_err(2, W_NO_TLS);
}
W_RT WIo Cap_net_presenting(WCap *n, WStr *cert, WStr *key) {
  (void)cert; (void)key;
  if (w_revoked(n)) return io_err(1, "net: revoked");
  return io_err(2, W_NO_TLS);
}
W_RT WIo Cap_net_offering(WCap *n, L_Str *protos) {
  (void)protos;
  if (w_revoked(n)) return io_err(1, "net: revoked");
  return io_err(2, W_NO_TLS);
}
W_RT WStr *Cap_conn_protocol(WCap *c) { (void)c; return Str_from("", 0); }
W_RT void w_tls_close_notify(WCap *c) { (void)c; }
W_RT bool w_tls_holds(WCap *c) { (void)c; return false; }
W_RT bool w_tls_drained(WCap *c) { (void)c; return false; }
W_RT int w_tls_step(WCap *c, int wr, char *buf, size_t n, int *dir, char *err, size_t en) {
  (void)c; (void)wr; (void)buf; (void)n; (void)dir; snprintf(err, en, W_NO_TLS); return -2;
}
W_RT int w_tls_accept(WCap *l, WCap *conn, WIo *r) { (void)l; (void)conn; (void)r; return 1; }
W_RT WIo w_net_connect_tls(WCap *n, WStr *addr, int offer) {
  (void)offer;
  if (w_revoked(n)) return io_err(1, "net: revoked");
  char h[256]; int port;
  if (!w_parse_addr(addr, h, sizeof h, &port)) return io_err(2, "address must be HOST:PORT");
  if (!net_permits(n, h, port)) { char m[400]; snprintf(m, sizeof m, "net: %s:%d is not granted", h, port); return io_err(1, m); }
  return io_err(2, W_NO_TLS);
}
W_RT WIo Cap_net_connect_tls(WCap *n, WStr *addr) { return w_net_connect_tls(n, addr, 1); }
W_RT WIo Cap_conn_start_tls(WCap *c, WStr *host) { (void)c; (void)host; return io_err(2, W_NO_TLS); }
W_RT WStr *w_crypto(int64_t op, WStr *a, WStr *b, WStr *c, WStr *d) {
  (void)op; (void)a; (void)b; (void)c; (void)d;
  const char *m = "crypto: this program was built without OpenSSL";
  WStr *s = Str_new((int64_t)strlen(m) + 1); s->data[0] = 1; memcpy(s->data + 1, m, strlen(m)); return s;
}
W_RT WStr *w_quic_seal(WStr *keys, int64_t pn, int64_t from, int64_t at, int64_t pl, WStr *buf) {
  (void)keys; (void)pn; (void)from; (void)at; (void)pl; (void)buf; return Str_from("", 0);
}
W_RT WStr *w_quic_open(WStr *keys, WStr *d, int64_t from, int64_t at, int64_t end, int64_t largest, int64_t phase) {
  (void)keys; (void)d; (void)from; (void)at; (void)end; (void)largest; (void)phase; return Str_from("\1", 1);
}
W_RT WStr *w_quic(WCap *u, int64_t op, int64_t id, int64_t level, WStr *a, WStr *b, WStr *c) {
  (void)u; (void)op; (void)id; (void)level; (void)a; (void)b; (void)c;
  const char *m = "quic: this program was built without OpenSSL";
  WStr *s = Str_new((int64_t)strlen(m) + 1); s->data[0] = 1; memcpy(s->data + 1, m, strlen(m)); return s;
}
W_RT WIo Cap_listener_replace(WCap *l, WStr *cert, WStr *key) { (void)l; (void)cert; (void)key; return io_err(2, W_NO_TLS); }
W_RT WIo Cap_listener_replace_all(WCap *l, L_Str *all) { (void)l; (void)all; return io_err(2, W_NO_TLS); }
W_RT WIo Cap_listen_on_tls(WCap *l, WStr *addr, WStr *cert, WStr *key) {
  (void)cert; (void)key;
  if (w_revoked(l)) return io_err(1, "listen: revoked");
  char h[256]; int port;
  if (!w_parse_addr(addr, h, sizeof h, &port)) return io_err(2, "address must be HOST:PORT");
  if (!net_permits(l, h, port)) { char m[400]; snprintf(m, sizeof m, "listen: %s:%d is not granted", h, port); return io_err(1, m); }
  return io_err(2, W_NO_TLS);
}
#endif
WChan *w_in_lock;
char *w_in_buf;
int64_t w_in_len, w_in_cap;
int w_in_eof, w_in_direct;
pthread_once_t w_in_once = PTHREAD_ONCE_INIT;
W_RT void w_in_init(void) {
  /* built by hand, not counted by the leak check: it lives as long as the program */
  WChan *c = (WChan *)w_raw(sizeof(WChan));
  memset(c, 0, sizeof *c);
  c->cap = 1; c->esz = sizeof(int64_t); c->buf = (char *)w_raw(sizeof(int64_t)); c->len = 1;
  memset(c->buf, 0, sizeof(int64_t));
  pthread_mutex_init(&c->mu, NULL);
  w_in_lock = c;
  struct stat st;
  w_in_direct = fstat(0, &st) == 0 && S_ISREG(st.st_mode);
}
W_RT void w_in_acquire(void) {
  pthread_once(&w_in_once, w_in_init);
  int64_t tok;
  w_chan_recv(w_in_lock, &tok);   /* cancellable, before anything is held */
}
W_RT void w_in_release(void) { int64_t tok = 0; w_chan_send(w_in_lock, &tok, "stdin"); }
/* Read more input into the buffer. Returns 1, 0 at the end of input, or -2
   if the task was cancelled while it waited. */
W_RT int w_in_fill(void) {
  char *tmp = (char *)w_raw(65536);
  for (;;) {
    if (!w_in_direct) {
      struct pollfd p = { 0, POLLIN, 0 };
      int r = poll(&p, 1, 0);
      if (r < 0 && errno == EINTR) continue;
      if (r == 0) {
        int wr = w_wait_fd(0, 0);
        if (wr == -2) { free(tmp); return -2; }
        if (wr < 0) w_in_direct = 1;
        continue;
      }
      if (r < 0 || (p.revents & POLLNVAL)) w_in_direct = 1;
    }
    if (w_in_direct) fflush(stdout); /* a prompt shows before a read that blocks */
    ssize_t n = read(0, tmp, 65536);
    if (n < 0 && errno == EINTR) continue;
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {   /* inherited a non-blocking stdin */
      struct pollfd p = { 0, POLLIN, 0 };
      if (w_in_direct) poll(&p, 1, -1);
      else { int wr = w_wait_fd(0, 0); if (wr == -2) { free(tmp); return -2; } if (wr < 0) w_in_direct = 1; }
      continue;
    }
    if (n <= 0) { free(tmp); w_in_eof = 1; return 0; }
    if (w_in_len + n > w_in_cap) {
      while (w_in_len + n > w_in_cap) w_in_cap = w_in_cap ? w_in_cap * 2 : 65536;
      w_in_buf = (char *)w_realloc(w_in_buf, (size_t)w_in_cap);
    }
    memcpy(w_in_buf + w_in_len, tmp, (size_t)n);
    w_in_len += n;
    free(tmp);
    return 1;
  }
}
#endif /* !LIMEN_ONE */
W_RT void w_in_consume(int64_t n) { memmove(w_in_buf, w_in_buf + n, (size_t)(w_in_len - n)); w_in_len -= n; }
W_RT WStr *Cap_stdin_line(bool *ok) {
  w_out_unhold();
  w_in_acquire();
  int64_t from = 0;
  for (;;) {
    char *nl = w_in_len > from ? (char *)memchr(w_in_buf + from, '\n', (size_t)(w_in_len - from)) : NULL;
    if (nl || w_in_eof) {
      int64_t end = nl ? nl - w_in_buf : w_in_len;
      if (!nl && end == 0) { w_in_release(); *ok = false; return NULL; }
      int64_t n = end;
      if (n > 0 && w_in_buf[n - 1] == '\r') n--;
      WStr *s = Str_from(w_in_buf, n);
      w_in_consume(nl ? end + 1 : end);
      w_in_release();
      *ok = true;
      return s;
    }
    from = w_in_len;
    if (w_in_fill() == -2) { w_in_release(); w_cancel_unwind(); }
  }
}
/* The next n bytes of input, or what is left at its end; nothing when n is
   0 or less. */
W_RT WStr *Cap_stdin_read(int64_t n) {
  w_out_unhold();
  if (n <= 0) return Str_from("", 0);
  w_in_acquire();
  while (w_in_len < n && !w_in_eof) if (w_in_fill() == -2) { w_in_release(); w_cancel_unwind(); }
  int64_t k = w_in_len < n ? w_in_len : n;
  WStr *s = Str_from(w_in_buf ? w_in_buf : "", k);
  w_in_consume(k);
  w_in_release();
  return s;
}
/* Whether a read would not wait: input is buffered or waiting to be read, or
   it has ended. Under WebAssembly there is no way to ask, and it says yes. */
W_RT bool Cap_stdin_ready(void) {
  w_in_acquire();
  bool r = w_in_len > 0 || w_in_eof;
#ifndef LIMEN_ONE
  if (!r) {
    struct pollfd p = { 0, POLLIN, 0 };
    int k;
    do k = poll(&p, 1, 0); while (k < 0 && errno == EINTR);
    r = k != 0;
  }
#else
  r = true;
#endif
  w_in_release();
  return r;
}
W_RT WStr *Cap_stdin_all(void) {
  w_out_unhold();
  w_in_acquire();
  while (!w_in_eof) if (w_in_fill() == -2) { w_in_release(); w_cancel_unwind(); }
  WStr *s = Str_from(w_in_buf ? w_in_buf : "", w_in_len);
  w_in_len = 0;
  w_in_release();
  return s;
}
W_RT bool Cap_foreign_allows(WCap *x, WStr *lib_s) {
  if (memchr(lib_s->data, 0, (size_t)lib_s->len) || w_revoked(x)) return false;
  for (int i = 0; i < x->nhosts; i++)
    if (strcmp(x->hosts[i], "*") == 0 || ((size_t)lib_s->len == strlen(x->hosts[i]) && memcmp(x->hosts[i], lib_s->data, (size_t)lib_s->len) == 0)) return true;
  return false;
}
W_RT WCap *Cap_foreign_only(WCap *x, WStr *lib_s) {
  char *lib = w_strndup(lib_s->data, (size_t)lib_s->len);
  bool covered;
  if (strcmp(lib, "*") == 0) { covered = false; for (int i = 0; i < x->nhosts; i++) if (strcmp(x->hosts[i], "*") == 0) covered = true; }
  else covered = Cap_foreign_allows(x, lib_s);
  WCap *c = cap_new(CAP_FOREIGN);
  w_rv_inherit(c, x);
  c->hosts = (char **)w_raw(sizeof(char *));
  if (covered) { c->hosts[0] = lib; c->nhosts = 1; } else free(lib);
  return c;
}
W_RT void w_foreign_check(WCap *x, const char *lib, const char *where) {
  if (w_revoked(x)) w_panic_c("foreign: revoked", where);
  for (int i = 0; i < x->nhosts; i++) if (strcmp(x->hosts[i], "*") == 0 || strcmp(x->hosts[i], lib) == 0) return;
  char msg[512];
  snprintf(msg, sizeof msg, "foreign: library `%s` is not granted (grant it with --grant foreign=%s)", lib, lib);
  w_panic_c(msg, where);
}
W_RT WStr *w_ffi_str(const char *p) { return p ? Str_from(p, (int64_t)strlen(p)) : Str_new(0); }
/* Kept callbacks (`Kept[fn(...)]`): C may keep the function pointer it was
   given and call it at any time, from any thread. The pointer is one of
   W_KEPT trampolines the program has for that C signature, and its number
   is a slot here holding the channel it was made from; each call builds
   the value and sends it with w_kept_send. A slot stays taken for the rest
   of the program (C may still hold the pointer), so the same channel always
   gets the same slot, and a program has W_KEPT channels at most. */
WChan *w_kept_ch[W_KEPT];
pthread_mutex_t w_kept_mu = PTHREAD_MUTEX_INITIALIZER;
W_RT int64_t w_kept_slot(WChan *c, const char *where) {
  pthread_mutex_lock(&w_kept_mu);
  for (int i = 0; i < W_KEPT; i++)
    if (w_kept_ch[i] == c) { pthread_mutex_unlock(&w_kept_mu); return i; }
  for (int i = 0; i < W_KEPT; i++)
    if (!w_kept_ch[i]) {
      Chan_share(c);
      w_kept_ch[i] = Chan_dup(c);
      /* C may send at any time, so a task waiting on it is not deadlocked */
      __atomic_fetch_add(&w_io_waiters, 1, __ATOMIC_SEQ_CST);
      pthread_mutex_unlock(&w_kept_mu);
      return i;
    }
  pthread_mutex_unlock(&w_kept_mu);
  char msg[160];
  snprintf(msg, sizeof msg, "foreign: C keeps %d channels already, the most a program can give it", W_KEPT);
  w_panic_c(msg, where);
}
/* Send [v] (owned) on slot [i]'s channel from wherever C called: never
   waits, since the caller may be a thread that is not a task. A waiting
   receiver gets it at once; otherwise it is queued, the channel growing
   when full. On a closed channel, or once the program is ending, it is
   dropped. */
W_RT void w_kept_send(int64_t i, void *v) {
  pthread_mutex_lock(&w_kept_mu);
  WChan *c = w_kept_ch[i];
  if (c) Chan_dup(c);
  pthread_mutex_unlock(&w_kept_mu);
  if (!c) return;
  if (c->eshare) c->eshare(v);
  w_mu_lock(&c->mu);
  if (c->closed) {
    pthread_mutex_unlock(&c->mu);
    if (c->edrop) c->edrop(v);
    Chan_drop(c);
    return;
  }
  WChWait *r = w_chq_pop_live(&c->rq, &c->rq_t);
  if (r) {
    memcpy(r->val, v, c->esz); r->ok = 1;
    pthread_mutex_unlock(&c->mu);
    w_ch_wake(r);
    Chan_drop(c);
    return;
  }
  if (c->len == c->cap) {
    int64_t cap = c->cap ? c->cap * 2 : 16;
    char *buf = (char *)w_raw(w_bytes(cap, c->esz));
    for (int64_t k = 0; k < c->len; k++) memcpy(buf + k * c->esz, c->buf + ((c->head + k) % c->cap) * c->esz, c->esz);
    free(c->buf);
    c->buf = buf; c->cap = cap; c->head = 0;
  }
  memcpy(c->buf + ((c->head + c->len) % c->cap) * c->esz, v, c->esz);
  c->len++;
  pthread_mutex_unlock(&c->mu);
  Chan_drop(c);
}
/* The program is ending: let go of the kept channels (a late call from C
   finds its slot empty and is dropped). */
W_RT void w_kept_release(void) {
  pthread_mutex_lock(&w_kept_mu);
  for (int i = 0; i < W_KEPT; i++)
    if (w_kept_ch[i]) { Chan_drop(w_kept_ch[i]); w_kept_ch[i] = NULL; }
  pthread_mutex_unlock(&w_kept_mu);
}
pthread_mutex_t w_bl_mu = PTHREAD_MUTEX_INITIALIZER;
pthread_cond_t w_bl_cv = PTHREAD_COND_INITIALIZER;
WBlock *w_bl_head, *w_bl_tail;
int w_bl_threads, w_bl_idle, w_bl_spinning, w_bl_max;
W_RT int64_t w_real_ns(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}
W_RT void *w_block_new(size_t n, void (*run)(WBlock *)) {
  WBlock *b = (WBlock *)calloc(1, n);
  if (!b) w_oom();
  b->run = run;
  return b;
}
W_RT const void *w_block_keep(WBlock *b, WStr *s) {
  Str_share(s);
  b->keep[b->nkeep++] = Str_dup(s);
  return s->data;
}
W_RT void w_block_free(WBlock *b) {
  for (int i = 0; i < b->nkeep; i++) Str_drop(b->keep[i]);
  if (b->res) Str_drop(b->res);
  free(b);
}
/* Calls that a cancelled task left to the pool and that have not returned. */
static int w_bl_left;
/* The job's variable goes out of scope, normally or unwinding (generated
   code declares it with this cleanup): freed, unless a cancelled task leaves
   it while C still runs it, in which case the pool frees it when C returns.
   That hand-over is decided here, as the task's last use of the job: once
   state says abandoned, the pool thread may free it at any moment. pooled
   is only ever set and read by the task, so it needs no lock. */
W_RT void w_block_end(void *p) {
  WBlock *b = *(WBlock **)p;
  if (!b) return;
  if (b->pooled) {
    pthread_mutex_lock(&w_bl_mu);
    int running = b->state == 0;
    if (running) { b->state = 2; w_bl_left++; }
    pthread_mutex_unlock(&w_bl_mu);
    if (running) return;
  }
  w_block_free(b);
}
/* The Str result, now the task's (on its boundary's list, like anything it allocates). */
W_RT WStr *w_block_str(WBlock *b) {
  WStr *s = b->res;
  b->res = NULL;
  WCatch **slot = w_catch_slot();
  WHdr *h = (WHdr *)s - 1;
  /* a call that ran here rather than on the pool allocated it on the list */
  if (slot && *slot && !h->prev) w_hdr_link(&(*slot)->objs, h);
  return s;
}
#ifndef LIMEN_ONE /* the blocking-call pool: the WebAssembly build has its own (end of this file) */
/* For the leak check at the end of the program: what a call was lent lives
   until C returns, and that is no leak, so give the calls left behind time
   to end. Not for ever: one may never return. */
W_RT void w_bl_settle(void) {
  int64_t until = w_real_ns() + (int64_t)30 * 1000000000;
  for (;;) {
    pthread_mutex_lock(&w_bl_mu);
    int left = w_bl_left;
    pthread_mutex_unlock(&w_bl_mu);
    if (!left || w_real_ns() > until) return;
    struct timespec t = { 0, 1000000 };
    nanosleep(&t, NULL);
  }
}
static void w_bl_next_heavy(void);
W_RT void *w_bl_thread(void *arg) {
  (void)arg;
#ifdef W_INSPECT
  w_stk_get();   /* among the threads whose CPU time is watched */
#endif
  pthread_mutex_lock(&w_bl_mu);
  for (;;) {
    if (!w_bl_head) {
      /* watch the queue for a while before sleeping */
      w_bl_spinning++;
      pthread_mutex_unlock(&w_bl_mu);
      int64_t until = w_real_ns() + W_BL_SPIN_NS;
      for (int i = 1; !__atomic_load_n(&w_bl_head, __ATOMIC_ACQUIRE); i++) {
        w_cpu_relax();
        if ((i & 63) == 0 && w_real_ns() > until) break;
      }
      pthread_mutex_lock(&w_bl_mu);
      w_bl_spinning--;
    }
    while (!w_bl_head) { w_bl_idle++; pthread_cond_wait(&w_bl_cv, &w_bl_mu); w_bl_idle--; }
    WBlock *b = w_bl_head;
    __atomic_store_n(&w_bl_head, b->next, __ATOMIC_RELAXED);
    if (!w_bl_head) w_bl_tail = NULL;
    int heavy = b->heavy, wanted = b->state == 0;
    pthread_mutex_unlock(&w_bl_mu);
    if (wanted) b->run(b);   /* a task may have been cancelled before its turn came */
    pthread_mutex_lock(&w_bl_mu);
    if (heavy) w_bl_next_heavy();
    if (b->state == 2) { pthread_mutex_unlock(&w_bl_mu); w_block_free(b); pthread_mutex_lock(&w_bl_mu); w_bl_left--; continue; }
    b->state = 1;
    WFiber *f = b->f;
    int claimed = w_tok_claim(&b->tok, 0);
    pthread_mutex_unlock(&w_bl_mu);
    if (claimed) w_wake(f);
    pthread_mutex_lock(&w_bl_mu);
  }
  return NULL;
}
/* Give the job to a thread of the pool (with w_bl_mu held). */
static void w_bl_put(WBlock *b) {
  if (!w_bl_max) {
    const char *e = getenv("LIMEN_BLOCKING_THREADS");
    w_bl_max = e && atoi(e) > 0 ? atoi(e) : 64;
  }
  b->next = NULL;
  if (w_bl_tail) w_bl_tail->next = b; else __atomic_store_n(&w_bl_head, b, __ATOMIC_RELEASE);
  w_bl_tail = b;
  if (w_bl_spinning > 0) { /* a watching thread takes it */ }
  else if (w_bl_idle > 0) pthread_cond_signal(&w_bl_cv);
  else if (w_bl_threads < w_bl_max) {
    pthread_t th; pthread_attr_t at;
    pthread_attr_init(&at);
    pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&at, (size_t)4 << 20);   /* C libraries expect a thread's usual stack */
    if (pthread_create(&th, &at, w_bl_thread, NULL) == 0) w_bl_threads++;
    else if (w_bl_threads == 0) w_fatal_c("cannot start a thread for a blocking C call", "?");
    pthread_attr_destroy(&at);
  }
}
/* Heavy jobs (scrypt, for passwords) take a core and tens of megabytes each,
   so only as many run at once as the program has cores. The rest wait here,
   not on threads of the pool, which other calls need. */
static WBlock *w_bl_held, *w_bl_held_tail;
static int w_bl_heavy, w_bl_heavy_max;
/* A heavy job has ended: the next one's turn (with w_bl_mu held). */
static void w_bl_next_heavy(void) {
  WBlock *b = w_bl_held;
  if (!b) { w_bl_heavy--; return; }
  w_bl_held = b->next;
  if (!w_bl_held) w_bl_held_tail = NULL;
  w_bl_put(b);
}
/* Hand the job to the pool (with w_bl_mu held). */
W_RT void w_bl_submit(WBlock *b) {
  b->pooled = 1;
  if (b->heavy) {
    if (!w_bl_heavy_max) {
      const char *e = getenv("LIMEN_THREADS");
      long n = e && atol(e) > 0 ? atol(e) : w_cpu_count();
      w_bl_heavy_max = n < 1 ? 1 : n > 1024 ? 1024 : (int)n;
    }
    if (w_bl_heavy >= w_bl_heavy_max) {
      b->next = NULL;
      if (w_bl_held_tail) w_bl_held_tail->next = b; else w_bl_held = b;
      w_bl_held_tail = b;
      return;
    }
    w_bl_heavy++;
  }
  w_bl_put(b);
}
/* Run the job on the pool and wait for it. A cancelled task abandons it and
   unwinds; the job is then the pool's to free. */
W_RT void w_block_wait(WBlock *b) {
  WFiber *f = w_current();
  /* in a callback from C the task cannot park (C's frames are on its
     stack): the call runs here, as C is already blocking this thread */
  if (f->in_cb || w_ord_on) { b->run(b); return; }
  int cancellable = !f->unwinding;
  b->f = f;
  pthread_mutex_lock(&w_bl_mu);
  if (cancellable) {
    if (!w_wait_begin(&b->tok)) { pthread_mutex_unlock(&w_bl_mu); w_cancel_unwind(); }
  } else {
    b->tok.done = 0; b->tok.fired = -1;
    w_prepare_park();
  }
  w_bl_submit(b);
  __atomic_fetch_add(&w_io_waiters, 1, __ATOMIC_SEQ_CST);   /* the pool will wake it: not a deadlock */
  pthread_mutex_unlock(&w_bl_mu);
  /* Watch for the call's end before parking. A waker (the pool thread, or
     the canceller) leaves the fiber W_NOTIFIED as the last thing it does to
     it, so once that shows, nothing touches the fiber any more and it goes
     on without parking. */
  int64_t until = w_real_ns() + W_BL_SPIN_NS;
  int quick = 0;
  for (int i = 1;; i++) {
    if (__atomic_load_n(&f->park_state, __ATOMIC_ACQUIRE) == W_NOTIFIED) {
      __atomic_store_n(&f->park_state, W_RUNNING, __ATOMIC_RELEASE);
      quick = 1;
      break;
    }
    w_cpu_relax();
    if ((i & 63) == 0 && w_real_ns() > until) break;
  }
  if (!quick) w_park_now(W_FOR_CALL);
  __atomic_fetch_sub(&w_io_waiters, 1, __ATOMIC_SEQ_CST);
  if (cancellable) w_wait_end();
  /* cancelled: the job stays pooled and w_block_end, as the task unwinds,
     either frees it (C has returned) or leaves it to the pool */
  if (w_tok_fired(&b->tok) == W_CANCEL) {
    /* a call that can be told to stop is told, and waited for (not
       cancellably), so it never outlives the task: what it was lent and
       what it works on (an SQL connection) are then never used after the
       task let go */
    if (b->stoppable) {
      pthread_mutex_lock(&w_bl_mu);
      if (b->state == 0) {
        __atomic_store_n(&b->stop, 1, __ATOMIC_RELEASE);
        b->tok.done = 0; b->tok.fired = -1;
        w_prepare_park();
        __atomic_fetch_add(&w_io_waiters, 1, __ATOMIC_SEQ_CST);
        pthread_mutex_unlock(&w_bl_mu);
        w_park_now(W_FOR_CALL);
        __atomic_fetch_sub(&w_io_waiters, 1, __ATOMIC_SEQ_CST);
      } else pthread_mutex_unlock(&w_bl_mu);
    }
    w_cancel_unwind();
  }
  b->pooled = 0;
}
#endif /* !LIMEN_ONE */
/* ---------- SQL statements ----------
   The std sql module runs each statement as one blocking call
   (limen_sql_run): w_sql_core (limen_sql.h) on the pool, with the SQLite
   functions the generated code passes in. A cancelled task stops the
   statement and waits for it. */
typedef struct { WBlock h; void *api[W_SQL_NAPI]; void *db; const char *text, *params; int64_t tlen, plen; int mode; } WSqlJob;
static void w_sql_job_run(WBlock *b) {
  WSqlJob *j = (WSqlJob *)b;
  WSqlBuf o = { 0 };
  w_sql_core(j->api, j->db, j->text, j->tlen, j->params, j->plen, j->mode, &b->stop, &o);
  b->res = Str_from(o.p, o.len);
  free(o.p);
}
W_RT WStr *w_sql_run(const void *const *api, int64_t db, WStr *text, WStr *params, int64_t mode) {
  WSqlJob *j __attribute__((cleanup(w_block_end))) = (WSqlJob *)w_block_new(sizeof(WSqlJob), w_sql_job_run);
  memcpy(j->api, api, sizeof j->api);
  j->db = (void *)(intptr_t)db;
  j->text = text->data; j->tlen = text->len;
  j->params = params->data; j->plen = params->len;
  j->mode = (int)mode;
  j->h.stoppable = 1;
  w_block_wait(&j->h);
  return w_block_str(&j->h);
}
/* Opening a database (limen_sql_open): w_sql_open_core (limen_sql.h) walks
   from the granted directory to it and opens it, on the calling thread, as
   the module's sqlite3_open_v2 did. */
W_RT WStr *w_sql_open(const void *const *api, WStr *root, WStr *name, int64_t flags) {
  char *r = (char *)malloc((size_t)root->len + 1), *n = (char *)malloc((size_t)name->len + 1);
  if (!r || !n) { fputs("panic: out of memory\n", stderr); exit(1); }
  memcpy(r, root->data, (size_t)root->len); r[root->len] = 0;
  memcpy(n, name->data, (size_t)name->len); n[name->len] = 0;
  WSqlBuf o = { 0 };
  w_sql_open_core(api, w_fs_top(r), r, n, (size_t)name->len, (int)flags, &o);
  free(r); free(n);
  WStr *s = Str_from(o.p, o.len);
  free(o.p);
  return s;
}
/* The int64 or double at byte `at` of Bytes (the machine's order), and a
   Float's bits: for the sql module's results and parameters. */
W_RT int64_t w_bytes_int(WStr *b, int64_t at, const char *where) {
  if (at < 0 || at > b->len - 8) w_panic_c("limen_bytes_int: no 8 bytes there", where);
  int64_t v;
  memcpy(&v, b->data + at, 8);
  return v;
}
W_RT double w_bytes_float(WStr *b, int64_t at, const char *where) {
  if (at < 0 || at > b->len - 8) w_panic_c("limen_bytes_float: no 8 bytes there", where);
  double v;
  memcpy(&v, b->data + at, 8);
  return v;
}
W_RT int64_t w_float_bits(double x) { int64_t v; memcpy(&v, &x, 8); return v; }
#ifdef __SIZEOF_INT128__
W_RT int64_t w_float_digits(double x) { int e; return x > 0 && x <= DBL_MAX ? lc_float_digits(x, &e) : -1; }
W_RT int64_t w_float_exponent(double x) { int e = 0; if (x > 0 && x <= DBL_MAX) lc_float_digits(x, &e); return e; }
#else
W_RT int64_t w_float_digits(double x) { (void)x; return -1; }
W_RT int64_t w_float_exponent(double x) { (void)x; return 0; }
#endif
W_RT double w_float_from_bits(int64_t n) { double v; memcpy(&v, &n, 8); return v; }

/* ---------- registers ----------
   A test's `u: virtual Uart` is a region of addresses that no other device
   has. Each register in use there keeps the value it holds, what a test fed
   it for the next reads, and every value written to it. A microcontroller
   has real ones (limen_rt.h), and these only in a test. */
#ifdef W_VIRTUAL_DEVICES
typedef struct WReg {
  uint32_t at, value;
  uint32_t *fed, *wrote;
  size_t fed_n, fed_at, fed_cap, wrote_n, wrote_cap;
  struct WReg *next;
} WReg;
static WReg *w_regs[1024];
static uint32_t w_mmio_next = W_VIRTUAL_AT;
static pthread_mutex_t w_mmio_mu = PTHREAD_MUTEX_INITIALIZER;
#define W_REGION 0x100000u   /* each virtual device has 1 MB */

static WReg *w_reg(uint32_t at) {
  WReg **p = &w_regs[(at >> 2 ^ at >> 20) % 1024];
  for (WReg *r = *p; r; r = r->next) if (r->at == at) return r;
  WReg *r = calloc(1, sizeof *r);
  if (!r) w_oom();
  r->at = at; r->next = *p;
  return *p = r;
}
static void w_reg_push(uint32_t **p, size_t *n, size_t *cap, uint32_t v) {
  if (*n == *cap) {
    *cap = *cap ? *cap * 2 : 8;
    *p = realloc(*p, *cap * sizeof **p);
    if (!*p) w_oom();
  }
  (*p)[(*n)++] = v;
}
W_RT uint32_t w_mmio_virtual(void) {
  pthread_mutex_lock(&w_mmio_mu);
  uint32_t at = w_mmio_next;
  w_mmio_next += W_REGION;
  pthread_mutex_unlock(&w_mmio_mu);
  return at;
}
#ifndef LIMEN_BOARD
/* An address for a buffer, which nothing here can reach: a test sees it
   written to a register. */
W_RT uint32_t w_mmio_buffer(char *p) {
  static uint32_t next = 0x20000000u;
  (void)p;
  pthread_mutex_lock(&w_mmio_mu);
  uint32_t at = next;
  next = 0x20000000u + (next + 0x1000u) % 0x10000000u;
  pthread_mutex_unlock(&w_mmio_mu);
  return at;
}
#endif
W_RT uint32_t w_virtual_load(uint32_t at) {
  pthread_mutex_lock(&w_mmio_mu);
  WReg *r = w_reg(at);
  if (r->fed_at < r->fed_n) r->value = r->fed[r->fed_at++];
  uint32_t v = r->value;
  pthread_mutex_unlock(&w_mmio_mu);
  return v;
}
W_RT void w_virtual_store(uint32_t at, uint32_t v) {
  pthread_mutex_lock(&w_mmio_mu);
  WReg *r = w_reg(at);
  r->value = v;
  w_reg_push(&r->wrote, &r->wrote_n, &r->wrote_cap, v);
  pthread_mutex_unlock(&w_mmio_mu);
}
W_RT void w_mmio_feed(uint32_t at, uint32_t v, const char *where) {
  (void)where;
  pthread_mutex_lock(&w_mmio_mu);
  WReg *r = w_reg(at);
  w_reg_push(&r->fed, &r->fed_n, &r->fed_cap, v);
  pthread_mutex_unlock(&w_mmio_mu);
}
/* The values written to a register, four bytes each, the lowest first. */
W_RT WStr *w_mmio_writes(uint32_t at, const char *where) {
  (void)where;
  pthread_mutex_lock(&w_mmio_mu);
  WReg *r = w_reg(at);
  char *p = malloc(r->wrote_n * 4 + 1);
  if (!p) w_oom();
  for (size_t i = 0; i < r->wrote_n; i++)
    for (int k = 0; k < 4; k++) p[i * 4 + (size_t)k] = (char)(r->wrote[i] >> (8 * k));
  WStr *s = Str_from(p, (int64_t)r->wrote_n * 4);
  pthread_mutex_unlock(&w_mmio_mu);
  free(p);
  return s;
}
#else
W_RT uint32_t w_mmio_virtual(void) { return 0; }
W_RT void w_mmio_feed(uint32_t at, uint32_t v, const char *where) {
  (void)at; (void)v;
  w_panic_c("only a test's virtual device can be fed", where);
}
W_RT WStr *w_mmio_writes(uint32_t at, const char *where) {
  (void)at;
  w_panic_c("only a test's virtual device keeps what is written to it", where);
}
#endif

/* ---------- interrupts ----------
   A task that waits for one (`irq.wait()`) turns it on; when it comes it is
   turned off again, since the device goes on asking until the task has
   dealt with it, and the task runs. A handler (`irq.handle(|| ...)`) runs in
   the interrupt itself, between two instructions of whatever it stopped:
   the compiler has checked that it takes no memory and waits for nothing
   (selfhost/handlers.lmn). On a computer both are a test's, whose
   interrupts come when it says so (`irq.raise()`). One that comes while
   nothing listens is kept, as the processor keeps it. */
typedef struct WIrq {
  WClo *run;                 /* its handler */
  WFiber *f; WSel *tok;      /* or the task that waits for it */
  uint32_t at;               /* a virtual one's */
  bool came;
  struct WIrq *next;
} WIrq;
#ifdef LIMEN_BOARD
int w_irq_on;                /* the chip's own with a handler or a task: they can still wake one */
static WIrq w_irqs[LIMEN_BOARD_IRQS];
#define W_IRQ_REAL(at) (!W_IS_VIRTUAL(at))
#ifdef __riscv
#define W_NVIC_ON 0
#define W_NVIC_OFF 1
#define W_NVIC_RAISE 2
static void w_nvic(uint32_t r, uint32_t n) { uint32_t m = w_mask(); w_board_irq(r, n); w_unmask(m); }
#else
#define W_NVIC(r, n) (((volatile uint32_t *)(uintptr_t)(0xE000E100u + (r)))[(n) / 32])
#define W_NVIC_ON 0x000
#define W_NVIC_OFF 0x080
#define W_NVIC_RAISE 0x100
static void w_nvic(uint32_t r, uint32_t n) {
  W_NVIC(r, n) = 1u << n % 32;
  __asm__ volatile("dsb\n\tisb" : : : "memory");
}
#endif
static uint32_t w_irq_lock(void) { return w_mask(); }
static void w_irq_unlock(uint32_t m) { w_unmask(m); }
/* A handler's own: what it lets go of goes through w_release, and the task it
   stopped may be halfway through that itself. */
static WStacks w_irq_stk;
/* What limen_board.c calls for interrupt n, in it. */
void w_irq_came(uint32_t n) {
  WIrq *q = &w_irqs[n];
  if (q->run) {
    WStacks *task = w_stk;
    w_stk = &w_irq_stk;
    ((W_Unit (*)(WClo *))q->run->fn)(q->run);
    w_stk = task;
    return;
  }
  w_nvic(W_NVIC_OFF, n);
  if (q->f && w_tok_claim(q->tok, 0)) { WFiber *f = q->f; q->f = NULL; w_wake(f); }
  else w_nvic(W_NVIC_RAISE, n);   /* its task was just cancelled: for the next that waits */
}
#else
static int w_irq_on;
#define W_IRQ_REAL(at) 0
static void w_nvic(uint32_t r, uint32_t n) { (void)r; (void)n; }
#define W_NVIC_ON 0
#define W_NVIC_OFF 0
#define W_NVIC_RAISE 0
static pthread_mutex_t w_irq_mu = PTHREAD_MUTEX_INITIALIZER;
static uint32_t w_irq_lock(void) { pthread_mutex_lock(&w_irq_mu); return 0; }
static void w_irq_unlock(uint32_t m) { (void)m; pthread_mutex_unlock(&w_irq_mu); }
#endif
static WIrq *w_irq_of(uint32_t at, const char *where) {
#ifdef LIMEN_BOARD
  if (W_IRQ_REAL(at)) {
    if (at < LIMEN_BOARD_IRQS) return &w_irqs[at];
    char m[96];
    snprintf(m, sizeof m, "this chip has no interrupt %u: it has %d", (unsigned)at, LIMEN_BOARD_IRQS);
    w_panic_c(m, where);
  }
#endif
  (void)where;
  static WIrq *virtuals;
  uint32_t m = w_irq_lock();
  WIrq *q = virtuals;
  while (q && q->at != at) q = q->next;
  if (!q) {
    q = calloc(1, sizeof *q);
    if (!q) w_oom();
    q->at = at; q->next = virtuals; virtuals = q;
  }
  w_irq_unlock(m);
  return q;
}
static void w_irq_drop(void *run) { Clo_drop(*(WClo **)run); }
static void w_irq_run(WClo *run) { ((W_Unit (*)(WClo *))run->fn)(run); }
W_RT void w_irq_raise(uint32_t at, const char *where) {
  WIrq *q = w_irq_of(at, where);
  if (W_IRQ_REAL(at)) { w_nvic(W_NVIC_RAISE, at); return; }
  uint32_t m = w_irq_lock();
  WClo *run = q->run ? Clo_dup(q->run) : NULL;
  WFiber *f = NULL;
  if (!run && q->f && w_tok_claim(q->tok, 0)) { f = q->f; q->f = NULL; }
  if (!run && !f) q->came = true;
  w_irq_unlock(m);
  if (run) { uint8_t run_o = 1; W_CL(run, w_irq_drop); w_irq_run(run); }
  if (f) w_wake(f);
}
W_RT void w_irq_wait(uint32_t at, const char *where) {
  WIrq *q = w_irq_of(at, where);
  uint32_t m = w_irq_lock();
  const char *wrong = q->run ? "this interrupt has a handler, so no task can wait for it" : q->f ? "another task waits for this interrupt already" : NULL;
  if (wrong) { w_irq_unlock(m); w_panic_c(wrong, where); }
  if (q->came) { q->came = false; w_irq_unlock(m); return; }
  WSel tok;
  if (!w_wait_begin(&tok)) { w_irq_unlock(m); w_cancel_unwind(); }
  q->f = w_current(); q->tok = &tok;
  int real = W_IRQ_REAL(at);
  w_irq_on += real;
  if (real) w_nvic(W_NVIC_ON, at);
  w_irq_unlock(m);
  w_park_now(W_FOR_ANY);
  w_wait_end();
  bool stop = w_tok_fired(&tok) == W_CANCEL;
  m = w_irq_lock();
  if (stop) { if (real) w_nvic(W_NVIC_OFF, at); q->f = NULL; }
  w_irq_on -= real;
  w_irq_unlock(m);
  if (stop) w_cancel_unwind();
}
/* `run` is the interrupt's handler from now on, in place of the one before;
   NULL: it has none, and is off. */
static void w_irq_set(uint32_t at, WClo *run, const char *where) {
  WIrq *q = w_irq_of(at, where);
  if (run) Clo_share(run);   /* it lives on after a panic here, and any task may raise it */
  uint32_t m = w_irq_lock();
  if (run && q->f) { w_irq_unlock(m); w_panic_c("a task waits for this interrupt, so it can have no handler", where); }
  WClo *old = q->run;
  q->run = run ? Clo_dup(run) : NULL;
  bool came = run && q->came;
  if (came) q->came = false;
  if (W_IRQ_REAL(at)) {
    w_irq_on += (run != NULL) - (old != NULL);
    if (run || old) w_nvic(run ? W_NVIC_ON : W_NVIC_OFF, at);
  }
  w_irq_unlock(m);
  if (came) w_irq_run(run);
  if (old) Clo_drop(old);
}
W_RT void w_irq_handle(uint32_t at, WClo *run, const char *where) { w_irq_set(at, run, where); }
W_RT void w_irq_off(uint32_t at, const char *where) { w_irq_set(at, NULL, where); }

/* ---------- a virtual machine's network (src/std/vmnet.lmn) ----------

   The program is its own operating system (`limen build --target
   vm-x86_64`), whose C part is limen_vm.c and whose network is a loop in
   Limen, on a thread of its own that is no worker: it runs no tasks, and
   waits only in w_vm(16). */
#ifdef LIMEN_VM
static void (*w_vm_run)(void);
static void *w_vm_thread(void *arg) {
  (void)arg;
  static WWorker w;
  static WFiber f;
  w.current = &f;
  f.in_cb = "the network";
  WStacks *s = w_stk_get();
  w_self_tls = &w; s->self = &w;
  /* what it allocates is the kernel's, and no part of the program's counts */
  pthread_mutex_lock(&w_stk_mu);
  if (s->prev) s->prev->next = s->next; else w_stk_all = s->next;
  if (s->next) s->next->prev = s->prev;
  s->prev = s->next = NULL;
  pthread_mutex_unlock(&w_stk_mu);
  w_vm_run();
  return NULL;
}
W_RT void w_vm_start(void (*run)(void)) {
  w_vm_run = run;
  pthread_t th;
  if (pthread_create(&th, NULL, w_vm_thread, NULL) != 0) { fputs("panic: cannot start a thread\n", stderr); exit(1); }
  pthread_detach(th);
  vm_net_ready();   /* the program begins when it has an address, or there is none to have */
}
#else
/* (this module is in no other program) */
W_RT void w_vm_start(void (*run)(void)) { (void)run; }
#endif

/* ---------- the runtime's own numbers ----------
   `limen_runtime_stats()`, for the metrics module's `runtime`: ten int64s
   in the machine's order, read with limen_bytes_int: tasks started, tasks
   finished, objects allocated and not yet freed, objects ever allocated,
   threads running tasks, resident bytes, CPU time (user and system) in
   microseconds, open descriptors, the most descriptors, and the time the
   program started in epoch milliseconds. What the system cannot say is 0. */
static int64_t w_start_ms;
__attribute__((constructor)) static void w_note_start(void) {
  struct timespec ts;
  clock_gettime(CLOCK_REALTIME, &ts);
  w_start_ms = (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}
#if defined(__APPLE__) && !defined(LIMEN_ONE)
#include <mach/mach.h>
#endif
static int64_t w_resident_bytes(void) {
#if defined(LIMEN_ONE)
  return 0;
#elif defined(__APPLE__)
  mach_task_basic_info_data_t info;
  mach_msg_type_number_t n = MACH_TASK_BASIC_INFO_COUNT;
  if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &n) != KERN_SUCCESS) return 0;
  return (int64_t)info.resident_size;
#else
  FILE *f = fopen("/proc/self/statm", "r");
  if (!f) return 0;
  long long size = 0, rss = 0;
  int got = fscanf(f, "%lld %lld", &size, &rss);
  fclose(f);
  return got == 2 ? (int64_t)rss * (int64_t)sysconf(_SC_PAGESIZE) : 0;
#endif
}
static int64_t w_open_fds(void) {
#if defined(LIMEN_ONE)
  return 0;
#else
  DIR *d = opendir("/proc/self/fd");
  if (!d) d = opendir("/dev/fd");
  if (!d) return 0;
  int64_t n = 0;
  struct dirent *e;
  while ((e = readdir(d))) if (e->d_name[0] != '.') n++;
  closedir(d);
  return n > 0 ? n - 1 : 0;   /* not the one reading the directory */
#endif
}
extern int w_nworkers;
W_RT WStr *w_runtime_stats(void) {
  w_from_outside();
  int64_t v[10] = { 0 };
  w_tasks_counted(&v[0], &v[1]);
  v[2] = w_live();
  v[3] = w_allocs();
#ifndef LIMEN_ONE
  v[4] = __atomic_load_n(&w_nworkers, __ATOMIC_RELAXED);
  struct rusage ru;
  if (getrusage(RUSAGE_SELF, &ru) == 0)
    v[6] = (int64_t)ru.ru_utime.tv_sec * 1000000 + ru.ru_utime.tv_usec + (int64_t)ru.ru_stime.tv_sec * 1000000 + ru.ru_stime.tv_usec;
  struct rlimit rl;
  if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur != RLIM_INFINITY) v[8] = (int64_t)rl.rlim_cur;
#else
  v[4] = 1;
#endif
  v[5] = w_resident_bytes();
  v[7] = w_open_fds();
  v[9] = w_start_ms;
  return Str_from((const char *)v, sizeof v);
}
/* ---------- fuzz tests ----------
   What std's `prop.fuzz` asks of the runner, through `limen_fuzz` and
   `limen_fuzz_bytes`. The runner (selfhost/limen.lmn, `fuzz_args`) starts a
   fuzz test as `PROGRAM fuzz N DIR WORKER NS EXECS CORPUS`, and w_fuzz_start
   opens its files before the sandbox closes everything else:
     DIR/seeds         the inputs saved beside the program: a name, then the
                       input, each a 4-byte length (little-endian) and bytes
     DIR/at-WORKER     a shared page the runner reads when the process has
                       ended, however it did: six int64s (see WFuzzAt), then
                       the input under test
     DIR/stop          a byte, not 0 once a worker has failed; the runner
                       makes the file longer when one ended without saying so
     CORPUS            what earlier runs kept, inputs as in `seeds` without
                       names; what this one keeps is added as it is found
   NS and EXECS are how long to go on (0: only the test). Started any other
   way, a test finds no files and does not fuzz.
   Which code an input ran: the C compiler, with -fsanitize-coverage, calls
   __sanitizer_cov_trace_pc in every block of the program's C (the runtime
   is not compiled with it). A block counts as new the first time an input
   runs it, and each time one runs it many more times than any before. */
#ifndef LIMEN_ONE
enum { W_FUZZ_MOST = 1 << 20, W_FUZZ_HANG = 10 };
typedef struct {
  int64_t state;    /* 1: an input is being tried; 2: it failed, and is as small as it gets */
  int64_t execs, kept, total, len, ms;
  char data[W_FUZZ_MOST];
} WFuzzAt;
typedef struct { char *p; int64_t n; int64_t *at; } WFuzzPack;
static WFuzzAt *w_fuzz_at;
static volatile char *w_fuzz_stop;
static WFuzzPack w_fuzz_seeds, w_fuzz_kept;
static int w_fuzz_fd = -1, w_fuzz_stop_fd = -1, w_fuzz_first;
static int64_t w_fuzz_t0, w_fuzz_ns, w_fuzz_most, w_fuzz_fresh;
static int64_t w_fuzz_now(void) {   /* the real clock: a test may run on virtual time */
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}
static int w_fuzz_open(const char *dir, const char *name, const char *more, int flags) {
  char path[4096];
  if (snprintf(path, sizeof path, "%s/%s%s", dir, name, more) >= (int)sizeof path) return -1;
  return open(path, flags | O_CLOEXEC, 0600);
}
static void w_fuzz_read(int fd, WFuzzPack *k) {
  struct stat st;
  if (fd < 0 || fstat(fd, &st) != 0 || st.st_size <= 0) return;
  k->p = (char *)w_raw((size_t)st.st_size);
  int64_t have = 0;
  while (have < (int64_t)st.st_size) {
    ssize_t r = pread(fd, k->p + have, (size_t)((int64_t)st.st_size - have), (off_t)have);
    if (r <= 0) break;
    have += r;
  }
  int64_t room = 0;
  /* one cut short, by a run that was stopped, ends it */
  for (int64_t at = 0; at + 4 <= have;) {
    uint32_t n; memcpy(&n, k->p + at, 4);
    if ((int64_t)n > have - at - 4) break;
    if (k->n == room) { room = room ? 2 * room : 64; k->at = (int64_t *)w_realloc(k->at, sizeof(int64_t) * (size_t)room); }
    k->at[k->n++] = at;
    at += 4 + (int64_t)n;
  }
}
static void *w_fuzz_map(int fd, size_t n) {
  struct stat st;
  if (fd < 0 || fstat(fd, &st) != 0 || (st.st_size < (off_t)n && ftruncate(fd, (off_t)n) != 0)) return NULL;
  void *p = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  return p == MAP_FAILED ? NULL : p;
}
/* every second: how far it is, for the runner; and, without --fuzz too, one input that takes
   W_FUZZ_HANG of them ends the process as a failure */
static void w_fuzz_tick(int sig) {
  (void)sig;
  static int64_t last = -1;
  static int same;
  w_fuzz_at->ms = (w_fuzz_now() - w_fuzz_t0) / 1000000;
  int64_t now = __atomic_load_n(&w_fuzz_at->execs, __ATOMIC_RELAXED);
  same = __atomic_load_n(&w_fuzz_at->state, __ATOMIC_RELAXED) == 1 && now == last ? same + 1 : 0;
  last = now;
  struct stat st;
  if (fstat(w_fuzz_stop_fd, &st) == 0 && st.st_size > 1) *w_fuzz_stop = 1;
  if (same >= W_FUZZ_HANG) {
    const char *m = "panic: the test did not finish in 10 seconds\n";
    ssize_t k = write(2, m, strlen(m)); (void)k;
    _exit(1);
  }
}
W_RT void w_fuzz_start(const char *dir, const char *worker, int64_t ns, int64_t execs, const char *corpus) {
  int fd = w_fuzz_open(dir, "seeds", "", O_RDONLY);
  w_fuzz_read(fd, &w_fuzz_seeds);
  if (fd >= 0) close(fd);
  w_fuzz_at = (WFuzzAt *)w_fuzz_map(w_fuzz_open(dir, "at-", worker, O_RDWR | O_CREAT), sizeof(WFuzzAt));
  w_fuzz_stop_fd = w_fuzz_open(dir, "stop", "", O_RDWR | O_CREAT);
  w_fuzz_stop = (volatile char *)w_fuzz_map(w_fuzz_stop_fd, 1);
  w_fuzz_t0 = w_fuzz_now();
  w_fuzz_first = strcmp(worker, "0") == 0;
  if (!w_fuzz_at || !w_fuzz_stop) return;
  struct sigaction sa; memset(&sa, 0, sizeof sa);
  sa.sa_handler = w_fuzz_tick; sa.sa_flags = SA_RESTART;
  sigemptyset(&sa.sa_mask);
  sigaction(SIGALRM, &sa, NULL);
  struct itimerval t; memset(&t, 0, sizeof t);
  t.it_interval.tv_sec = 1; t.it_value.tv_sec = 1;
  setitimer(ITIMER_REAL, &t, NULL);
  if (ns <= 0 && execs <= 0) return;
  w_fuzz_ns = ns; w_fuzz_most = execs;
  if (*corpus) {
    w_fuzz_fd = open(corpus, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    w_fuzz_read(w_fuzz_fd, &w_fuzz_kept);
  }
}
#ifdef LIMEN_FUZZ
/* how often each block ran for this input, which ran at all, and the counts
   (by powers of two) seen for any input so far */
enum { W_FUZZ_BLOCKS = 1 << 16, W_FUZZ_INTS = 4096, W_FUZZ_TEXTS = 64, W_FUZZ_TEXT = 64 };
static uint8_t w_fuzz_ran[W_FUZZ_BLOCKS], w_fuzz_seen[W_FUZZ_BLOCKS];
static uint32_t w_fuzz_hit[W_FUZZ_BLOCKS], w_fuzz_nhit;
static int64_t w_fuzz_ints[W_FUZZ_INTS][2];
static uint16_t w_fuzz_used[W_FUZZ_INTS];   /* the places of w_fuzz_ints with something in them */
static uint32_t w_fuzz_nused;
static struct { uint8_t la, lb; char d[2 * W_FUZZ_TEXT]; } w_fuzz_texts[W_FUZZ_TEXTS];
static uint32_t w_fuzz_ntext;
static int w_fuzz_on;   /* the body is running */
/* where a block is, the same in every run of the program */
static inline uint32_t w_fuzz_place(void *pc) {
  uint64_t x = (uint64_t)((intptr_t)pc - (intptr_t)&w_fuzz_start) * 0x9E3779B97F4A7C15ULL;
  return (uint32_t)(x >> 48);
}
static inline uint8_t w_fuzz_mark(uint32_t i) {
  uint8_t c = __atomic_load_n(&w_fuzz_ran[i], __ATOMIC_RELAXED);
  if (c == 0) {
    uint32_t k = __atomic_fetch_add(&w_fuzz_nhit, 1, __ATOMIC_RELAXED);
    if (k < W_FUZZ_BLOCKS) w_fuzz_hit[k] = i;
  }
  return c;
}
void __sanitizer_cov_trace_pc(void) {
  if (!w_fuzz_on) return;
  uint32_t i = w_fuzz_place(__builtin_return_address(0));
  uint8_t c = w_fuzz_mark(i);
  if (c < 255) __atomic_store_n(&w_fuzz_ran[i], (uint8_t)(c + 1), __ATOMIC_RELAXED);
}
/* How a comparison came out (less, equal, more) counts as a block does: the
   C compiler turns `a == 1 && b > 2` into one block with no branch between
   the two, and an input that gets the first right would look like any other. */
static inline void w_fuzz_order(uint32_t i, int less, int equal) {
  i = (i + (less ? 0x5851u : equal ? 0xB0A3u : 0xF4F5u)) % W_FUZZ_BLOCKS;
  if (w_fuzz_mark(i) == 0) __atomic_store_n(&w_fuzz_ran[i], 1, __ATOMIC_RELAXED);
}
static inline void w_fuzz_int(void *pc, int64_t a, int64_t b) {
  if (!w_fuzz_on) return;
  uint32_t i = w_fuzz_place(pc);
  w_fuzz_order(i, a < b, a == b);
  if (a == b) return;
  i %= W_FUZZ_INTS;
  if (__atomic_load_n(&w_fuzz_ints[i][0], __ATOMIC_RELAXED) == __atomic_load_n(&w_fuzz_ints[i][1], __ATOMIC_RELAXED)) {
    uint32_t k = __atomic_fetch_add(&w_fuzz_nused, 1, __ATOMIC_RELAXED);
    if (k < W_FUZZ_INTS) w_fuzz_used[k] = (uint16_t)i;
  }
  __atomic_store_n(&w_fuzz_ints[i][0], a, __ATOMIC_RELAXED);
  __atomic_store_n(&w_fuzz_ints[i][1], b, __ATOMIC_RELAXED);
}
#define W_FUZZ_CMP(name, type) \
  void __sanitizer_cov_trace_cmp##name(type a, type b) { w_fuzz_int(__builtin_return_address(0), (int64_t)a, (int64_t)b); } \
  void __sanitizer_cov_trace_const_cmp##name(type a, type b) { w_fuzz_int(__builtin_return_address(0), (int64_t)a, (int64_t)b); }
W_FUZZ_CMP(1, uint8_t)
W_FUZZ_CMP(2, uint16_t)
W_FUZZ_CMP(4, int32_t)
W_FUZZ_CMP(8, int64_t)
void __sanitizer_cov_trace_cmpf(float a, float b) { if (w_fuzz_on) w_fuzz_order(w_fuzz_place(__builtin_return_address(0)), a < b, a == b); }
void __sanitizer_cov_trace_cmpd(double a, double b) { if (w_fuzz_on) w_fuzz_order(w_fuzz_place(__builtin_return_address(0)), a < b, a == b); }
void __sanitizer_cov_trace_switch(uint64_t v, uint64_t *cases) {
  if (w_fuzz_on && cases[0] > 0) w_fuzz_int(__builtin_return_address(0), (int64_t)v, (int64_t)cases[2 + (uint64_t)w_fuzz_at->execs % cases[0]]);
}
void w_fuzz_text(WStr *a, WStr *b) {
  if (!w_fuzz_on || a->len == 0 || b->len == 0 || b->len > W_FUZZ_TEXT) return;
  /* of a long text, as much as the other has */
  int64_t la = a->len <= W_FUZZ_TEXT ? a->len : b->len;
  if (la == b->len && memcmp(a->data, b->data, (size_t)la) == 0) return;
  uint32_t k = __atomic_fetch_add(&w_fuzz_ntext, 1, __ATOMIC_RELAXED) % W_FUZZ_TEXTS;
  w_fuzz_texts[k].la = (uint8_t)la; w_fuzz_texts[k].lb = (uint8_t)b->len;
  memcpy(w_fuzz_texts[k].d, a->data, (size_t)la);
  memcpy(w_fuzz_texts[k].d + W_FUZZ_TEXT, b->data, (size_t)b->len);
}
static void w_fuzz_measure(void) {
  uint32_t n = w_fuzz_nhit < W_FUZZ_BLOCKS ? w_fuzz_nhit : W_FUZZ_BLOCKS;
  for (uint32_t k = 0; k < n; k++) {
    uint32_t i = w_fuzz_hit[k];
    uint8_t c = w_fuzz_ran[i];
    if (c == 0) continue;   /* listed twice, by two threads */
    w_fuzz_ran[i] = 0;
    uint8_t size = c >= 128 ? 128 : c >= 32 ? 64 : c >= 16 ? 32 : c >= 8 ? 16 : c >= 4 ? 8 : c == 3 ? 4 : c;
    if (w_fuzz_seen[i] & size) continue;
    w_fuzz_seen[i] |= size;
    w_fuzz_fresh++;
  }
  w_fuzz_nhit = 0;
}
#endif
static void w_fuzz_input(WStr *b) {
  int64_t n = b->len < W_FUZZ_MOST ? b->len : W_FUZZ_MOST;
  memcpy(w_fuzz_at->data, b->data, (size_t)n);
  w_fuzz_at->len = n;
}
/* What prop.lmn asks, by number. */
W_RT int64_t w_fuzz(int64_t what, WStr *b) {
  switch (what) {
    case 0: return w_fuzz_ns > 0 || w_fuzz_most > 0;
    case 1:   /* go on? */
      if (*w_fuzz_stop) return 0;
      if (w_fuzz_most > 0) return w_fuzz_at->execs < w_fuzz_most;
      return w_fuzz_now() - w_fuzz_t0 < w_fuzz_ns;
    case 2:   /* this input next */
      if (!w_fuzz_at) return 0;
      w_fuzz_input(b);
      w_fuzz_fresh = 0;
      __atomic_store_n(&w_fuzz_at->state, 1, __ATOMIC_RELEASE);
#ifdef LIMEN_FUZZ
      w_fuzz_on = 1;
#endif
      return 0;
    case 3:   /* it is done */
      if (!w_fuzz_at) return 0;
#ifdef LIMEN_FUZZ
      w_fuzz_on = 0;
      w_fuzz_measure();
#endif
      w_fuzz_at->execs++;
      __atomic_store_n(&w_fuzz_at->state, 0, __ATOMIC_RELEASE);
      return 0;
    case 4: return w_fuzz_seeds.n / 2;
    case 5: return w_fuzz_kept.n;
    case 6: return w_fuzz_fresh;   /* how much the last input ran for the first time */
    case 7:   /* start the corpus again: one worker does */
      return w_fuzz_first && w_fuzz_fd >= 0 && ftruncate(w_fuzz_fd, 0) == 0;
    case 8: {   /* keep this input: one write, so that workers do not mix theirs */
      w_fuzz_at->kept++;
      if (w_fuzz_fd < 0) return 0;
      char *p = (char *)w_raw((size_t)b->len + 4);
      uint32_t n = (uint32_t)b->len;
      memcpy(p, &n, 4); memcpy(p + 4, b->data, (size_t)b->len);
      ssize_t k = write(w_fuzz_fd, p, (size_t)b->len + 4); (void)k;
      free(p);
      return 0;
    }
    case 9: return w_fuzz_at->execs;
    case 10: return (w_fuzz_now() - w_fuzz_t0) / 1000000;
    case 11:   /* this input fails */
      w_fuzz_input(b);
      w_fuzz_at->state = 2;
      *w_fuzz_stop = 1;
      return 0;
  }
  return 0;
}
static WStr *w_fuzz_item(WFuzzPack *k, int64_t i) {
  if (i < 0 || i >= k->n) return Str_new(0);
  uint32_t n; memcpy(&n, k->p + k->at[i], 4);
  return Str_from(k->p + k->at[i] + 4, (int64_t)n);
}
W_RT WStr *w_fuzz_bytes(int64_t what, int64_t i) {
  if (what == 0) return w_fuzz_item(&w_fuzz_seeds, i);
  if (what == 1) return w_fuzz_item(&w_fuzz_kept, i);
#ifdef LIMEN_FUZZ
  if (what == 2) {   /* two integers the body compared, each comparison as likely as any other */
    uint32_t n = w_fuzz_nused < W_FUZZ_INTS ? w_fuzz_nused : W_FUZZ_INTS;
    return n == 0 ? Str_new(0) : Str_from((const char *)w_fuzz_ints[w_fuzz_used[(uint64_t)i % n]], 16);
  }
  if (what == 3) {   /* two texts: the first's length, and both */
    uint32_t n = w_fuzz_ntext < W_FUZZ_TEXTS ? w_fuzz_ntext : W_FUZZ_TEXTS;
    if (n == 0) return Str_new(0);
    int k = (int)((uint64_t)i % n);
    int la = w_fuzz_texts[k].la, lb = w_fuzz_texts[k].lb;
    if (la == 0) return Str_new(0);
    char d[1 + 2 * W_FUZZ_TEXT];
    d[0] = (char)la;
    memcpy(d + 1, w_fuzz_texts[k].d, (size_t)la);
    memcpy(d + 1 + la, w_fuzz_texts[k].d + W_FUZZ_TEXT, (size_t)lb);
    return Str_from(d, 1 + la + lb);
  }
#endif
  return Str_new(0);
}
#else
W_RT void w_fuzz_start(const char *dir, const char *worker, int64_t ns, int64_t execs, const char *corpus) { (void)dir; (void)worker; (void)ns; (void)execs; (void)corpus; }
W_RT int64_t w_fuzz(int64_t what, WStr *b) { (void)what; (void)b; return 0; }
W_RT WStr *w_fuzz_bytes(int64_t what, int64_t i) { (void)what; (void)i; return Str_new(0); }
#endif
W_RT WAtomic *w_atomic_new(int64_t v) {
  WAtomic *a = (WAtomic *)w_alloc_k(sizeof(WAtomic), WK_PLAIN);
  a->rc = 1;
  __atomic_store_n(&a->v, v, __ATOMIC_SEQ_CST);
  W_ORD(w_ord_made(a));
  return a;
}
W_RT void Atomic_show(WBuf *b, WAtomic *a, bool top) { (void)a; (void)top; buf_puts(b, "<atomic>"); }
W_RT void w_lock_init(WLock *l) { memset(l, 0, sizeof *l); pthread_mutex_init(&l->mu, NULL); }
W_RT void w_lock_acquire(WLock *l) {
  int zero = 0;
  /* spin briefly: the holder is running and lets go soon */
  for (int i = 0; i < 200; i++) {
    zero = 0;
    if (__atomic_compare_exchange_n(&l->held, &zero, 1, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return;
    w_cpu_relax();
  }
  pthread_mutex_lock(&l->mu);
  __atomic_fetch_add(&l->nwait, 1, __ATOMIC_SEQ_CST);
  zero = 0;
  if (__atomic_compare_exchange_n(&l->held, &zero, 1, 0, __ATOMIC_SEQ_CST, __ATOMIC_RELAXED)) {
    __atomic_fetch_sub(&l->nwait, 1, __ATOMIC_SEQ_CST);
    pthread_mutex_unlock(&l->mu);
    return;
  }
  /* park; the releaser hands the lock over (held stays 1) and wakes us */
  WLockWait me = { w_current(), NULL };
  if (l->tail) l->tail->next = &me; else l->head = &me;
  l->tail = &me;
  w_prepare_park();
  pthread_mutex_unlock(&l->mu);
  w_park_now(W_FOR_LOCK);
}
W_RT void w_lock_release(WLock *l) {
  __atomic_store_n(&l->held, 0, __ATOMIC_SEQ_CST);
  if (__atomic_load_n(&l->nwait, __ATOMIC_SEQ_CST) == 0) return;
  WFiber *wake = NULL;
  pthread_mutex_lock(&l->mu);
  int zero = 0;
  /* take it back for the first waiter, unless a spinner got it first */
  if (l->head && __atomic_compare_exchange_n(&l->held, &zero, 1, 0, __ATOMIC_SEQ_CST, __ATOMIC_RELAXED)) {
    WLockWait *w = l->head;
    l->head = w->next;
    if (!l->head) l->tail = NULL;
    __atomic_fetch_sub(&l->nwait, 1, __ATOMIC_SEQ_CST);
    wake = w->f;
  }
  pthread_mutex_unlock(&l->mu);
  if (wake) w_wake(wake);
}
/* what a panic that abandons a Shared gives back: its value */
W_RT void w_shared_kids(void *o) {
  WShared *s = (WShared *)o;
  if (s->edrop) s->edrop(s->v);
  pthread_mutex_destroy(&s->lk.mu);
}
W_RT WShared *w_shared_new(size_t esz, void (*edrop)(void *), void (*eshare)(void *)) {
  WShared *s = (WShared *)w_alloc_k(sizeof(WShared) + (esz ? esz : 1), WK_PLAIN);
  s->rc = 1; s->edrop = edrop; s->eshare = eshare;
  w_lock_init(&s->lk);
  w_set_kids(s, w_shared_kids);
  W_ORD(w_ord_made(s));
  return s;
}
/* through w_release, as a `dyn` value is */
W_RT void Shared_drop(WShared *s) { if (w_rc_dec(&s->rc)) w_release(s); }
W_RT void Shared_show(WBuf *b, WShared *s, bool top) { (void)s; (void)top; buf_puts(b, "<shared>"); }
/* get and set: the lock for a moment. Inside an update's function, any use
   of a Shared panics (it could deadlock). */
W_RT void w_shared_lock(WShared *s, const char *where) {
  WFiber *f = w_current();
  if (f->in_update) w_panic_c("update must not wait: its function uses a Shared value", where);
  w_lock_acquire(&s->lk);
}
/* update: the lock while the function runs; the generated code declares
   the result of w_update_begin with the cleanup w_update_end and clears it
   once the new value is stored, so a panic or a cancellation in the
   function lets go of the lock and leaves the value unchanged. */
W_RT WShared *w_update_begin(WShared *s, const char *where) {
  w_shared_lock(s, where);
  WFiber *f = w_current();
  f->in_update = 1;
  f->upd_where = where;
#ifdef LIMEN_ONE
  f->upd = s; f->upd_catch = f->catch_top;
#endif
  return s;
}
W_RT void w_update_end(void *p) {
  WShared *s = *(WShared **)p;
  if (!s) return;
  w_current()->in_update = 0;
  w_shared_unlock(s);
}
/* the value is the Shared's own reference, switched to shared: any task may
   read it */
W_RT WShared *w_shared_make(void *v, const WElem *e) {
  WShared *s = w_shared_new((size_t)e->size, e->drop, e->share);
  if (e->share) e->share(v);
  memcpy(s->v, v, (size_t)e->size);
  return s;
}
W_RT void w_shared_read(void *out, WShared *s, const WElem *e, const char *where) {
  w_shared_lock(s, where);
  memcpy(out, s->v, (size_t)e->size);
  if (e->dup) e->dup(out);
  w_shared_unlock(s);
}
W_RT void w_shared_write(WShared *s, void *v, const WElem *e, const char *where) {
  size_t n = (size_t)e->size;
  max_align_t old[n / sizeof(max_align_t) + 1];
  if (e->share) e->share(v);
  w_shared_lock(s, where);
  memcpy(old, s->v, n); memcpy(s->v, v, n);
  w_shared_unlock(s);
  if (e->drop) e->drop(old);
}
/* the function runs holding the lock, on its own reference to the value (so
   it copies what it changes, and a panic or a cancellation in it leaves the
   value as it was: the cleanup lets go of the lock); its result becomes the
   value */
W_RT void w_shared_change(void *out, WShared *s, WClo *fn, const WElem *e, void (*call)(WClo *, void *, void *), const char *where) {
  WShared *u __attribute__((cleanup(w_update_end))) = w_update_begin(s, where);
  size_t n = (size_t)e->size;
  max_align_t held[2 * (n / sizeof(max_align_t) + 1)];
  char *a = (char *)held, *old = a + (n / sizeof(max_align_t) + 1) * sizeof(max_align_t);
  memcpy(a, u->v, n);
  if (e->dup) e->dup(a);
  call(fn, a, out);
  if (e->share) e->share(out);
  memcpy(old, u->v, n); memcpy(u->v, out, n);
  if (e->dup) e->dup(out);
  w_update_end(&u);
  u = NULL;
  if (e->drop) e->drop(old);
}
/* Callbacks from C (see ffi_callback_def in selfhost/cgen.lmn). C may call one only
   during its foreign call, on the same thread: that is the calling task's
   fiber, which the callback runs on. A thread Limen did not start has none. */
W_RT WFiber *w_cb_fiber(const char *where) {
  WWorker *w = w_self();
  if (!w || !w->current) w_fatal_c("a callback from C ran on a thread Limen did not start (C may call it only during the foreign call, on its thread)", where);
  return w->current;
}
/* A panic in a callback cannot unwind through C's frames: it ends the program. */
__attribute__((noreturn)) W_RT void w_cb_fatal(WCatch *c, const char *where) {
  if (c->cancel || !c->msg) w_fatal_c(W_CB_WAIT, where);
  size_t n = strlen(c->msg) + 32;
  char *m = (char *)w_raw(n);
  snprintf(m, n, "in a callback from C: %s", c->msg);
  w_fatal_c(m, c->where ? c->where : where);
}
#ifndef LIMEN_ONE
/* ---------- C functions the own backend calls ----------
   A call of a `foreign` function from a description of it (WFfi), which
   cgen would write as C: the arguments become C values, those go where the
   machine's C passes them, and the results come back. The call itself is one
   of a few C types that fill every argument register, and the stack where
   there are more, so that C puts everything in its place: a function reads
   only what it was declared with. */
#if defined(__x86_64__)
#define W_FFI_INTS 6
#else
#define W_FFI_INTS 8
#endif
/* What a kind's low bits say is its size in C. A struct is W_FFI_STRUCT, its
   fields in a table. */
#define W_FFI_SIZE(k) ((k) & 15)
#define W_FFI_IS_FLOAT(k) (((k) & ~15) == 0x20)
typedef struct {
  uint64_t g[8]; double f[8]; uint64_t s[24];
  int64_t ng, nf, ns;                   /* used: registers, and bytes of the stack */
  union { uint64_t w[8]; double d[8]; } v[17]; /* C's memory for each parameter, and last for the result */
} WFfiCall;
typedef struct { WBlock h; const WFfi *d; WFfiCall c; } WFfiJob;
static int64_t w_ffi_round(int64_t n, int64_t to) { return (n + to - 1) / to * to; }
/* A Limen value at `v` as C has it in memory, at `c`, and back. A Str or
   Bytes is lent; one that comes from C is copied. */
static void w_ffi_to_c(int64_t kind, const void *v, void *c) {
  switch (kind) {
  case W_FFI_BOOL: { int b = *(const bool *)v ? 1 : 0; memcpy(c, &b, sizeof b); break; }
  case W_FFI_STR: case W_FFI_BYTES: { const char *p = (*(WStr *const *)v)->data; memcpy(c, &p, sizeof p); break; }
  default: memcpy(c, v, (size_t)W_FFI_SIZE(kind));
  }
}
static void w_ffi_from_c(int64_t kind, const void *c, void *v) {
  switch (kind) {
  case W_FFI_BOOL: { int b; memcpy(&b, c, sizeof b); *(bool *)v = b != 0; break; }
  case W_FFI_STR: { const char *p; memcpy(&p, c, sizeof p); *(WStr **)v = w_ffi_str(p); break; }
  default: memcpy(v, c, (size_t)W_FFI_SIZE(kind));
  }
}
/* The size of the C struct `a` describes; with `to`, one is copied there as
   well, to C or from it. */
static int64_t w_ffi_struct(const WFfiArg *a, const void *from, void *to, bool to_c) {
  const WFfiField *fs = (const WFfiField *)a->p;
  int64_t at = 0, align = 1;
  for (int64_t i = 0; i < a->n; i++) {
    int64_t k = fs[i].kind, n = W_FFI_SIZE(k);
    at = w_ffi_round(at, n);
    if (n > align) align = n;
    if (to && to_c) w_ffi_to_c(k, (const char *)from + fs[i].off, (char *)to + at);
    else if (to) w_ffi_from_c(k, (const char *)from + at, (char *)to + fs[i].off);
    at += n;
  }
  return w_ffi_round(at, align);
}
static void w_ffi_value(const WFfiArg *a, const void *from, void *to, bool to_c) {
  if (a->kind == W_FFI_STRUCT) (void)w_ffi_struct(a, from, to, to_c);
  else if (to_c) w_ffi_to_c(a->kind, from, to);
  else w_ffi_from_c(a->kind, from, to);
}
/* A number in C's memory as the 64 bits a register has. */
static uint64_t w_ffi_word(int64_t kind, const void *c) {
  switch (kind) {
  case 0x01: { int8_t x; memcpy(&x, c, 1); return (uint64_t)(int64_t)x; }
  case 0x02: { int16_t x; memcpy(&x, c, 2); return (uint64_t)(int64_t)x; }
  case 0x04: case W_FFI_BOOL: { int32_t x; memcpy(&x, c, 4); return (uint64_t)(int64_t)x; }
  case 0x11: { uint8_t x; memcpy(&x, c, 1); return x; }
  case 0x12: { uint16_t x; memcpy(&x, c, 2); return x; }
  case 0x14: case W_FFI_F32: { uint32_t x; memcpy(&x, c, 4); return x; }
  default: { uint64_t x; memcpy(&x, c, 8); return x; }
  }
}
/* `n` bytes on the stack. A word of its own each, but for Apple's arm64. */
static void w_ffi_push(WFfiCall *c, const void *p, int64_t n, bool rest) {
#if defined(__APPLE__) && defined(__aarch64__)
  int64_t align = rest || n >= 8 ? 8 : n;
#else
  int64_t align = 8;
  (void)rest;
#endif
  c->ns = w_ffi_round(c->ns, align);
  memcpy((char *)c->s + c->ns, p, (size_t)n);
  c->ns = w_ffi_round(c->ns + n, align);
}
/* `rest`: an argument for a variadic function's `...`. */
static void w_ffi_pass(WFfiCall *c, uint64_t w, int64_t size, bool isfloat, bool rest) {
#if defined(__APPLE__) && defined(__aarch64__)
  if (rest) { w_ffi_push(c, &w, 8, true); return; }
#endif
  if (isfloat && c->nf < 8) memcpy(&c->f[c->nf++], &w, 8);
  else if (!isfloat && c->ng < W_FFI_INTS) c->g[c->ng++] = w;
  else w_ffi_push(c, &w, size, rest);
}
/* Whether a struct is all floats of one kind, at most four: arm64 passes
   those in float registers of their own. */
static bool w_ffi_floats(const WFfiArg *a) {
  const WFfiField *fs = (const WFfiField *)a->p;
  if (a->n > 4 || !W_FFI_IS_FLOAT(fs[0].kind)) return false;
  for (int64_t i = 1; i < a->n; i++) if (fs[i].kind != fs[0].kind) return false;
  return true;
}
/* Whether each word of a struct of 16 bytes at most holds only floats: what
   x86-64 passes in float registers. */
static void w_ffi_classes(const WFfiArg *a, bool isfloat[2]) {
  const WFfiField *fs = (const WFfiField *)a->p;
  int64_t at = 0;
  isfloat[0] = isfloat[1] = true;
  for (int64_t i = 0; i < a->n; i++) {
    int64_t n = W_FFI_SIZE(fs[i].kind);
    at = w_ffi_round(at, n);
    if (!W_FFI_IS_FLOAT(fs[i].kind)) isfloat[at / 8] = false;
    at += n;
  }
}
static void w_ffi_pass_struct(WFfiCall *c, const WFfiArg *a, const uint64_t *w) {
  int64_t size = w_ffi_struct(a, NULL, NULL, true), words = (size + 7) / 8;
#if defined(__x86_64__)
  bool isfloat[2];
  if (size <= 16) {
    w_ffi_classes(a, isfloat);
    int64_t nf = 0;
    for (int64_t i = 0; i < words; i++) nf += isfloat[i];
    if (c->nf + nf <= 8 && c->ng + words - nf <= W_FFI_INTS) {
      for (int64_t i = 0; i < words; i++) w_ffi_pass(c, w[i], 8, isfloat[i], false);
      return;
    }
  }
  w_ffi_push(c, w, words * 8, false);
#else
  if (w_ffi_floats(a)) {
    int64_t n = W_FFI_SIZE(((const WFfiField *)a->p)[0].kind);
    if (c->nf + a->n > 8) {
      c->nf = 8;
      w_ffi_push(c, w, size, false);
      return;
    }
    for (int64_t i = 0; i < a->n; i++) w_ffi_pass(c, w_ffi_word(n == 4 ? W_FFI_F32 : W_FFI_F64, (const char *)w + i * n), n, true, false);
  } else if (size > 16) w_ffi_pass(c, (uint64_t)(uintptr_t)w, 8, false, false);
  else if (c->ng + words <= W_FFI_INTS) for (int64_t i = 0; i < words; i++) w_ffi_pass(c, w[i], 8, false, false);
  else { c->ng = W_FFI_INTS; w_ffi_push(c, w, words * 8, false); }
#endif
}
/* How a result comes back: in which registers, or in memory. */
typedef struct { uint64_t a, b; } WFfiII;
typedef struct { double a, b; } WFfiFF;
typedef struct { uint64_t a; double b; } WFfiIF;
typedef struct { double a; uint64_t b; } WFfiFI;
typedef struct { double a, b, c, d; } WFfiF4;
typedef struct { uint64_t w[8]; } WFfiMem;
#if defined(__x86_64__)
/* (`...`, so that the number of float registers goes along, which a variadic
   function reads) */
#define W_FFI_TYPE(R, ...) (R (*)(uint64_t, ...))
#define W_FFI_REGS g[0], g[1], g[2], g[3], g[4], g[5], f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7]
#else
#define W_FFI_G8 uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t
#define W_FFI_TYPE(R, ...) (R (*)(W_FFI_G8, double, double, double, double, double, double, double, double __VA_ARGS__))
#define W_FFI_REGS g[0], g[1], g[2], g[3], g[4], g[5], g[6], g[7], f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7]
#define W_FFI_MORE , W_FFI_G8, W_FFI_G8, W_FFI_G8
#endif
#define W_FFI_S8(i) s[i], s[i + 1], s[i + 2], s[i + 3], s[i + 4], s[i + 5], s[i + 6], s[i + 7]
#define W_FFI_CALL(R, to) do { \
    R r_ = c->ns == 0 ? (W_FFI_TYPE(R) fn)(W_FFI_REGS) : (W_FFI_TYPE(R, W_FFI_MORE) fn)(W_FFI_REGS, W_FFI_S8(0), W_FFI_S8(8), W_FFI_S8(16)); \
    memcpy(to, &r_, sizeof r_); \
  } while (0)
/* Call `fn`; the result, as C has it in memory, is at `r`. */
static void w_ffi_invoke(void *fn, WFfiCall *c, const WFfiArg *ret, uint64_t *r) {
  const uint64_t *g = c->g, *s = c->s;
  const double *f = c->f;
  if (ret->kind != W_FFI_STRUCT) {
    if (W_FFI_IS_FLOAT(ret->kind)) W_FFI_CALL(WFfiFF, r);
    else W_FFI_CALL(WFfiII, r);
    return;
  }
  int64_t size = w_ffi_struct(ret, NULL, NULL, true);
#if defined(__x86_64__)
  bool isfloat[2];
  /* (in memory whose address was the first argument) */
  if (size > 16) { WFfiII at; W_FFI_CALL(WFfiII, &at); return; }
  w_ffi_classes(ret, isfloat);
  if (isfloat[0] && isfloat[1]) W_FFI_CALL(WFfiFF, r);
  else if (isfloat[0]) W_FFI_CALL(WFfiFI, r);
  else if (isfloat[1] && size > 8) W_FFI_CALL(WFfiIF, r);
  else W_FFI_CALL(WFfiII, r);
#else
  if (w_ffi_floats(ret)) {
    double d[4];
    W_FFI_CALL(WFfiF4, d);
    int64_t n = W_FFI_SIZE(((const WFfiField *)ret->p)[0].kind);
    for (int64_t i = 0; i < ret->n; i++) memcpy((char *)r + i * n, &d[i], (size_t)n);
  } else if (size > 16) W_FFI_CALL(WFfiMem, r);
  else W_FFI_CALL(WFfiII, r);
#endif
}
static void w_ffi_begin(WFfiCall *c, const WFfiArg *ret) {
  c->ng = c->nf = c->ns = 0;
#if defined(__x86_64__)
  if (ret->kind == W_FFI_STRUCT && w_ffi_struct(ret, NULL, NULL, true) > 16) c->g[c->ng++] = (uint64_t)(uintptr_t)c->v[16].w;
#else
  (void)ret;
#endif
}
/* The arguments, `a` the addresses of Limen's. A blocking call's job keeps
   the text and bytes it is lent. */
static void w_ffi_args(const WFfi *d, WFfiCall *c, void **a, WBlock *job, const char *where) {
  w_ffi_begin(c, &d->ret);
  for (int64_t i = 0; i < d->n; i++) {
    const WFfiArg *p = &d->args[i];
    bool rest = d->fixed >= 0 && i >= d->fixed;
    uint64_t *w = c->v[i].w;
    const void *at = NULL;
    switch (p->how) {
    case W_FFI_OUT:
      w[0] = 0;
      at = w;
      break;
    case W_FFI_PLACE:
      if (p->kind == W_FFI_BYTES) {
        WStr **s = (WStr **)*a++;
        at = Bytes_data_mut(s);
        if (job) (void)w_block_keep(job, *s);
      } else {
        w_ffi_value(p, *a++, w, true);
        at = w;
      }
      break;
    case W_FFI_CALLBACK: at = p->p; break;
    case W_FFI_KEPT: at = ((void *const *)p->p)[w_kept_slot(*(WChan **)*a++, where)]; break;
    default: {
      void *v = *a++;
      if (job && (p->kind == W_FFI_STR || p->kind == W_FFI_BYTES)) (void)w_block_keep(job, *(WStr **)v);
      w_ffi_value(p, v, w, true);
      if (p->kind == W_FFI_STRUCT) w_ffi_pass_struct(c, p, w);
      else if (rest && p->kind == W_FFI_F32) {
        float x;
        memcpy(&x, w, 4);
        double y = x;
        memcpy(w, &y, 8);
        w_ffi_pass(c, w[0], 8, true, true);
      } else w_ffi_pass(c, w_ffi_word(p->kind, w), W_FFI_SIZE(p->kind), W_FFI_IS_FLOAT(p->kind), rest);
      continue;
    }
    }
    w_ffi_pass(c, (uint64_t)(uintptr_t)at, 8, false, rest);
  }
}
/* What C left, as Limen's values: the places it was lent, the result, and
   the out-parameters. */
static void w_ffi_results(void *out, const WFfi *d, WFfiCall *c, void **a, WBlock *job) {
  for (int64_t i = 0; i < d->n; i++) {
    const WFfiArg *p = &d->args[i];
    if (p->how == W_FFI_OUT) w_ffi_from_c(p->kind, c->v[i].w, (char *)out + p->off);
    else if (p->how != W_FFI_CALLBACK) {
      void *v = *a++;
      if (p->how == W_FFI_PLACE && p->kind != W_FFI_BYTES) w_ffi_value(p, c->v[i].w, v, false);
    }
  }
  if (job && d->ret.kind == W_FFI_STR) *(WStr **)((char *)out + d->ret.off) = w_block_str(job);
  else if (d->ret.kind) w_ffi_value(&d->ret, c->v[16].w, (char *)out + d->ret.off, false);
}
static void w_ffi_job_run(WBlock *b) {
  WFfiJob *j = (WFfiJob *)b;
  w_ffi_invoke(j->d->fn, &j->c, &j->d->ret, j->c.v[16].w);
  if (j->d->ret.kind == W_FFI_STR) b->res = w_ffi_str((const char *)(uintptr_t)j->c.v[16].w[0]);
}
W_RT void w_ffi_call(void *out, const WFfi *d, WCap *cap, const char *where, void *a0, void *a1, void *a2, void *a3, void *a4, void *a5, void *a6, void *a7, void *a8, void *a9, void *a10, void *a11, void *a12, void *a13, void *a14, void *a15) {
  void *a[16] = { a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15 };
  if (cap) w_foreign_check(cap, d->lib, where);
  if (d->blocking) {
    WFfiJob *j __attribute__((cleanup(w_block_end))) = (WFfiJob *)w_block_new(sizeof(WFfiJob), w_ffi_job_run);
    j->d = d;
    w_ffi_args(d, &j->c, a, &j->h, where);
    w_block_wait(&j->h);
    w_ffi_results(out, d, &j->c, a, &j->h);
    return;
  }
  WFfiCall c;
  w_ffi_args(d, &c, a, NULL, where);
  if (d->lends) {
    /* the Foreign value for callbacks that take one, kept on the task's fiber */
    WFiber *f = w_current();
    WCap *was = f->cb_foreign;
    f->cb_foreign = cap;
    w_ffi_invoke(d->fn, &c, &d->ret, c.v[16].w);
    f->cb_foreign = was;
  } else w_ffi_invoke(d->fn, &c, &d->ret, c.v[16].w);
  w_ffi_results(out, d, &c, a, NULL);
}
/* C calls a callback: a few instructions the own backend writes for each put
   the argument registers at `g` and `f` and come here, with the address of
   the arguments on the stack. A kept one sends its arguments; any other calls
   the Limen function under a panic boundary of its own. Nothing may unwind
   through C's frames, so a panic there ends the program (w_cb_fatal), and so
   does waiting (see w_park). */
W_RT uint64_t w_ffi_called(const WFfiBack *b, const uint64_t *g, const double *f, const char *stack) {
  int64_t ng = 0, nf = 0;
  uint64_t v[16];
  WFfiCall c;
  WFiber *me = NULL;
  const char *was = NULL;
  c.ng = c.nf = c.ns = 0;
  if (b->slot < 0) {
    me = w_cb_fiber(b->where);
    was = me->in_cb;
    me->in_cb = b->where;
    if (b->foreign) c.g[c.ng++] = (uint64_t)(uintptr_t)Cap_dup(me->cb_foreign);
  }
  for (int64_t i = 0; i < b->n; i++) {
    int64_t k = b->params[i].kind;
    uint64_t w;
    if (W_FFI_IS_FLOAT(k) && nf < 8) memcpy(&w, &f[nf++], 8);
    else if (!W_FFI_IS_FLOAT(k) && ng < W_FFI_INTS) w = g[ng++];
    else { memcpy(&w, stack, 8); stack += 8; }
    if (b->slot >= 0) { w_ffi_from_c(k, &w, (char *)v + b->params[i].off); continue; }
    uint64_t x = 0;
    w_ffi_from_c(k, &w, &x);
    w_ffi_pass(&c, k == W_FFI_BOOL || k == W_FFI_STR ? x : w_ffi_word(k, &x), W_FFI_SIZE(k), W_FFI_IS_FLOAT(k), false);
  }
  if (b->slot >= 0) { w_kept_send(b->slot, v); return 0; }
  const WFfiArg ret = { b->ret, 0, 0, 0, NULL };
  uint64_t r[2] = { 0, 0 };
  WCatch k;
  w_catch_init(&k);
  WCatch **slot = &me->catch_top;
  if (_setjmp(k.jb) == 0) {
    WCatch *guard __attribute__((cleanup(w_catch_land), unused)) = &k;
    *slot = &k;
    w_ffi_invoke(b->fn, &c, &ret, r);
    *slot = k.prev;
    w_catch_end(&k);
  } else w_cb_fatal(&k, b->where);
  me->in_cb = was;
  return b->ret == W_FFI_BOOL ? (r[0] & 0xff) != 0 : r[0];
}
#endif /* !LIMEN_ONE */
W_RT WStr *w_ffi_copy(int64_t p, int64_t n, const char *where) {
  if (n < 0) { char m[128]; snprintf(m, sizeof m, "foreign.copy: negative length %lld", (long long)n); w_panic_c(m, where); }
  if (p == 0 && n > 0) w_panic_c("foreign.copy: null pointer", where);
  return Str_from((const char *)(intptr_t)p, n);
}
WHandleEntry *w_handles;
int64_t w_nhandles, w_caphandles;
pthread_mutex_t w_handles_mu = PTHREAD_MUTEX_INITIALIZER;
W_RT int64_t w_handle_random(void) {
  uint64_t r = 0;
#if defined(__APPLE__)
  arc4random_buf(&r, sizeof r);
#else
  FILE *f = fopen("/dev/urandom", "rb");
  if (!f || fread(&r, sizeof r, 1, f) != 1) { struct timeval tv; gettimeofday(&tv, NULL); r ^= (uint64_t)tv.tv_usec * 0x9E3779B97F4A7C15ull ^ (uint64_t)getpid(); }
  if (f) fclose(f);
#endif
  return (int64_t)(r & 0x3FFFFFFFFFFFFFFFull);
}
W_RT WHandleEntry *w_handle_find(int64_t id) {
  for (int64_t i = 0; i < w_nhandles; i++) if (w_handles[i].id == id) return &w_handles[i];
  return NULL;
}
W_RT void w_handle_remove(WHandleEntry *e) { *e = w_handles[--w_nhandles]; }
W_RT int64_t w_handle_new(int64_t ptr) {
  w_from_outside();   /* SQLite */
  pthread_mutex_lock(&w_handles_mu);
  int64_t id;
  do id = w_handle_random(); while (id == 0 || w_handle_find(id));
  if (w_nhandles == w_caphandles) {
    w_caphandles = w_caphandles ? w_caphandles * 2 : 8;
    w_handles = (WHandleEntry *)realloc(w_handles, sizeof(WHandleEntry) * (size_t)w_caphandles);
    if (!w_handles) w_oom();
  }
  w_handles[w_nhandles++] = (WHandleEntry){ id, ptr, 0, false };
  pthread_mutex_unlock(&w_handles_mu);
  return id;
}
W_RT int64_t w_handle_acquire(int64_t id) {
  pthread_mutex_lock(&w_handles_mu);
  WHandleEntry *e = w_handle_find(id);
  int64_t p = 0;
  if (e && !e->closed) { e->uses++; p = e->ptr; }
  pthread_mutex_unlock(&w_handles_mu);
  return p;
}
W_RT int64_t w_handle_release(int64_t id) {
  pthread_mutex_lock(&w_handles_mu);
  WHandleEntry *e = w_handle_find(id);
  int64_t p = 0;
  if (e && e->uses > 0) {
    e->uses--;
    if (e->closed && e->uses == 0) { p = e->ptr; w_handle_remove(e); }
  }
  pthread_mutex_unlock(&w_handles_mu);
  return p;
}
W_RT int64_t w_handle_close(int64_t id) {
  pthread_mutex_lock(&w_handles_mu);
  WHandleEntry *e = w_handle_find(id);
  int64_t p = 0;
  if (e && !e->closed) {
    e->closed = true;
    if (e->uses == 0) { p = e->ptr; w_handle_remove(e); }
  }
  pthread_mutex_unlock(&w_handles_mu);
  return p;
}
W_RT WStr *Cap_foreign_copy(WCap *x, int64_t p, int64_t n, const char *where) {
  if (w_revoked(x)) w_panic_c("foreign: revoked", where);
  if (x->nhosts == 0) w_panic_c("foreign: no library is granted, so C memory cannot be read", where);
  if (n < 0) { char m[128]; snprintf(m, sizeof m, "foreign.copy: negative length %lld", (long long)n); w_panic_c(m, where); }
  if (p == 0 && n > 0) w_panic_c("foreign.copy: null pointer", where);
  return Str_from((const char *)(intptr_t)p, n);
}

/* ---------- Exec: run another program ----------
   The allowlist holds program names exactly as granted (`git`, `/usr/bin/env`)
   or `*`, each followed by the argument prefixes it is limited to, if any:
   `git\nstatus\nremote -v` (w_exec_entry) allows `git status ...` and
   `git remote -v ...`, matched word for word from the first argument.
   Arguments go to the program as a list; no shell is involved. The
   child gets /dev/null as stdin, our working directory, and only the
   environment variables granted with `--grant env=` (plus PATH), so Exec
   cannot read past the Env grant. Its
   stdout comes through a pipe the task waits on without blocking a worker;
   its stderr goes to an unlinked temporary file, so a child that fills one
   stream while we wait on the other cannot deadlock. */
W_RT bool exec_prog_is(const char *e, const char *prog) {
  const char *nl = strchr(e, '\n');
  size_t n = nl ? (size_t)(nl - e) : strlen(e);
  return (n == 1 && e[0] == '*') || (strlen(prog) == n && memcmp(e, prog, n) == 0);
}
/* Do the words of prefix [p, p + pn) (separated by single spaces) equal
   the first arguments? An empty prefix allows any. */
W_RT bool exec_prefix_matches(const char *p, size_t pn, char **args, int64_t nargs) {
  int64_t i = 0;
  size_t at = 0;
  while (at < pn) {
    size_t end = at;
    while (end < pn && p[end] != ' ') end++;
    if (i >= nargs || strlen(args[i]) != end - at || memcmp(args[i], p + at, end - at) != 0) return false;
    i++;
    at = end + 1;
  }
  return true;
}
/* Is `prog` granted, with these arguments (nargs < 0: with some)? */
W_RT bool exec_permits(WCap *x, const char *prog, char **args, int64_t nargs) {
  for (int i = 0; i < x->nhosts; i++) {
    const char *e = x->hosts[i];
    if (!exec_prog_is(e, prog)) continue;
    const char *nl = strchr(e, '\n');
    if (!nl || nargs < 0) return true;
    while (nl) {
      const char *p = nl + 1;
      nl = strchr(p, '\n');
      if (exec_prefix_matches(p, nl ? (size_t)(nl - p) : strlen(p), args, nargs)) return true;
    }
  }
  return false;
}
/* Is the prefix `q` (normalized words) covered by what `x` grants `prog`? */
W_RT bool exec_covers(WCap *x, const char *prog, const char *q) {
  for (int i = 0; i < x->nhosts; i++) {
    const char *e = x->hosts[i];
    if (!exec_prog_is(e, prog)) continue;
    const char *nl = strchr(e, '\n');
    if (!nl) return true;
    while (nl) {
      const char *p = nl + 1;
      nl = strchr(p, '\n');
      size_t pn = nl ? (size_t)(nl - p) : strlen(p);
      if (pn == 0 || (strlen(q) >= pn && memcmp(q, p, pn) == 0 && (q[pn] == 0 || q[pn] == ' '))) return true;
    }
  }
  return false;
}
W_RT WCap *exec_with(WCap *x, char *entry) {
  WCap *c = cap_new(CAP_EXEC);
  w_rv_inherit(c, x);
  c->hosts = (char **)w_raw(sizeof(char *));
  if (entry) { c->hosts[0] = entry; c->nhosts = 1; }
  return c;
}
W_RT WCap *Cap_exec_only(WCap *x, WStr *prog_s) {
  char *prog = w_strndup(prog_s->data, (size_t)prog_s->len);
  if ((size_t)prog_s->len != strlen(prog) || strchr(prog, '\n')) { free(prog); return exec_with(x, NULL); }
  if (strcmp(prog, "*") == 0) {
    for (int i = 0; i < x->nhosts; i++) if (strcmp(x->hosts[i], "*") == 0) return exec_with(x, prog);
    free(prog);
    return exec_with(x, NULL);
  }
  /* the program with every prefix granted for it, or with none if one
     entry allows any arguments */
  WBuf b; buf_init(&b);
  bool found = false;
  for (int i = 0; i < x->nhosts; i++) {
    const char *e = x->hosts[i];
    if (!exec_prog_is(e, prog)) continue;
    const char *nl = strchr(e, '\n');
    if (!nl) { free(b.p); return exec_with(x, prog); }
    found = true;
    buf_puts(&b, nl);
  }
  if (!found) { free(b.p); free(prog); return exec_with(x, NULL); }
  WStr *rest = buf_take(&b);
  char *entry = (char *)w_raw(strlen(prog) + (size_t)rest->len + 1);
  memcpy(entry, prog, strlen(prog));
  memcpy(entry + strlen(prog), rest->data, (size_t)rest->len);
  entry[strlen(prog) + (size_t)rest->len] = 0;
  Str_drop(rest);
  free(prog);
  return exec_with(x, entry);
}
/* `exec.only_args(program, prefixes)`: the prefixes `x` covers for it */
W_RT WCap *Cap_exec_only_args(WCap *x, WStr *prog_s, L_Str *qs) {
  char *prog = w_strndup(prog_s->data, (size_t)prog_s->len);
  if ((size_t)prog_s->len != strlen(prog) || strchr(prog, '\n') || strcmp(prog, "*") == 0) { free(prog); return exec_with(x, NULL); }
  WBuf b; buf_init(&b);
  buf_puts(&b, prog);
  bool any = false;
  for (int64_t i = 0; i < qs->len; i++) {
    WStr *q = qs->data[i];
    if (memchr(q->data, 0, (size_t)q->len) || memchr(q->data, '\n', (size_t)q->len)) continue;
    /* its words, separated by single spaces */
    WBuf w; buf_init(&w);
    int64_t at = 0;
    while (at < q->len) {
      while (at < q->len && q->data[at] == ' ') at++;
      int64_t end = at;
      while (end < q->len && q->data[end] != ' ') end++;
      if (end > at) { if (w.len > 0) buf_puts(&w, " "); buf_putn(&w, q->data + at, end - at); }
      at = end;
    }
    WStr *ws = buf_take(&w);
    char *norm = w_strndup(ws->data, (size_t)ws->len);
    Str_drop(ws);
    if (exec_covers(x, prog, norm)) { buf_puts(&b, "\n"); buf_puts(&b, norm); any = true; }
    free(norm);
  }
  WStr *e = buf_take(&b);
  char *entry = any ? w_strndup(e->data, (size_t)e->len) : NULL;
  Str_drop(e);
  free(prog);
  return exec_with(x, entry);
}
#ifndef LIMEN_ONE /* running programs: the WebAssembly build has its own (end of this file) */
/* A program whose task was cancelled: told to stop (SIGTERM), killed if it
   has not within 5 s, and collected either way, by a thread of its own so
   the task unwinds at once. */
static void *w_exec_reap(void *p) {
  pid_t pid = (pid_t)(intptr_t)p;
  for (int i = 0; i < 500; i++) {
    pid_t r = waitpid(pid, NULL, WNOHANG);
    if (r == pid || (r < 0 && errno != EINTR)) return NULL;
    usleep(10000);
  }
  kill(pid, SIGKILL);
  while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
  return NULL;
}
static void w_exec_stop(pid_t pid) {
  kill(pid, SIGTERM);
  pthread_t th;
  if (pthread_create(&th, NULL, w_exec_reap, (void *)(intptr_t)pid) == 0) { pthread_detach(th); return; }
  kill(pid, SIGKILL);
  while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
}
#ifdef LIMEN_TOOL
/* What `limen run --watch` (selfhost/watch.lmn) runs programs with, as
   programs of these names, which only `limen` itself has:
     limen:start PROGRAM ARGS...  start it with this process's terminal,
                                  stdin and environment, and go on; its
                                  process id is the output
     limen:look PID               its exit status once it has ended, which
                                  collects it; no output while it runs
     limen:stop PID               SIGTERM, SIGKILL if it runs 5 s later;
                                  back when it has ended
     limen:end PID                the same, for when this process was told
                                  to stop: a Ctrl-C told the program too,
                                  and a second signal would cut short its
                                  own stopping, so then none is sent for 5 s */
static bool w_tool_ended(pid_t pid, int *status) {
  pid_t r = waitpid(pid, status, WNOHANG);
  return r == pid || (r < 0 && errno != EINTR);
}
static bool w_tool_ends(pid_t pid) {
  int status;
  for (int i = 0; i < 1000; i++) {
    if (w_tool_ended(pid, &status)) return true;
    w_nap(5);
  }
  return false;
}
static bool w_tool_ctrl_c(void) {
  if (__atomic_load_n(&w_stop_seen, __ATOMIC_SEQ_CST) != SIGINT) return false;
  int tty = open("/dev/tty", O_RDONLY | O_CLOEXEC | O_NOCTTY);
  if (tty < 0) return false;
  bool front = tcgetpgrp(tty) == getpgrp();
  close(tty);
  return front;
}
static void w_tool_int(WBuf *b, int n) {
  char s[16];
  snprintf(s, sizeof s, "%d", n);
  buf_puts(b, s);
}
static WIo w_tool_child(const char *what, char **args, int64_t nargs) {
  WBuf b; buf_init(&b);
  int rc = EINVAL;
  if (strcmp(what, "start") == 0 && nargs > 0) {
    w_out_release_all();
    fflush(stdout);
    fflush(stderr);
    for (int fd = 0; fd <= 2; fd++) {
      int fl = fcntl(fd, F_GETFL);
      if (fl >= 0 && (fl & O_NONBLOCK)) fcntl(fd, F_SETFL, fl & ~O_NONBLOCK);
    }
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawnattr_t sa;
    posix_spawnattr_init(&sa);
    short flags = POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF;
#ifdef POSIX_SPAWN_CLOEXEC_DEFAULT
    flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
    for (int fd = 0; fd <= 2; fd++) posix_spawn_file_actions_addinherit_np(&fa, fd);
#endif
    posix_spawnattr_setflags(&sa, flags);
    sigset_t set;
    sigemptyset(&set);
    posix_spawnattr_setsigmask(&sa, &set);
    sigaddset(&set, SIGPIPE);
    posix_spawnattr_setsigdefault(&sa, &set);
    pid_t pid;
    rc = posix_spawnp(&pid, args[0], &fa, &sa, args, environ);
    posix_spawnattr_destroy(&sa);
    posix_spawn_file_actions_destroy(&fa);
    if (rc == 0) w_tool_int(&b, (int)pid);
  } else if (nargs == 1 && atoll(args[0]) > 1) {
    pid_t pid = (pid_t)atoll(args[0]);
    int status = 0;
    rc = 0;
    if (strcmp(what, "look") == 0) {
      if (w_tool_ended(pid, &status))
        w_tool_int(&b, WIFEXITED(status) ? WEXITSTATUS(status) : WIFSIGNALED(status) ? 128 + WTERMSIG(status) : 1);
    } else if (!(strcmp(what, "end") == 0 && w_tool_ctrl_c() && w_tool_ends(pid)) && !w_tool_ended(pid, &status)) {
      kill(pid, SIGTERM);
      if (!w_tool_ends(pid)) {
        kill(pid, SIGKILL);
        while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
      }
    }
  }
  if (rc != 0) {
    buf_puts(&b, strerror(rc));
    return (WIo){ w_io_kind(rc), NULL, buf_take(&b), NULL };
  }
  WProc *p = (WProc *)w_raw(sizeof(WProc));
  p->code = 0;
  p->out = buf_take(&b);
  buf_init(&b);
  p->err = buf_take(&b);
  return io_ok_ptr(p);
}
#endif
/* What run and start share. The program and its arguments for C, when they
   are allowed; else false, and why in *no. */
static void w_exec_args_free(char **argv) {
  for (char **a = argv; *a; a++) free(*a);
  free(argv);
}
static bool w_exec_args(WCap *x, WStr *prog_s, L_Str *args, char **prog_to, char ***argv_to, WIo *no) {
  if (w_revoked(x)) { *no = io_err(1, "exec: revoked"); return false; }
  if (memchr(prog_s->data, 0, (size_t)prog_s->len)) { *no = io_err(2, "exec: the program name contains a NUL byte"); return false; }
  for (int64_t i = 0; i < args->len; i++)
    if (memchr(args->data[i]->data, 0, (size_t)args->data[i]->len)) { *no = io_err(2, "exec: an argument contains a NUL byte"); return false; }
  char *prog = w_strndup(prog_s->data, (size_t)prog_s->len);
  char **argv = (char **)w_raw(sizeof(char *) * (size_t)(args->len + 2));
  argv[0] = prog;
  for (int64_t i = 0; i < args->len; i++) argv[i + 1] = w_strndup(args->data[i]->data, (size_t)args->data[i]->len);
  argv[args->len + 1] = NULL;
  if (!exec_permits(x, prog, argv + 1, args->len)) {
    WBuf b; buf_init(&b);
    buf_puts(&b, "exec: `"); buf_puts(&b, prog);
    buf_puts(&b, exec_permits(x, prog, NULL, -1) ? "` is not granted with these arguments" : "` is not granted");
    w_exec_args_free(argv);
    *no = (WIo){ 1, NULL, buf_take(&b), NULL };
    return false;
  }
  *prog_to = prog;
  *argv_to = argv;
  return true;
}
/* A file without a name for its stderr, in the temporary directory the
   sandbox lets this process write (w_sb_tmpdir): TMPDIR, else on macOS the
   user's own, else /tmp. Descriptors are close-on-exec from birth where the
   system allows, so a program spawned at the same moment by another worker
   cannot inherit our pipe and hold it open; on macOS the spawn closes
   everything else anyway. */
static int w_exec_errfd(void) {
  const char *tmp = getenv("TMPDIR");
#ifdef __APPLE__
  char user[1024];
  if ((!tmp || !tmp[0]) && confstr(_CS_DARWIN_USER_TEMP_DIR, user, sizeof user) > 0) tmp = user;
#endif
  char tpl[1100];
  snprintf(tpl, sizeof tpl, "%s/limen-exec-XXXXXX", tmp && tmp[0] ? tmp : "/tmp");
#ifdef __APPLE__
  int fd = mkstemp(tpl);
  if (fd >= 0) fcntl(fd, F_SETFD, FD_CLOEXEC);
#else
  int fd = mkostemp(tpl, O_CLOEXEC);
#endif
  if (fd >= 0) unlink(tpl);
  return fd;
}
static int w_exec_pipe(int to[2]) {
#ifdef __APPLE__
  if (pipe(to) != 0) return -1;
  fcntl(to[0], F_SETFD, FD_CLOEXEC);
  fcntl(to[1], F_SETFD, FD_CLOEXEC);
  return 0;
#else
  return pipe2(to, O_CLOEXEC);
#endif
}
/* its environment: PATH and the variables the Env grant names */
static char **w_exec_env(void) {
  int n = 0;
  for (char **e = environ; *e; e++) n++;
  char **envp = (char **)w_raw(sizeof(char *) * (size_t)(n + 1));
  n = 0;
  for (char **e = environ; *e; e++) {
    const char *eq = strchr(*e, '=');
    if (!eq) continue;
    size_t kl = (size_t)(eq - *e);
    bool keep = kl == 4 && strncmp(*e, "PATH", 4) == 0;
    for (int i = 0; i < g_nenv && !keep; i++)
      keep = strcmp(g_env[i], "*") == 0 || (strlen(g_env[i]) == kl && strncmp(g_env[i], *e, kl) == 0);
    if (keep) envp[n++] = *e;
  }
  envp[n] = NULL;
  return envp;
}
W_RT WIo Cap_exec_run(WCap *x, WStr *prog_s, L_Str *args) {
  char *prog, **argv;
  WIo res;
  if (!w_exec_args(x, prog_s, args, &prog, &argv, &res)) return res;
#ifdef LIMEN_TOOL
  if (strncmp(prog, "limen:", 6) == 0) {
    res = w_tool_child(prog + 6, argv + 1, args->len);
    w_exec_args_free(argv);
    return res;
  }
#endif
  int errfd = w_exec_errfd();
  int out[2] = { -1, -1 };
  char **envp = NULL;
  int stopped = 0;   /* the task was cancelled while the program ran */
  if (errfd < 0 || w_exec_pipe(out) != 0) { res = w_errno_io(); goto done; }
  envp = w_exec_env();
  posix_spawn_file_actions_t fa;
  posix_spawn_file_actions_init(&fa);
  posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
  posix_spawn_file_actions_adddup2(&fa, out[1], 1);
  posix_spawn_file_actions_adddup2(&fa, errfd, 2);
  posix_spawnattr_t sa;
  posix_spawnattr_init(&sa);
#ifdef POSIX_SPAWN_CLOEXEC_DEFAULT
  posix_spawnattr_setflags(&sa, POSIX_SPAWN_CLOEXEC_DEFAULT);
#endif
  pid_t pid;
  int rc = posix_spawnp(&pid, prog, &fa, &sa, argv, envp);
  posix_spawnattr_destroy(&sa);
  posix_spawn_file_actions_destroy(&fa);
  close(out[1]); out[1] = -1;
  if (rc != 0) {
    WBuf b; buf_init(&b);
    buf_puts(&b, "exec: cannot run `"); buf_puts(&b, prog); buf_puts(&b, "`: "); buf_puts(&b, strerror(rc));
    res = (WIo){ w_io_kind(rc), NULL, buf_take(&b), NULL };
    goto done;
  }
  {
    WBuf ob; buf_init(&ob);
    char *chunk = (char *)w_raw(65536);   /* on the heap: task stacks are small */
    fcntl(out[0], F_SETFL, fcntl(out[0], F_GETFL) | O_NONBLOCK);
    for (;;) {
      ssize_t n = read(out[0], chunk, 65536);
      if (n > 0) { buf_putn(&ob, chunk, n); continue; }
      if (n == 0) break;
      if (errno == EINTR) continue;
      if (errno == EAGAIN || errno == EWOULDBLOCK) {
        int w = w_wait_fd(out[0], 0);
        /* cancelled, and not only running a `defer` on the way out */
        if (w == -2 && !w_current()->unwinding) { stopped = 1; break; }
        if (w < 0) fcntl(out[0], F_SETFL, fcntl(out[0], F_GETFL) & ~O_NONBLOCK);
        continue;
      }
      break;
    }
    free(chunk);
    w_sock_release_fd(out[0]); out[0] = -1;
    /* most programs end right after closing their output: look for that a
       few times, then nap between looks, for one that closed it and goes on */
    int status = 0;
    for (int i = 0; !stopped; i++) {
      pid_t r = waitpid(pid, &status, w_current()->unwinding ? 0 : WNOHANG);
      if (r == pid || (r < 0 && errno != EINTR)) break;
      if (i < 100) usleep(50);
      else if (w_nap(i < 200 ? 1 : 20) == -2) stopped = 1;
    }
    if (stopped) { w_exec_stop(pid); free(ob.p); goto done; }
    lseek(errfd, 0, SEEK_SET);
    WStr *e = read_fd(errfd);
    WProc *p = (WProc *)w_raw(sizeof(WProc));
    p->code = WIFEXITED(status) ? WEXITSTATUS(status) : WIFSIGNALED(status) ? 128 + WTERMSIG(status) : 1;
    p->out = buf_take(&ob);
    p->err = e;
    res = io_ok_ptr(p);
  }
done:
  if (out[0] >= 0) close(out[0]);
  if (out[1] >= 0) close(out[1]);
  if (errfd >= 0) close(errfd);
  free(envp);
  w_exec_args_free(argv);
  if (stopped) w_cancel_unwind();
  return res;
}
/* `exec.start(program, args)`: a program that runs beside this one, as a
   Process. Its stdin and stdout are pipes, each a Conn of its own, so that
   what holds for a connection's tasks holds for them: one that waits parks,
   and one that closes wakes the other. Its stderr goes to a file without a
   name, as run's does, for `wait` to read. The last holder gone, it is
   stopped as a cancelled run is. */
typedef struct WChild {
  int refs;                    /* the Process, and the thread that kills it after `stop` */
  pthread_mutex_t mu;          /* pid is ours to signal only while !ended */
  pid_t pid;
  int ended, stopped, status, errfd;
  WCap *in, *out;
} WChild;
static void w_child_unref(WChild *p) {
  if (__atomic_sub_fetch(&p->refs, 1, __ATOMIC_SEQ_CST) > 0) return;
  pthread_mutex_destroy(&p->mu);
  free(p);
}
/* Has it ended? Collects it when it has. */
static bool w_child_ended(WChild *p) {
  pthread_mutex_lock(&p->mu);
  if (!p->ended) {
    int status = 0;
    pid_t r = waitpid(p->pid, &status, WNOHANG);
    if (r == p->pid || (r < 0 && errno != EINTR)) { p->ended = 1; p->status = status; }
  }
  bool e = p->ended;
  pthread_mutex_unlock(&p->mu);
  return e;
}
static void w_child_signal(WChild *p, int sig) {
  pthread_mutex_lock(&p->mu);
  if (!p->ended) kill(p->pid, sig);
  pthread_mutex_unlock(&p->mu);
}
static void *w_child_kill_later(void *v) {
  WChild *p = (WChild *)v;
  for (int i = 0; i < 500 && !w_child_ended(p); i++) usleep(10000);
  w_child_signal(p, SIGKILL);
  w_child_unref(p);
  return NULL;
}
W_RT void w_child_drop(struct WChild *p) {
  Cap_drop(p->in);
  Cap_drop(p->out);
  if (p->errfd >= 0) close(p->errfd);
  if (!w_child_ended(p)) {
    /* from here on its pid is w_exec_stop's, not that of `stop`'s thread */
    pthread_mutex_lock(&p->mu);
    bool mine = !p->ended;
    p->ended = 1;
    pthread_mutex_unlock(&p->mu);
    if (mine) w_exec_stop(p->pid);
  }
  w_child_unref(p);
}
static WCap *w_child_pipe(WCap *x, int fd) {
  WCap *c = cap_new(CAP_CONN);
  w_nonblock(fd);
  c->fd = fd;
  c->pipe = 1;
#ifdef F_SETPIPE_SZ
  fcntl(fd, F_SETPIPE_SZ, 1 << 20);   /* fewer turns for much data; as large as it is when not allowed */
#endif
  w_rv_inherit(c, x);
  return c;
}
W_RT WIo Cap_exec_start(WCap *x, WStr *prog_s, L_Str *args) {
  char *prog, **argv;
  WIo res;
  if (!w_exec_args(x, prog_s, args, &prog, &argv, &res)) return res;
  int in[2] = { -1, -1 }, out[2] = { -1, -1 };
  char **envp = NULL;
  int errfd = w_exec_errfd();
  if (errfd < 0 || w_exec_pipe(in) != 0 || w_exec_pipe(out) != 0) { res = w_errno_io(); goto done; }
  envp = w_exec_env();
  posix_spawn_file_actions_t fa;
  posix_spawn_file_actions_init(&fa);
  posix_spawn_file_actions_adddup2(&fa, in[0], 0);
  posix_spawn_file_actions_adddup2(&fa, out[1], 1);
  posix_spawn_file_actions_adddup2(&fa, errfd, 2);
  posix_spawnattr_t sa;
  posix_spawnattr_init(&sa);
  /* a program at the end of a pipe expects SIGPIPE, which this one ignores */
  short flags = POSIX_SPAWN_SETSIGDEF;
#ifdef POSIX_SPAWN_CLOEXEC_DEFAULT
  flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif
  posix_spawnattr_setflags(&sa, flags);
  sigset_t set;
  sigemptyset(&set);
  sigaddset(&set, SIGPIPE);
  posix_spawnattr_setsigdefault(&sa, &set);
  pid_t pid;
  int rc = posix_spawnp(&pid, prog, &fa, &sa, argv, envp);
  posix_spawnattr_destroy(&sa);
  posix_spawn_file_actions_destroy(&fa);
  if (rc != 0) {
    WBuf b; buf_init(&b);
    buf_puts(&b, "exec: cannot run `"); buf_puts(&b, prog); buf_puts(&b, "`: "); buf_puts(&b, strerror(rc));
    res = (WIo){ w_io_kind(rc), NULL, buf_take(&b), NULL };
    goto done;
  }
  {
    WChild *p = (WChild *)w_raw(sizeof *p);
    memset(p, 0, sizeof *p);
    p->refs = 1;
    pthread_mutex_init(&p->mu, NULL);
    p->pid = pid;
    p->errfd = errfd;
    p->in = w_child_pipe(x, in[1]);
    p->out = w_child_pipe(x, out[0]);
    errfd = in[1] = out[0] = -1;
    WCap *c = cap_new(CAP_PROCESS);
    w_rv_inherit(c, x);
    c->child = p;
    res = io_ok_ptr(c);
  }
done:
  for (int i = 0; i < 2; i++) { if (in[i] >= 0) close(in[i]); if (out[i] >= 0) close(out[i]); }
  if (errfd >= 0) close(errfd);
  free(envp);
  w_exec_args_free(argv);
  return res;
}
/* a Conn's errors in a Process's words */
static WIo w_child_said(WCap *c, WIo r, const char *closed, const char *twice) {
  int kind = r.kind;
  if (kind != W_IO_FAILED && kind != W_IO_CLOSED) return r;
  const char *m = w_revoked(c) ? "exec: revoked" : strncmp(r.msg->data, "connection is closed", 20) == 0 ? closed
    : strncmp(r.msg->data, "another task", 12) == 0 ? twice : strcmp(r.msg->data, strerror(EPIPE)) == 0 ? "exec: the program reads no more of its input" : NULL;
  if (!m) return r;
  Str_drop(r.msg);
  return io_err(w_revoked(c) ? W_IO_DENIED : kind, m);
}
#define W_CHILD_READING "exec: another task is already reading this program's output"
W_RT WIo Cap_process_read(WCap *c) { return w_child_said(c, Cap_conn_read(c->child->out), "exec: the program's output is closed", W_CHILD_READING); }
W_RT WIo Cap_process_write(WCap *c, WStr *s) { return w_child_said(c, Cap_conn_write(c->child->in, s), "exec: the program's input is closed", "exec: another task is already writing this program's input"); }
W_RT void Cap_process_close_input(WCap *c) { Cap_sock_close(c->child->in); }
/* All of its output from here on when n < 0, else n bytes, fewer at the end.
   0, or -1 when there is an error in *r, or -2 when the task is cancelled:
   what was read is freed then. */
static int w_child_take(WCap *out, int64_t n, WStr **to, WIo *r) {
  int fd = w_sock_enter(out);
  if (fd < 0) { *r = io_err(2, "connection is closed"); return -1; }
  int held = 0, end = 0;
  if (!w_sock_claim(&out->reading, &held)) { w_sock_leave(out); *r = io_err(2, "another task"); return -1; }
  int64_t cap = n >= 0 ? n : 65536, got = 0;
  WStr *s = Str_new(cap);
  while (n < 0 || got < n) {
    if (got == cap) {
      WStr *more = Str_new(cap *= 2);
      memcpy(more->data, s->data, (size_t)got);
      Str_drop(s); s = more;
    }
    ssize_t k = w_sock_closing(out) ? 0 : read(fd, s->data + got, (size_t)(cap - got));
    if (k > 0) { got += k; continue; }
    if (k == 0) break;
    if (errno == EINTR) continue;
    if (errno != EAGAIN && errno != EWOULDBLOCK) { *r = io_err(2, strerror(errno)); end = -1; break; }
    int w = w_wait_fd(fd, 0);
    if (w == -2 && !w_current()->unwinding) { end = -2; break; }
    if (w < 0) w_nap(1);   /* in a `defer` of a cancelled task */
  }
  w_sock_unclaim(&out->reading, held);
  w_sock_leave(out);
  if (end) { Str_drop(s); return end; }
  s->len = got;
  s->data[got] = 0;
  *to = s;
  return 0;
}
W_RT WIo Cap_process_read_full(WCap *c, int64_t n) {
  if (n < 0 || n > W_READ_AT_MAX) return io_err(2, "exec: read_full reads 0 to 64 MB at a time");
  WStr *s = NULL;
  WIo r;
  int e = w_child_take(c->child->out, n, &s, &r);
  if (e == -2) w_cancel_unwind();
  return e == 0 ? io_ok(s) : w_child_said(c, r, "exec: the program's output is closed", W_CHILD_READING);
}
W_RT void Cap_process_stop(WCap *c) {
  WChild *p = c->child;
  if (__atomic_exchange_n(&p->stopped, 1, __ATOMIC_SEQ_CST)) return;
  w_child_signal(p, SIGTERM);
  /* what it started may hold its output open for long: nobody waits for that */
  Cap_sock_close(p->in);
  Cap_sock_close(p->out);
  __atomic_fetch_add(&p->refs, 1, __ATOMIC_SEQ_CST);
  pthread_t th;
  if (pthread_create(&th, NULL, w_child_kill_later, p) == 0) { pthread_detach(th); return; }
  w_child_signal(p, SIGKILL);
  w_child_unref(p);
}
W_RT WIo Cap_process_wait(WCap *c) {
  WChild *p = c->child;
  WStr *rest = NULL;
  WIo r;
  Cap_sock_close(p->in);
  if (__atomic_load_n(&p->stopped, __ATOMIC_SEQ_CST) || w_sock_closing(p->out)) rest = Str_from("", 0);
  else {
    int e = w_child_take(p->out, -1, &rest, &r);
    if (e == -2) w_cancel_unwind();
    if (e != 0 && !w_sock_closing(p->out)) return w_child_said(c, r, "", W_CHILD_READING);
    if (e != 0) { Str_drop(r.msg); rest = Str_from("", 0); }
  }
  for (int i = 0; !w_child_ended(p); i++) {
    if (i < 100) { usleep(50); continue; }
    if (w_nap(i < 200 ? 1 : 20) != -2) continue;
    if (w_current()->unwinding) usleep(1000);
    else { Str_drop(rest); w_cancel_unwind(); }
  }
  /* the end of what it wrote to stderr: all a long run said is too much */
  struct stat st;
  int64_t size = fstat(p->errfd, &st) == 0 ? st.st_size : 0, from = size > (1 << 20) ? size - (1 << 20) : 0;
  WStr *said = Str_new(size - from);
  ssize_t k = pread(p->errfd, said->data, (size_t)(size - from), (off_t)from);
  said->len = k > 0 ? k : 0;
  said->data[said->len] = 0;
  WProc *o = (WProc *)w_raw(sizeof *o);
  o->code = WIFEXITED(p->status) ? WEXITSTATUS(p->status) : WIFSIGNALED(p->status) ? 128 + WTERMSIG(p->status) : 1;
  o->out = rest;
  o->err = said;
  return io_ok_ptr(o);
}
/* `exec.replace(program, args)`: this process becomes `program`, as execve
   does, so it gets the terminal, stdin, the exit status and the signals,
   and no task of this program runs again. The grants, the environment
   (PATH and what the Env grant names) and the PATH search are Exec.run's.
   What stdout has buffered is written first; SIGPIPE, the signal mask and
   blocking descriptors are put back as a fresh process expects them. It
   returns only when the program cannot be started. */
W_RT WIo Cap_exec_replace(WCap *x, WStr *prog_s, L_Str *args) {
  if (w_revoked(x)) return io_err(1, "exec: revoked");
  if (memchr(prog_s->data, 0, (size_t)prog_s->len)) return io_err(2, "exec: the program name contains a NUL byte");
  for (int64_t i = 0; i < args->len; i++)
    if (memchr(args->data[i]->data, 0, (size_t)args->data[i]->len)) return io_err(2, "exec: an argument contains a NUL byte");
  char *prog = w_strndup(prog_s->data, (size_t)prog_s->len);
  char **argv = (char **)w_raw(sizeof(char *) * (size_t)(args->len + 2));
  argv[0] = prog;
  for (int64_t i = 0; i < args->len; i++) argv[i + 1] = w_strndup(args->data[i]->data, (size_t)args->data[i]->len);
  argv[args->len + 1] = NULL;
  WIo res;
  if (!exec_permits(x, prog, argv + 1, args->len)) {
    WBuf b; buf_init(&b);
    buf_puts(&b, "exec: `"); buf_puts(&b, prog);
    buf_puts(&b, exec_permits(x, prog, NULL, -1) ? "` is not granted with these arguments" : "` is not granted");
    res = (WIo){ 1, NULL, buf_take(&b), NULL };
    goto done;
  }
  int nenvp = 0;
  for (char **e = environ; *e; e++) nenvp++;
  char **envp = (char **)w_raw(sizeof(char *) * (size_t)(nenvp + 1));
  const char *path = NULL;
  nenvp = 0;
  for (char **e = environ; *e; e++) {
    const char *eq = strchr(*e, '=');
    if (!eq) continue;
    size_t kl = (size_t)(eq - *e);
    bool is_path = kl == 4 && strncmp(*e, "PATH", 4) == 0, keep = is_path;
    if (is_path) path = eq + 1;
    for (int i = 0; i < g_nenv && !keep; i++)
      keep = strcmp(g_env[i], "*") == 0 || (strlen(g_env[i]) == kl && strncmp(g_env[i], *e, kl) == 0);
    if (keep) envp[nenvp++] = *e;
  }
  envp[nenvp] = NULL;
  w_out_release_all();
  fflush(stdout);
  fflush(stderr);
  for (int fd = 0; fd <= 2; fd++) {
    int fl = fcntl(fd, F_GETFL);
    if (fl >= 0 && (fl & O_NONBLOCK)) fcntl(fd, F_SETFL, fl & ~O_NONBLOCK);
  }
  sigset_t none, saved;
  sigemptyset(&none);
  pthread_sigmask(SIG_SETMASK, &none, &saved);
  signal(SIGPIPE, SIG_DFL);
  int err = ENOENT;
  if (strchr(prog, '/')) {
    execve(prog, argv, envp);
    err = errno;
  } else {
    /* the PATH search execvp does, over the PATH the child gets */
    const char *dirs = path && path[0] ? path : "/usr/bin:/bin";
    bool denied = false;
    while (1) {
      const char *colon = strchr(dirs, ':');
      size_t dl = colon ? (size_t)(colon - dirs) : strlen(dirs);
      size_t n = (dl ? dl : 1) + 1 + strlen(prog) + 1;
      char *full = (char *)w_raw(n);
      snprintf(full, n, "%.*s/%s", (int)(dl ? dl : 1), dl ? dirs : ".", prog);
      execve(full, argv, envp);
      if (errno == EACCES) denied = true;
      else if (errno != ENOENT && errno != ENOTDIR) err = errno;
      free(full);
      if (!colon) break;
      dirs = colon + 1;
    }
    if (denied && err == ENOENT) err = EACCES;
  }
  signal(SIGPIPE, SIG_IGN);
  pthread_sigmask(SIG_SETMASK, &saved, NULL);
  free(envp);
  {
    WBuf b; buf_init(&b);
    buf_puts(&b, "exec: cannot run `"); buf_puts(&b, prog); buf_puts(&b, "`: "); buf_puts(&b, strerror(err));
    res = (WIo){ w_io_kind(err), NULL, buf_take(&b), NULL };
  }
done:
  for (int64_t i = 0; i <= args->len; i++) free(argv[i]);
  free(argv);
  return res;
}

#endif /* !LIMEN_ONE */
W_RT int64_t w_find_bytes(const char *d, int64_t n, const char *pat, int64_t from) {
  int64_t m = (int64_t)strlen(pat);
  for (int64_t i = from; i + m <= n; i++) if (memcmp(d + i, pat, (size_t)m) == 0) return i;
  return -1;
}
W_RT void w_trim_sp(const char *d, int64_t *a, int64_t *b) {
  while (*a < *b && (d[*a] == ' ' || d[*a] == '\t')) (*a)++;
  while (*b > *a && (d[*b - 1] == ' ' || d[*b - 1] == '\t')) (*b)--;
}
W_RT void w_http_free(WHttp *h) {
  for (int i = 0; i < h->n; i++) { Str_drop(h->names[i]); Str_drop(h->values[i]); }
  free(h->names); free(h->values);
  if (h->body) Str_drop(h->body);
  free(h);
}
W_RT WIo w_http_fail(WHttp *h, const char *m) { w_http_free(h); return io_err(W_IO_FAILED, m); }
/* the server closed the connection in the middle of the response */
static WIo w_http_cut(WHttp *h, const char *m) { w_http_free(h); return io_err(W_IO_CLOSED, m); }

/* cut: the TLS stream ended without a close message (this is its error
   text), so a body that runs until the close may be incomplete and is
   refused; one framed by Content-Length or chunks is checked as usual. */
W_RT WIo w_http_parse(const char *d, int64_t n, const char *cut) {
  /* bounded, so a hostile server cannot make the header merging quadratic */
  int64_t e = w_find_bytes(d, n < 65536 + 4 ? n : 65536 + 4, "\r\n\r\n", 0);
  if (e > 65536 || (e < 0 && n > 65536)) return io_err(2, "http: response headers larger than 64 KiB");
  if (e < 0) return io_err(W_IO_CLOSED, "http: incomplete response headers");
  int64_t lines = 1;
  for (int64_t k = 0; k < e; k++) if (d[k] == '\n') lines++;
  if (lines > 1000 + 1) return io_err(2, "http: more than 1000 response headers");
  WHttp *h = (WHttp *)w_raw(sizeof(WHttp));
  memset(h, 0, sizeof *h);
  /* lines of the head, split on \n with a trailing \r removed */
  int64_t pos = 0; bool first = true;
  while (pos <= e) {
    int64_t nl = w_find_bytes(d, e, "\n", pos);
    int64_t end = nl < 0 ? e : nl;
    int64_t le = end;
    if (le > pos && d[le - 1] == '\r') le--;
    const char *l = d + pos; int64_t ll = le - pos;
    if (first) {
      bool ok = ll >= 12 && memcmp(l, "HTTP/1.", 7) == 0 && l[8] == ' ' && (ll == 12 || l[12] == ' ');
      for (int k = 9; ok && k < 12; k++) ok = l[k] >= '0' && l[k] <= '9';
      if (!ok) return w_http_fail(h, "http: malformed status line");
      h->status = (l[9] - '0') * 100 + (l[10] - '0') * 10 + (l[11] - '0');
      first = false;
    } else {
      const char *colon = memchr(l, ':', (size_t)ll);
      if (!colon) return w_http_fail(h, "http: malformed header line");
      int64_t na = 0, nb = colon - l, va = nb + 1, vb = ll;
      w_trim_sp(l, &na, &nb); w_trim_sp(l, &va, &vb);
      WStr *name = Str_from(l + na, nb - na);
      for (int64_t k = 0; k < name->len; k++) if (name->data[k] >= 'A' && name->data[k] <= 'Z') name->data[k] = (char)(name->data[k] + 32);
      int found = -1;
      for (int k = 0; k < h->n; k++) if (h->names[k]->len == name->len && memcmp(h->names[k]->data, name->data, (size_t)name->len) == 0) found = k;
      if (found >= 0) {
        WBuf b; buf_init(&b);
        buf_putn(&b, h->values[found]->data, h->values[found]->len);
        buf_puts(&b, ", ");
        buf_putn(&b, l + va, vb - va);
        Str_drop(h->values[found]);
        h->values[found] = buf_take(&b);
        Str_drop(name);
      } else {
        h->names = (WStr **)w_realloc(h->names, sizeof(WStr *) * (size_t)(h->n + 1));
        h->values = (WStr **)w_realloc(h->values, sizeof(WStr *) * (size_t)(h->n + 1));
        h->names[h->n] = name;
        h->values[h->n] = Str_from(l + va, vb - va);
        h->n++;
      }
    }
    if (nl < 0) break;
    pos = nl + 1;
  }
  const char *raw = d + e + 4; int64_t rn = n - e - 4;
  WStr *te = NULL, *cl = NULL;
  for (int k = 0; k < h->n; k++) {
    if (h->names[k]->len == 17 && memcmp(h->names[k]->data, "transfer-encoding", 17) == 0) te = h->values[k];
    if (h->names[k]->len == 14 && memcmp(h->names[k]->data, "content-length", 14) == 0) cl = h->values[k];
  }
  bool chunked = false;
  if (te) {
    char *low = w_strndup(te->data, (size_t)te->len);
    lower_ascii(low);
    chunked = w_find_bytes(low, (int64_t)strlen(low), "chunked", 0) >= 0;
    free(low);
  }
  if (chunked) {
    WBuf b; buf_init(&b);
    int64_t p = 0;
    for (;;) {
      int64_t eol = w_find_bytes(raw, rn, "\r\n", p);
      if (eol < 0) { free(b.p); return w_http_cut(h, "http: truncated chunked body"); }
      int64_t sa = p, sb = eol;
      const char *semi = memchr(raw + p, ';', (size_t)(eol - p));
      if (semi) sb = semi - raw;
      w_trim_sp(raw, &sa, &sb);
      int64_t size = 0; bool ok = sb > sa && sb - sa <= 15;
      for (int64_t k = sa; ok && k < sb; k++) {
        char c = raw[k];
        int v = c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 87 : c >= 'A' && c <= 'F' ? c - 55 : -1;
        if (v < 0) ok = false; else size = size * 16 + v;
      }
      if (!ok) { free(b.p); return w_http_fail(h, "http: bad chunk size"); }
      if (size == 0) break;
      int64_t start = eol + 2;
      if (start + size > rn) { free(b.p); return w_http_cut(h, "http: truncated chunked body"); }
      buf_putn(&b, raw + start, size);
      p = start + size + 2;
    }
    h->body = buf_take(&b);
  } else if (cl) {
    int64_t a = 0, b = cl->len;
    w_trim_sp(cl->data, &a, &b);
    bool ok = b > a && b - a <= 15;
    int64_t len = 0;
    for (int64_t k = a; ok && k < b; k++) { if (cl->data[k] < '0' || cl->data[k] > '9') ok = false; else len = len * 10 + (cl->data[k] - '0'); }
    if (!ok) return w_http_fail(h, "http: bad Content-Length");
    if (rn < len) return w_http_cut(h, "http: truncated body");
    h->body = Str_from(raw, len);
  } else if (cut) return w_http_cut(h, cut);
  else h->body = Str_from(raw, rn);
  return io_ok_ptr(h);
}

W_RT WIo Cap_net_get(WCap *n, WStr *url_s) {
  if (w_revoked(n)) return io_err(1, "net: revoked");
  if (memchr(url_s->data, 0, (size_t)url_s->len)) return io_err(2, "URL contains spaces or non-ASCII characters");
  char *url = w_strndup(url_s->data, (size_t)url_s->len);
  char host[512], err[256]; int port, https; const char *path;
  if (!parse_url(url, host, sizeof host, &port, &https, &path, err, sizeof err)) { free(url); return io_err(2, err); }
  if (!net_permits(n, host, port)) {
    char m[700]; snprintf(m, sizeof m, "net: %s:%d is not granted", host, port);
    free(url); return io_err(1, m);
  }
  /* the request: the path without any #fragment, `/` if empty, `/?q` for a bare query */
  WBuf req; buf_init(&req);
  buf_puts(&req, "GET ");
  size_t pl = strcspn(path, "#");
  if (pl == 0 || path[0] == '?') buf_puts(&req, "/");
  buf_putn(&req, path, (int64_t)pl);
  buf_puts(&req, " HTTP/1.1\r\nHost: ");
  buf_puts(&req, host);
  if (port != (https ? 443 : 80)) { char pb[16]; snprintf(pb, sizeof pb, ":%d", port); buf_puts(&req, pb); }
  buf_puts(&req, "\r\nUser-Agent: limen\r\nAccept: */*\r\nConnection: close\r\n\r\n");
  WStr *reqs = buf_take(&req);
  char addr[600]; snprintf(addr, sizeof addr, "%s:%d", host, port);
  free(url);
  WStr *addrs = Str_from(addr, (int64_t)strlen(addr));
  WIo c = https ? w_net_connect_tls(n, addrs, 0) : Cap_net_connect(n, addrs);
  Str_drop(addrs);
  if (c.kind != 0) { Str_drop(reqs); return c; }
  WCap *conn = (WCap *)c.ptr;
  WIo r = Cap_conn_write(conn, reqs);
  Str_drop(reqs);
  if (r.kind == 0) {
    WBuf b; buf_init(&b);
    for (;;) {
      WIo k = Cap_conn_read(conn);
#ifdef LIMEN_TLS
      if (k.kind != 0 && https && k.msg->len == (int64_t)strlen(VTLS_CUT_MSG) && memcmp(k.msg->data, VTLS_CUT_MSG, strlen(VTLS_CUT_MSG)) == 0) {
        r = w_http_parse(b.p, b.len, VTLS_CUT_MSG);
        Str_drop(k.msg);
        break;
      }
#endif
      if (k.kind != 0) { r = k; break; }
      int64_t got = k.val->len;
      buf_putn(&b, k.val->data, got);
      Str_drop(k.val);
      if (got == 0) { r = w_http_parse(b.p, b.len, NULL); break; }
      if (b.len > W_MAX_RESPONSE) { r = io_err(2, "net: the response is larger than 64 MiB"); break; }
    }
    free(b.p);
  }
  Cap_sock_close(conn);
  Cap_drop(conn);
  return r;
}

#ifndef LIMEN_ONE
/* ---------- starting a program Limen wrote the machine code of ----------
   What cgen.main_fn writes in C for the others. The program's object has
   the tables (selfhost/start.lmn), and a `main` that calls w_program. */
#define W_PROGRAM_FIELDS 16
typedef struct {
  void (*fn)(void);                         /* it takes the capabilities the root fields name */
  int64_t virt;                             /* a test on virtual time */
  const char *fields[W_PROGRAM_FIELDS];
} WProgramFn;
typedef struct {
  int64_t (*run)(WCap *);                   /* NULL in a test binary */
  int64_t ntests, nbenches;
  int64_t takes_root;
  WProgramFn fns[];                         /* the tests, then the benchmarks */
} WProgram;
static const WProgram *w_prog;
static const WProgramFn *w_prog_fn;
static WCap *w_prog_caps[W_PROGRAM_FIELDS];
static WStr *w_prog_error;
static int64_t w_prog_code, w_prog_budget, w_prog_fixed;
/* The error `main` returned, as text: the program ends with it. */
W_RT W_Unit w_main_error(WStr *text) { w_prog_error = text; return 0; }
static void w_prog_main(void *a) {
  (void)a;
  w_prog_code = w_prog->run(w_prog->takes_root ? w_root() : NULL);
  w_main_finished();
}
/* A function that takes fewer arguments does not look at the others. */
static void w_prog_call(void) {
  WCap **c = w_prog_caps;
  ((void (*)(WCap *, WCap *, WCap *, WCap *, WCap *, WCap *, WCap *, WCap *, WCap *, WCap *, WCap *, WCap *, WCap *, WCap *, WCap *, WCap *))w_prog_fn->fn)
    (c[0], c[1], c[2], c[3], c[4], c[5], c[6], c[7], c[8], c[9], c[10], c[11], c[12], c[13], c[14], c[15]);
}
static void w_prog_take_caps(void) {
  for (int i = 0; i < W_PROGRAM_FIELDS && w_prog_fn->fields[i]; i++) w_prog_caps[i] = Cap_root_field(NULL, w_prog_fn->fields[i]);
}
static int64_t w_prog_orders = -1, w_prog_orders_ns;   /* `orders`: how many, for how long */
static void w_prog_once(void) { w_prog_take_caps(); w_prog_call(); }
static void w_prog_test(void *a) {
  (void)a;
  if (w_prog_fn && w_prog_orders >= 0) w_orders(w_prog_once, w_prog_orders, w_prog_orders_ns);
  else if (w_prog_fn) w_prog_once();
  w_main_finished();
}
/* Go's scaling: run once, then grow the count toward the time budget, at
   most 100 times per round, until one round fills the budget. */
static void w_prog_bench(void *a) {
  (void)a;
  if (w_prog_fn) {
    w_prog_take_caps();
    int64_t n = w_prog_fixed > 0 ? w_prog_fixed : 1;
    for (;;) {
      int64_t a0 = w_allocs();
      int64_t t0 = w_mono_ns();
      for (int64_t i = 0; i < n; i++) {
        for (int k = 0; k < W_PROGRAM_FIELDS && w_prog_caps[k]; k++) Cap_dup(w_prog_caps[k]);
        w_prog_call();
      }
      int64_t ns = w_mono_ns() - t0;
      int64_t al = w_allocs() - a0;
      if (w_prog_fixed > 0 || ns >= w_prog_budget || n >= 1000000000) {
        fflush(stdout);
        fprintf(stderr, "limen-bench: %lld %lld %lld\n", (long long)n, (long long)ns, (long long)al);
        break;
      }
      int64_t next = ns > 0 ? (int64_t)(1.2 * (double)w_prog_budget * (double)n / (double)ns) : n * 100;
      if (next > n * 100) next = n * 100;
      if (next <= n) next = n + 1;
      if (next > 1000000000) next = 1000000000;
      n = next;
    }
    for (int k = 0; k < W_PROGRAM_FIELDS && w_prog_caps[k]; k++) Cap_drop(w_prog_caps[k]);
  }
  w_main_finished();
}
/* The test binary: `PROGRAM N` runs test N, `PROGRAM bench N NS ITERS` runs
   benchmark N, ITERS times, or (ITERS = 0) as many as fit in NS, and
   `PROGRAM orders N RUNS NS` runs test N in every order of its tasks, RUNS
   at most, or (RUNS = 0) as many as fit in NS, or the usual number. */
static int w_prog_tests(int argc, char **argv) {
  if (w_alone_arg(argc, argv)) { argc--; argv++; }
  if (argc < 2) return 2;
  int skip = 1;
  bool bench = strcmp(argv[1], "bench") == 0;
  int64_t i, n = bench ? w_prog->nbenches : w_prog->ntests;
  if (bench) {
    if (argc < 5) return 2;
    i = atoi(argv[2]);
    w_prog_budget = atoll(argv[3]);
    w_prog_fixed = atoll(argv[4]);
    skip = 4;
  } else if (strcmp(argv[1], "fuzz") == 0) {
    if (argc < 8) return 2;
    i = atoi(argv[2]);
    w_fuzz_start(argv[3], argv[4], atoll(argv[5]), atoll(argv[6]), argv[7]);
    skip = 7;
  } else if (strcmp(argv[1], "orders") == 0) {
    if (argc < 5) return 2;
    i = atoi(argv[2]);
    w_prog_orders = atoll(argv[3]);
    w_prog_orders_ns = atoll(argv[4]);
    skip = 4;
  } else i = atoi(argv[1]);
  if (i >= 0 && i < n) w_prog_fn = &w_prog->fns[bench ? w_prog->ntests + i : i];
  /* virtual time starts before any thread does */
  if (!bench && w_prog_fn && (w_prog_fn->virt || w_prog_orders >= 0)) w_virtual_start();
  w_init(argc - skip, argv + skip);   /* `--grant fs=DIR` for one that takes Fs */
  w_run(bench ? w_prog_bench : w_prog_test, NULL);
  fflush(stdout);
  w_alone_say();
  w_leakcheck();
  return 0;
}
W_RT int w_program(int argc, char **argv, const WProgram *p) {
  w_prog = p;
  if (!p->run) return w_prog_tests(argc, argv);
  w_init(argc, argv);
  w_run(w_prog_main, NULL);
  fflush(stdout);
  if (w_prog_error) {
    fputs("error: ", stderr);
    fwrite(w_prog_error->data, 1, (size_t)w_prog_error->len, stderr);
    fputc('\n', stderr);
    return 1;
  }
  w_leakcheck();
  return (int)w_prog_code;
}
#endif
#ifdef LIMEN_ONE
/* ---------- the builds with one thread ----------
   With LIMEN_ONE the runtime has one thread, and no sockets, no other
   programs and no signals. limen_rt.h turns it on for two kinds of build:
   WebAssembly (LIMEN_WASM, for wasm32-wasip1) and a microcontroller with no
   operating system (LIMEN_BOARD, on limen_board.c). stdin is a plain
   blocking read. What needs a socket, another program or a thread panics,
   naming the runtime function.

   Tasks. The scheduler is a loop at the bottom of the program's stack.
   w_one_resume, in the scheduler, runs a fiber until it waits or ends, and
   w_one_switch, in the fiber, goes back to the scheduler. On a board they
   change the stack pointer, as the other builds do (w_ctx_switch).
   WebAssembly cannot, so there a fiber that waits takes its frames apart and
   puts them back when it goes on: Binaryen's Asyncify pass
   (`wasm-opt --asyncify`) rewrites every function a wait can happen under so
   that it can save its locals and return, and be called again and continue
   where it was. They import the module "asyncify", which the pass replaces.
   C's own stack, in linear memory, is a separate one for each task, of
   w_stack_size bytes: other fibers hold pointers into it. A program that
   starts no task and waits for none is built with LIMEN_NO_TASKS, which
   leaves all of it out.

   Panics. A board's unwind the stack, as the other builds' do. In
   WebAssembly one jumps to its boundary (longjmp, which the build turns into
   a wasm exception) without running the cleanups of the frames it leaves:
   the boundary's list frees what those frames owned (w_catch_release),
   deferred code has boundaries of its own, and w_wasm_abandon does the
   rest. */

#ifdef LIMEN_BOARD
#define W_HERE "a build for a board"
#else
#define W_HERE "WebAssembly"
#endif
__attribute__((noreturn)) static void w_one_refuse(const char *name) {
  char m[128];
  snprintf(m, sizeof m, "not in " W_HERE ": %s", name);
  w_panic_c(m, "?");
}
#define W_REFUSE(ret, name, params) W_RT ret name params { w_one_refuse(#name); }

static WWorker w_one_worker;
static WFiber w_one_main_;
WFiber *w_main_fiber;
W_RT WFiber *w_current(void) { return w_self()->current; }
__attribute__((noinline)) W_RT WCatch **w_catch_slot(void) {
  WWorker *w = w_self();
  if (!w || !w->current) return NULL;
  return &w->current->catch_top;
}
W_RT void w_mark_unwinding(void) { w_self()->current->unwinding = 1; }
W_RT void w_mark_stops(int on) { w_self()->current->stops = on; }

#ifdef LIMEN_WASM
/* A panic or a cancellation leaves for c. An update between here and there
   (it began under c or a boundary around it) lets go of its Shared, and what
   the frames own is dropped. */
#ifdef W_CL_CHAIN
WCl *w_cl_top;
#endif
W_RT void w_wasm_abandon(WCatch *c) {
  WWorker *w = w_self();
  WFiber *f = w ? w->current : NULL;
  if (f && f->in_update && f->upd_catch == c) w_update_end(&f->upd);
#ifdef W_CL_CHAIN
  while (w_cl_top != c->cl) w_cl_run(w_cl_top);
#endif
}

/* clang 22 and later leave the exception's tag to the C library, which may
   not have it yet */
#if defined(__clang_major__) && __clang_major__ >= 22
__asm__(".tagtype __c_longjmp i32\n.weak __c_longjmp\n__c_longjmp:\n");
#endif
__attribute__((noinline)) W_RT int w_guarded(WCatch *c, int (^body)(void)) {
  WCatch **slot = w_catch_slot();
  if (_setjmp(c->jb)) return -1;
  if (slot) *slot = c;
  return body();
}
W_RT void w_guard_end(WCatch *c) {
  WCatch **slot = w_catch_slot();
  if (slot) *slot = c->prev;
  w_catch_end(c);
}
/* What clang's blocks ask of their runtime: no block outlives the call it is
   made for, so none is copied. */
void *_NSConcreteStackBlock[32];
void _Block_object_assign(void *to, const void *from, const int flags) { (void)to; (void)from; (void)flags; }
void _Block_object_dispose(const void *o, const int flags) { (void)o; (void)flags; }

#endif /* LIMEN_WASM */

/* ---- the fibers' stacks ---- */

#ifdef LIMEN_WASM
char *w_wasm_sp_min;   /* the running task's stack ends here, less room for the runtime's own frames; NULL in main */
#define W_WASM_ROOM 16384
static inline void w_wasm_sp_set(char *p) { __asm__ volatile("local.get %0\nglobal.set __stack_pointer" : : "r"(p)); }
__attribute__((noreturn, noinline, cold)) W_RT void w_wasm_stack_over(void) {
  w_wasm_sp_min = NULL;
  fflush(stdout);
  fprintf(stderr, "panic: stack overflow\n  --> a task, whose stack is %zu KB (LIMEN_STACK_KB sets it)\n", w_one_worker.current->want / 1024);
  _exit(1);
}
#endif

#if defined(LIMEN_BOARD) && !defined(LIMEN_NO_TASKS)
/* w_board_switch(save, to, limit): what the ABI has a call keep goes on this
   stack, whose pointer goes to *save, and the stack at `to` is the one we
   are on, down to `limit`: the processor stops a push below that
   (limen_board.c, the fault handler). psplim is 0 while the pointer
   changes, since either stack may be the lower one; a processor without it
   gets the 256 bytes from there as the first region of its memory
   protection unit, which has no access to them (MPU_RBAR). */
void w_board_switch(void **save, void *to, char *limit);
void w_board_tramp(void);
#ifdef __riscv
/* (the guard is region 0 of the physical memory protection: pmpaddr0) */
__asm__(
  ".text\n.p2align 2\n"
  ".globl w_board_switch\n.type w_board_switch, %function\nw_board_switch:\n"
  "  addi sp, sp, -64\n"
  "  sw ra, 0(sp)\n  sw s0, 4(sp)\n  sw s1, 8(sp)\n  sw s2, 12(sp)\n"
  "  sw s3, 16(sp)\n  sw s4, 20(sp)\n  sw s5, 24(sp)\n  sw s6, 28(sp)\n"
  "  sw s7, 32(sp)\n  sw s8, 36(sp)\n  sw s9, 40(sp)\n  sw s10, 44(sp)\n"
  "  sw s11, 48(sp)\n"
  "  sw sp, 0(a0)\n"
  "  addi a2, a2, 255\n  srli a2, a2, 8\n  slli a2, a2, 6\n  ori a2, a2, 31\n"
  "  csrw pmpaddr0, a2\n"
  "  mv sp, a1\n"
  "  lw ra, 0(sp)\n  lw s0, 4(sp)\n  lw s1, 8(sp)\n  lw s2, 12(sp)\n"
  "  lw s3, 16(sp)\n  lw s4, 20(sp)\n  lw s5, 24(sp)\n  lw s6, 28(sp)\n"
  "  lw s7, 32(sp)\n  lw s8, 36(sp)\n  lw s9, 40(sp)\n  lw s10, 44(sp)\n"
  "  lw s11, 48(sp)\n"
  "  addi sp, sp, 64\n"
  "  ret\n"
  ".size w_board_switch, . - w_board_switch\n"
  ".globl w_board_tramp\n.type w_board_tramp, %function\nw_board_tramp:\n"
  "  mv a0, s0\n  mv ra, zero\n  tail w_one_main\n"
  ".size w_board_tramp, . - w_board_tramp\n");
#else
__asm__(
  ".syntax unified\n.text\n.thumb\n.p2align 2\n"
  ".globl w_board_switch\n.type w_board_switch, %function\n.thumb_func\nw_board_switch:\n"
#if __ARM_ARCH < 7
  "  push {r4-r7, lr}\n"
  "  mov r4, r8\n  mov r5, r9\n  mov r6, r10\n  mov r7, r11\n  push {r4-r7}\n"
  "  mov r3, sp\n  str r3, [r0]\n"
#else
  "  push {r4-r11, lr}\n"
#endif
#ifdef __ARM_FP
  "  vpush {d8-d15}\n"
#endif
#if __ARM_ARCH >= 7
  "  str sp, [r0]\n"
#endif
#if __ARM_ARCH >= 8
  "  movs r3, #0\n  msr psplim, r3\n"
  "  mov sp, r1\n"
  "  msr psplim, r2\n"
#else
  "  ldr r3, =0xE000ED9C\n"
  "  adds r2, #255\n  lsrs r2, r2, #8\n  lsls r2, r2, #8\n  adds r2, #16\n"
  "  str r2, [r3]\n  dsb\n  isb\n"
  "  mov sp, r1\n"
#endif
#ifdef __ARM_FP
  "  vpop {d8-d15}\n"
#endif
#if __ARM_ARCH < 7
  "  pop {r4-r7}\n  mov r8, r4\n  mov r9, r5\n  mov r10, r6\n  mov r11, r7\n"
  "  pop {r4-r7, pc}\n"
#else
  "  pop {r4-r11, pc}\n"
#endif
  ".size w_board_switch, . - w_board_switch\n"
  ".globl w_board_tramp\n.type w_board_tramp, %function\n.thumb_func\nw_board_tramp:\n"
  "  mov r0, r4\n  mov lr, r5\n  ldr r3, =w_one_main\n  bx r3\n"
  ".size w_board_tramp, . - w_board_tramp\n");
#endif
static int w_one_over;   /* the fiber that ran last ended */
__attribute__((noreturn, used)) void w_one_main(WFiber *f) {
  f->entry(f->arg);
  w_one_over = 1;
  w_board_switch(&f->sp, w_one_worker.sched.sp, w_one_worker.sched.map);
  __builtin_unreachable();
}
/* how many words it has, and which are the two that matter: what the tramp
   passes on, and where to go */
#ifdef __riscv
#define W_FRAME_WORDS 16
#define W_FRAME_ARG 1
#define W_FRAME_TO 0
#else
#ifdef __ARM_FP
#define W_FRAME_FP 16
#else
#define W_FRAME_FP 0
#endif
#define W_FRAME_WORDS (W_FRAME_FP + 9)
#if __ARM_ARCH < 7
#define W_FRAME_ARG 4   /* r4, after r8 to r11 */
#else
#define W_FRAME_ARG W_FRAME_FP
#endif
#define W_FRAME_TO (W_FRAME_WORDS - 1)
#endif
/* the frame w_board_switch finds on a stack nothing has run on: f->sp is its
   top, aligned to 16, and w_one_main starts with it aligned to 8 */
static void w_one_frame(WFiber *f) {
  void **at = (void **)f->sp - W_FRAME_WORDS;
  memset(at, 0, sizeof(void *) * W_FRAME_WORDS);
  at[W_FRAME_ARG] = f;
  at[W_FRAME_TO] = (void *)w_board_tramp;
  f->sp = at;
}
#endif

W_RT WFiber *w_fiber_new(void (*entry)(void *), void *arg, size_t size) {
  WFiber *f = (WFiber *)w_alloc(sizeof(WFiber));
  memset(f, 0, sizeof *f);
  f->entry = entry; f->arg = arg; f->want = size;
  return f;
}
/* A few finished tasks' stacks are kept for the next: linked by their first word. */
W_RT void w_fiber_free(void *p) {
  WFiber *f = (WFiber *)p;
  WWorker *w = &w_one_worker;
  if (f->map) {
    if (w->npool < 16 && f->map_size == w_stack_size) { *(char **)f->map = w->pool; w->pool = f->map; w->npool++; }
    else free(f->map);
  }
#ifdef LIMEN_WASM
  free(f->save);
#endif
  w_free(f);
}
static void w_one_stack(WFiber *f) {
  WWorker *w = &w_one_worker;
  if (w->pool && f->want == w_stack_size) { f->map = w->pool; w->pool = *(char **)f->map; w->npool--; }
  else f->map = (char *)w_raw(f->want);
  f->map_size = f->want;
  f->sp = (void *)((uintptr_t)(f->map + f->want) & ~(uintptr_t)15);
#if defined(LIMEN_BOARD) && !defined(LIMEN_NO_TASKS)
  w_one_frame(f);
#endif
}

#if defined(LIMEN_BOARD) && !defined(LIMEN_NO_TASKS)
static void w_one_switch(void) { w_board_switch(&w_current()->sp, w_one_worker.sched.sp, w_one_worker.sched.map); }
static int w_one_resume(WFiber *f) {
  w_one_over = 0;
  w_board_switch(&w_one_worker.sched.sp, f->sp, f->map);
  return w_one_over;
}
#elif !defined(LIMEN_NO_TASKS)
#define W_ASYNCIFY(name) __attribute__((import_module("asyncify"), import_name(#name))) extern
W_ASYNCIFY(start_unwind) void w_asy_start_unwind(void *);
W_ASYNCIFY(stop_unwind) void w_asy_stop_unwind(void);
W_ASYNCIFY(start_rewind) void w_asy_start_rewind(void *);
W_ASYNCIFY(stop_rewind) void w_asy_stop_rewind(void);
static int w_asy_state;   /* 1: frames are being taken apart; 2: put back */
/* where frames are saved as they are taken apart; what they took is then
   copied into the fiber. Untouched pages cost nothing. */
static char w_asy_buf[4 << 20] __attribute__((aligned(16)));
static struct { char *cur, *end; } w_asy;

/* In a fiber: back to the scheduler. Returns when the fiber goes on. */
__attribute__((noinline)) static void w_one_switch(void) {
  if (w_asy_state == 2) { w_asy_state = 0; w_asy_stop_rewind(); return; }
  w_asy_state = 1;
  w_asy.cur = w_asy_buf; w_asy.end = w_asy_buf + sizeof w_asy_buf;
  w_asy_start_unwind(&w_asy);
}
/* In the scheduler: run f until it waits or ends. Returns whether it ended. */
__attribute__((noinline)) static int w_one_resume(WFiber *f) {
  char *sp = w_wasm_sp();
  w_wasm_sp_min = f->map ? f->map + W_WASM_ROOM : NULL;
  w_wasm_sp_set((char *)f->sp);
  WCl *cl = w_cl_top;
  w_cl_top = f->cl;
  if (f->saved.end) { w_asy_state = 2; w_asy_start_rewind(&f->saved); }
  f->entry(f->arg);
  int ended = w_asy_state != 1;
  if (!ended) {
    w_asy_stop_unwind();
    w_asy_state = 0;
  }
  f->cl = w_cl_top;
  w_cl_top = cl;
  w_wasm_sp_set(sp);
  w_wasm_sp_min = NULL;
  if (!ended) {
    size_t n = (size_t)(w_asy.cur - w_asy_buf);
    if (n > f->save_cap) { free(f->save); f->save = (char *)w_raw(n); f->save_cap = n; }
    memcpy(f->save, w_asy_buf, n);
    f->saved.cur = f->save + n; f->saved.end = f->save + f->save_cap;
  }
  return ended;
}
#else   /* nothing waits, so nothing switches */
static void w_one_switch(void) { w_one_refuse("tasks"); }
static int w_one_resume(WFiber *f) { f->entry(f->arg); return 1; }
#endif

/* ---- the scheduler ---- */

/* fibers run in the order they became runnable */
int64_t w_one_queued;
W_RT void w_ready(WFiber *f) {
  uint32_t m = w_mask();
  f->next = NULL;
  if (w_global_tail) w_global_tail->next = f; else w_global_head = f;
  w_global_tail = f;
  w_one_queued++;
  w_unmask(m);
}
W_RT void w_park(void (*after)(void *), void *arg) {
  WWorker *w = &w_one_worker;
  WFiber *f = w->current;
  if (f->in_cb) w_fatal_c(W_CB_WAIT, f->in_cb);
  w->after = after; w->after_arg = arg;
#ifdef LIMEN_WASM
  f->sp = w_wasm_sp();
#endif
  if (w_prof_calls) f->prof = w_prof_get();
  w_one_switch();
}
W_RT void w_prepare_park(void) { w_current()->park_state = W_PARKING; }
W_RT void w_park_commit(void *p) {
  WFiber *f = (WFiber *)p;
  uint32_t m = w_mask();
  if (f->park_state == W_PARKING) f->park_state = W_PARKED;
  else { f->park_state = W_RUNNING; w_ready(f); }   /* woken before it finished parking */
  w_unmask(m);
}
W_RT void w_park_now(int why) { (void)why; w_park(w_park_commit, w_current()); }
static void w_yield_after(void *p) { w_ready((WFiber *)p); }
static void w_step_aside(bool stays) {   /* there is one thread to stay on */
  (void)stays;
  WFiber *f = w_current();
  if (!f || f->in_cb || f->in_update) return;
  w_park(w_yield_after, f);
}
W_RT void w_yield(void) { w_step_aside(false); }
W_RT void w_wake(WFiber *f) {
  uint32_t m = w_mask();
  int old = f->park_state;
  f->park_state = W_NOTIFIED;
  if (old == W_PARKED) { f->park_state = W_RUNNING; w_ready(f); }
  w_unmask(m);
}
/* Ring the timers that are due. Returns how long until the next, in ns, 0
   when one rang, or -1 when there is none. */
static int64_t w_one_timers(void) {
  int rang = 0;
  while (w_tm_main.n > 0) {
    WTimer *t = w_tm_main.heap[0];
    int64_t d = t->at - w_mono_ns();
    if (d > 0) return rang ? 0 : d;
    w_tm_unlink(&w_tm_main, t);
    rang = 1;
    if (t->fire) t->fire(t->arg);
    else { WFiber *f = t->f; if (w_tok_claim(t->sel, t->idx)) w_wake(f); }
  }
  return rang ? 0 : -1;
}
int32_t w_one_ticks;
static int32_t w_one_every = 1024;   /* checks between looks at the clock: about a millisecond of them */
static int64_t w_one_looked;
W_RT void w_one_tick(void) {
  w_one_ticks = w_one_every;
  if (w_in_handler()) return;
  if (w_tm_main.n == 0 || w_virtual) return;
  int64_t now = w_mono_ns(), d = now - w_one_looked;
  w_one_looked = now;
  if (d < 500000 && w_one_every < 1 << 20) w_one_every *= 2;
  else if (d > 2000000 && w_one_every > 64) w_one_every /= 2;
  (void)w_one_timers();
}
/* Run what can run. Returns 0 once main has ended, *done is set or it is
   past `until` (when that is not 0); otherwise how long until the next
   timer, in ns, or -1 when nothing is left that could wake a task. */
static int64_t w_one_run(const int32_t *done, int64_t until) {
  WWorker *w = &w_one_worker;
  for (;;) {
    if ((done && *done) || (until && w_mono_ns() > until)) return 0;
    /* now and then the timers first, so tasks that never stop waking each
       other do not hold up a deadline */
    if (w_tm_main.n > 0 && !w_virtual && ++w->tick % W_GLOBAL_EVERY == 0) (void)w_one_timers();
#ifdef LIMEN_BOARD
    while (w_irq_cancels) {
      uint32_t m = w_mask();
      WChWait *c = w_irq_cancels;
      w_irq_cancels = c->next;
      w_unmask(m);
      w_ch_wake(c);
    }
#endif
    WFiber *f = w_global_head;
    if (!f) {
      fflush(stdout);
      if (w_virtual) { if (w_tm_advance()) continue; return -1; }
      int64_t d = w_one_timers();
      if (d == 0) continue;
      return d;
    }
    uint32_t m = w_mask();
    w_global_head = f->next;
    if (!f->next) w_global_tail = NULL;
    f->next = NULL;
    w_one_queued--;
    w_unmask(m);
#ifndef LIMEN_NO_TASKS
    if (f->start) f = f->start(f);
    if (!f->map && f != w_main_fiber) w_one_stack(f);
#endif
    w->current = f;
    if (w_prof_calls) w_prof_set(f->prof);
    int ended = w_one_resume(f);
    w->current = NULL;
    if (ended) {
      if (f == w_main_fiber) return 0;
      w_fiber_free(f);
      continue;
    }
    void (*a)(void *) = w->after;
    w->after = NULL;
    a(w->after_arg);
  }
}
static void w_one_start(void) {
#ifdef LIMEN_BOARD
  w_stack_size = LIMEN_BOARD_TASK_STACK;
#else
  /* a task's stack holds only what C keeps in memory: the locals WebAssembly
     itself holds are elsewhere */
  w_stack_size = 256 * 1024;
  const char *e = getenv("LIMEN_STACK_KB");
  if (e && atol(e) > 0) w_stack_size = (size_t)atol(e) * 1024;
  if (w_stack_size < 2 * W_WASM_ROOM) w_stack_size = 2 * W_WASM_ROOM;
#endif
  w_self_tls = &w_one_worker; w_stk_get()->self = &w_one_worker;
}
#ifdef LIMEN_BOARD
/* Until an interrupt lets a task run, for d ns at the most when d is not
   negative. One that comes after the look at the queue still ends the wfi:
   masked, it waits its turn, and only then runs. */
static void w_board_idle(int64_t d) {
  int64_t end = d < 0 ? 0 : w_mono_ns() + d;
  for (;;) {
    if (d >= 0 && w_mono_ns() >= end) return;
    uint32_t m = w_mask();
    bool runs = w_global_head || w_irq_cancels;
#ifdef __riscv
    if (!runs) w_board_wfi();
#else
    if (!runs) __asm__ volatile("dsb\n\twfi" : : : "memory");
#endif
    w_unmask(m);
    if (runs) return;
  }
}
#endif
W_RT void w_run(void (*entry)(void *), void *arg) {
  w_one_start();
  w_main_fiber = &w_one_main_;
  w_one_main_.entry = entry; w_one_main_.arg = arg;
  /* main has the rest of the program's own stack */
#ifdef LIMEN_WASM
  w_one_main_.sp = w_wasm_sp() - 1024;
#elif !defined(LIMEN_NO_TASKS)
  {
    extern char __stack_limit[];   /* the linker script's */
    uint32_t sp;
#ifdef __riscv
    __asm__ volatile("mv %0, sp" : "=r"(sp));
#else
    __asm__ volatile("mrs %0, psp" : "=r"(sp));
#endif
    w_one_worker.sched.map = (char *)(uintptr_t)(sp - LIMEN_BOARD_SCHED_STACK);
    w_one_main_.map = __stack_limit;
    w_one_main_.sp = (void *)(uintptr_t)((sp - LIMEN_BOARD_SCHED_STACK) & ~15u);
    w_one_frame(&w_one_main_);
  }
#endif
  w_ready(&w_one_main_);
  for (;;) {
    int64_t d = w_one_run(NULL, 0);
    if (d == 0) break;
#ifdef LIMEN_BOARD
    if (d > 0 || w_irq_on > 0) { w_board_idle(d); continue; }
#endif
    if (d < 0) w_fatal_c("all tasks are blocked (deadlock)", "every task is waiting");
    struct timespec ts = { (time_t)(d / 1000000000), (long)(d % 1000000000) };
    nanosleep(&ts, NULL);
  }
#ifdef LIMEN_WASM
  free(w_one_main_.save);
#endif
}
W_RT void w_main_finished(void) { w_main_done = 1; }

/* the profiler has no timer to sample with: it counts calls */
W_RT void w_prof_start(const char *const *names, int64_t *calls, int64_t *samples, int32_t n) {
  w_prof_names = names; w_prof_calls = calls; w_prof_samples = samples; w_prof_n = n;
}

/* No signal comes: channels nothing sends on. */
W_RT WChan *w_stop_requested(size_t esz) { return w_chan_new(0, esz, NULL, NULL, "stop_requested"); }
W_RT WChan *w_signal_on(WStr *name, size_t esz, const char *where) { (void)w_signal_of(name, where); return w_chan_new(1, esz, NULL, NULL, where); }

/* stdin: one reader, so no lock, and a read that blocks */
char *w_in_buf;
int64_t w_in_len, w_in_cap;
int w_in_eof, w_in_direct;
#ifdef LIMEN_BOARD
#define W_IN_ONCE 256
#else
#define W_IN_ONCE 65536
#endif
W_RT void w_in_acquire(void) {}
W_RT void w_in_release(void) {}
W_RT int w_in_fill(void) {
  fflush(stdout);   /* a prompt shows before the read */
  if (w_in_cap - w_in_len < W_IN_ONCE) {
    while (w_in_cap - w_in_len < W_IN_ONCE) w_in_cap = w_in_cap ? w_in_cap * 2 : W_IN_ONCE;
    w_in_buf = (char *)w_realloc(w_in_buf, (size_t)w_in_cap);
  }
  ssize_t n;
  do n = read(0, w_in_buf + w_in_len, W_IN_ONCE); while (n < 0 && errno == EINTR);
  if (n <= 0) { w_in_eof = 1; return 0; }
  w_in_len += n;
  return 1;
}

/* crypto comes with OpenSSL, which this build does not have */
W_RT WStr *w_crypto(int64_t op, WStr *a, WStr *b, WStr *c, WStr *d) {
  (void)op; (void)a; (void)b; (void)c; (void)d;
  const char *m = "crypto: this program was built without OpenSSL";
  WStr *s = Str_new((int64_t)strlen(m) + 1); s->data[0] = 1; memcpy(s->data + 1, m, strlen(m)); return s;
}

/* sockets and TLS */
/* What a capability refuses is refused as it is everywhere, with Denied; what
   it grants, this build has nothing to do with: Failed. */
static WIo w_one_addr(WCap *c, WStr *addr, bool udp, const char *what) {
  char h[256], m[400]; int port;
  if (w_revoked(c)) { snprintf(m, sizeof m, "%s: revoked", what); return io_err(1, m); }
  if (!w_parse_addr(addr, h, sizeof h, &port)) return io_err(2, "address must be HOST:PORT");
  if (!(udp ? net_permits_udp(c, h, port) : net_permits(c, h, port))) {
    snprintf(m, sizeof m, "%s: %s:%d%s is not granted", what, h, port, udp ? "/udp" : "");
    return io_err(1, m);
  }
  snprintf(m, sizeof m, "%s: there are no sockets in " W_HERE, what);
  return io_err(2, m);
}
#ifdef LIMEN_WASM_LIB
/* A library's connections. A page has no sockets either, but it has fetch:
   what is written to a connection is an HTTP/1.1 request, which JavaScript
   (limen_wasm.js) reads and passes to fetch, and what is read from it is the
   response, as the server would have written it. So `http` and everything
   on it is the same code as in a native program. The connection's fd is a
   number of JavaScript's. */
#define W_JS(name) __attribute__((import_module("limen"), import_name(#name))) extern
W_JS(open) int32_t w_js_open(const char *addr, int32_t n, int32_t tls);
W_JS(write) int32_t w_js_write(int32_t id, const char *p, int32_t n);   /* n, or -2 for an error */
W_JS(read) int32_t w_js_read(int32_t id, char *p, int32_t n);           /* how many bytes, 0 at the end, -1 when none are here yet, or -2 for an error */
W_JS(error) int32_t w_js_error(int32_t id, char *p, int32_t n);         /* the error's text: its length */
W_JS(close) void w_js_close(int32_t id);
/* the tasks waiting to read, each on its own stack */
typedef struct WJsWait { int32_t id; WFiber *f; WSel *tok; struct WJsWait *next; } WJsWait;
static WJsWait *w_js_waits;
W_RT void w_fd_wake_all(int id) {
  for (WJsWait *w = w_js_waits; w; w = w->next)
    if (w->id == id && w_tok_claim(w->tok, 0)) w_wake(w->f);
}
W_RT int w_wait_fd_until(int id, int write, int64_t at) {
  (void)write;   /* a write never waits */
  if (at && w_mono_ns() >= at) return -4;
  WSel tok;
  WTimer t;
  if (!w_wait_begin(&tok)) return -2;
  WJsWait me = { id, w_current(), &tok, w_js_waits };
  w_js_waits = &me;
  if (at) {
    memset(&t, 0, sizeof t);
    t.at = at; t.pos = -1; t.f = w_current(); t.sel = &tok; t.idx = 1;
    w_tm_add(&t);
  }
  w_park_now(W_FOR_ANY);
  w_wait_end();
  if (at) w_tm_remove(&t);
  for (WJsWait **p = &w_js_waits; *p; p = &(*p)->next) if (*p == &me) { *p = me.next; break; }
  int fired = w_tok_fired(&tok);
  return fired == W_CANCEL ? -2 : fired == 1 ? -4 : 0;
}
W_RT bool w_tls_holds(WCap *c) { (void)c; return false; }
W_RT bool w_tls_drained(WCap *c) { (void)c; return false; }
W_RT ssize_t w_conn_step(WCap *c, int id, int wr, char *buf, size_t n, int *dir, char *err, size_t en) {
  (void)c;
  int32_t k = wr ? w_js_write(id, buf, (int32_t)(n > INT32_MAX ? INT32_MAX : n)) : w_js_read(id, buf, (int32_t)n);
  if (k == -1) *dir = 0;
  else if (k < 0) { int32_t m = w_js_error(id, err, (int32_t)en - 1); err[m] = 0; *dir = W_IO_FAILED; }
  return k;
}
W_RT void w_sock_release_fd(int id) { if (id >= 0) w_js_close(id); }
static WIo w_js_connect(WCap *n, WStr *addr, int tls) {
  if (w_revoked(n)) return io_err(1, "net: revoked");
  char h[256], a[300]; int port;
  if (!w_parse_addr(addr, h, sizeof h, &port)) return io_err(2, "address must be HOST:PORT");
  if (!net_permits(n, h, port)) { char m[400]; snprintf(m, sizeof m, "net: %s:%d is not granted", h, port); return io_err(1, m); }
  snprintf(a, sizeof a, "%s:%d", h, port);
  WCap *c = cap_new(CAP_CONN);
  c->fd = w_js_open(a, (int32_t)strlen(a), tls);
  w_rv_inherit(c, n);
  return io_ok_ptr(c);
}
W_RT WIo Cap_net_connect(WCap *n, WStr *addr) { return w_js_connect(n, addr, 0); }
W_RT WIo Cap_net_connect_tls(WCap *n, WStr *addr) { return w_js_connect(n, addr, 1); }
W_RT WIo w_net_connect_tls(WCap *n, WStr *addr, int offer) { (void)offer; return w_js_connect(n, addr, 1); }
/* fetch chooses the protocol, and which certificates to trust and present */
W_RT WIo Cap_net_offering(WCap *n, L_Str *protos) {
  if (w_revoked(n)) return io_err(1, "net: revoked");
  int wn; const char *why;
  free(w_alpn_wire(protos, &wn, &why));
  if (why) return io_err(2, why);
  WCap *c = Cap_copy_kind(n);
  w_rv_inherit(c, n);
  return io_ok_ptr(c);
}
static WIo w_one_no_tls(WCap *n) { return w_revoked(n) ? io_err(1, "net: revoked") : io_err(2, "tls: in WebAssembly the certificates are the browser's"); }
W_RT WStr *Cap_conn_protocol(WCap *c) { (void)c; return Str_from("", 0); }
W_RT WIo Cap_conn_start_tls(WCap *c, WStr *host) { (void)c; (void)host; return io_err(2, "tls: a connection in WebAssembly cannot start TLS: use connect_tls"); }
#else
W_RT WIo Cap_net_connect(WCap *n, WStr *addr) { return w_one_addr(n, addr, false, "net"); }
W_RT WIo Cap_net_connect_tls(WCap *n, WStr *addr) { return w_one_addr(n, addr, false, "net"); }
W_RT WIo w_net_connect_tls(WCap *n, WStr *addr, int offer) { (void)offer; return w_one_addr(n, addr, false, "net"); }
static WIo w_one_no_tls(WCap *n) { return w_revoked(n) ? io_err(1, "net: revoked") : io_err(2, "tls: there are no sockets in " W_HERE); }
W_RT WIo Cap_net_offering(WCap *n, L_Str *protos) { (void)protos; return w_one_no_tls(n); }
W_REFUSE(WStr *, Cap_conn_protocol, (WCap *c))
W_REFUSE(WIo, Cap_conn_start_tls, (WCap *c, WStr *host))
W_REFUSE(WIo, Cap_conn_read, (WCap *c))
W_REFUSE(WIo, Cap_conn_write, (WCap *c, WStr *s))
W_REFUSE(WIo, Cap_conn_read_within, (WCap *c, WCap *clock, int64_t ms))
W_REFUSE(WIo, Cap_conn_write_within, (WCap *c, WCap *clock, int64_t ms, WStr *s))
W_REFUSE(WIo, Cap_conn_read_until, (WCap *c, int64_t at, int64_t ms))
W_REFUSE(WIo, Cap_conn_write_until, (WCap *c, WStr *s, int64_t at, int64_t ms))
W_REFUSE(void, Cap_sock_close, (WCap *c))
static void w_sock_close_now(WCap *c) { (void)c; w_one_refuse("w_sock_close_now"); }   /* Cap_revoke names it, and has none to close */
W_REFUSE(void, w_sock_release_fd, (int fd))
#endif
W_RT WIo Cap_listen_on(WCap *l, WStr *addr) { return w_one_addr(l, addr, false, "listen"); }
W_RT WIo Cap_listen_on_tls(WCap *l, WStr *addr, WStr *cert, WStr *key) { (void)cert; (void)key; return w_one_addr(l, addr, false, "listen"); }
W_REFUSE(WIo, Cap_listener_replace, (WCap *l, WStr *cert, WStr *key))
W_REFUSE(WIo, Cap_listener_replace_all, (WCap *l, L_Str *all))
W_RT WIo Cap_listen_udp(WCap *l, WStr *addr) { return w_one_addr(l, addr, true, "listen"); }
W_RT WIo Cap_net_udp(WCap *n, WStr *addr) { return w_one_addr(n, addr, true, "net"); }
W_RT WIo Cap_net_trusting(WCap *n, WStr *pem) { (void)pem; return w_one_no_tls(n); }
W_RT WIo Cap_net_presenting(WCap *n, WStr *cert, WStr *key) { (void)cert; (void)key; return w_one_no_tls(n); }
W_RT void *w_tls_client_dup(void *v) { return v; }
W_RT void w_tls_client_drop(void *v) { (void)v; }
static WIo w_one_exec(WCap *x, WStr *prog_s, L_Str *args) {
  if (w_revoked(x)) return io_err(1, "exec: revoked");
  if (memchr(prog_s->data, 0, (size_t)prog_s->len)) return io_err(2, "exec: the program name contains a NUL byte");
  for (int64_t i = 0; i < args->len; i++)
    if (memchr(args->data[i]->data, 0, (size_t)args->data[i]->len)) return io_err(2, "exec: an argument contains a NUL byte");
  char *prog = w_strndup(prog_s->data, (size_t)prog_s->len);
  char **argv = (char **)w_raw(sizeof(char *) * (size_t)(args->len + 1));
  for (int64_t i = 0; i < args->len; i++) argv[i] = w_strndup(args->data[i]->data, (size_t)args->data[i]->len);
  argv[args->len] = NULL;
  WBuf b; buf_init(&b);
  int kind = 1;
  buf_puts(&b, "exec: `"); buf_puts(&b, prog);
  if (exec_permits(x, prog, argv, args->len)) { kind = 2; buf_puts(&b, "`: " W_HERE " runs no other programs"); }
  else buf_puts(&b, exec_permits(x, prog, NULL, -1) ? "` is not granted with these arguments" : "` is not granted");
  for (int64_t i = 0; i < args->len; i++) free(argv[i]);
  free(argv); free(prog);
  WIo r = { kind, NULL, buf_take(&b), NULL };
  return r;
}
W_RT WIo Cap_exec_run(WCap *x, WStr *prog_s, L_Str *args) { return w_one_exec(x, prog_s, args); }
W_RT WIo Cap_exec_replace(WCap *x, WStr *prog_s, L_Str *args) { return w_one_exec(x, prog_s, args); }
W_RT WIo Cap_exec_start(WCap *x, WStr *prog_s, L_Str *args) { return w_one_exec(x, prog_s, args); }
W_REFUSE(WIo, Cap_process_read, (WCap *c))
W_REFUSE(WIo, Cap_process_read_full, (WCap *c, int64_t n))
W_REFUSE(WIo, Cap_process_write, (WCap *c, WStr *s))
W_REFUSE(void, Cap_process_close_input, (WCap *c))
W_REFUSE(void, Cap_process_stop, (WCap *c))
W_REFUSE(WIo, Cap_process_wait, (WCap *c))
W_RT void w_child_drop(struct WChild *p) { (void)p; }
W_REFUSE(WIo, Cap_accept, (WCap *l))
W_REFUSE(WIo, Cap_udp_recv, (WCap *c))
W_REFUSE(WIo, Cap_udp_recv_within, (WCap *c, WCap *clock, int64_t ms))
W_REFUSE(WIo, Cap_udp_recv_from, (WCap *c))
W_REFUSE(WIo, Cap_udp_recv_from_within, (WCap *c, WCap *clock, int64_t ms))
W_REFUSE(WIo, Cap_udp_send, (WCap *c, WStr *s))
W_REFUSE(WStr *, Cap_udp_address, (WCap *peer))
W_REFUSE(void, w_udp_to_free, (void *to))
W_REFUSE(void, w_udp_train_free, (void *p))
W_REFUSE(WStr *, w_quic_seal, (WStr *keys, int64_t pn, int64_t from, int64_t at, int64_t pl, WStr *buf))
W_REFUSE(WStr *, w_quic_open, (WStr *keys, WStr *d, int64_t from, int64_t at, int64_t end, int64_t largest, int64_t phase))
W_REFUSE(int64_t, w_udp_same, (WCap *a, WCap *b))
W_REFUSE(WCap *, w_udp_again, (WCap *l, int64_t n))
/* one task does everything */
W_RT WStr *w_net_addresses(WCap *n, WStr *addr) {
  char h[256]; int port;
  if (w_revoked(n)) return Str_from("!net: revoked", 13);
  if (!w_parse_addr(addr, h, sizeof h, &port)) return Str_from("!address must be HOST:PORT", 26);
  return Str_from(h, (int64_t)strlen(h));
}
W_RT WCap *w_listen_again(WCap *l, int64_t n) { (void)l; (void)n; WCap *c = cap_new(CAP_LISTENER); c->fd = -1; return c; }
W_REFUSE(WStr *, w_udp_train, (WCap *c, WStr *s, int64_t seg))
W_REFUSE(WStr *, w_quic, (WCap *u, int64_t op, int64_t id, int64_t level, WStr *a, WStr *b, WStr *c))
W_REFUSE(void, w_tls_release, (WCap *c))
W_REFUSE(void, w_listen_last, (WCap *l))
/* a C call that blocks blocks the program: there is one thread. One that can
   be told to stop (an SQL statement) asks now and then whether to: the
   timers that are due ring first, a deadline's among them. */
static int w_one_stopped(void) {
  if (w_tm_main.n > 0 && !w_virtual) (void)w_one_timers();
  return !w_current()->unwinding && w_is_cancelled();
}
W_RT void w_block_wait(WBlock *b) {
  WFiber *f = w_current();
  if (!f->in_cb && !f->unwinding && (f->in_update || w_is_cancelled())) w_cancel_unwind();
  b->run(b);
  if (b->stop) w_cancel_unwind();
}

#ifdef LIMEN_WASM_LIB
/* ---- a library: functions JavaScript calls ----
   A program with `@export` functions is built without a main. JavaScript
   (limen_wasm.js) writes a call's arguments into memory from limen_alloc,
   starts it with limen_call, and runs the scheduler with limen_run until the
   call's state says it is over; a call is a task, so several can be under
   way at once. w_export_run, which cgen writes, reads the arguments, calls
   the function and writes its result. Values cross as bytes: numbers little
   endian, a Str or Bytes its length (32 bits) then its bytes, a list its
   length then its items, a struct its fields, an enum its variant (32 bits)
   then what it holds. */
typedef struct { const char *p, *end; } WIn;
static void w_in(WIn *in, void *to, size_t n) {
  if ((size_t)(in->end - in->p) < n) w_panic_c("a call from JavaScript ends early", "?");
  memcpy(to, in->p, n);
  in->p += n;
}
static inline uint32_t w_in_len32(WIn *in) { uint32_t n; w_in(in, &n, 4); return n; }
static WStr *w_in_str(WIn *in) {
  uint32_t n = w_in_len32(in);
  if ((size_t)(in->end - in->p) < n) w_panic_c("a call from JavaScript ends early", "?");
  WStr *s = Str_from(in->p, (int64_t)n);
  in->p += n;
  return s;
}
static inline void w_out(WBuf *b, const void *p, size_t n) { buf_putn(b, (const char *)p, (int64_t)n); }
static void w_out_len32(WBuf *b, int64_t n) {
  if (n > INT32_MAX) w_panic_c("too long to give to JavaScript", "?");
  uint32_t k = (uint32_t)n;
  w_out(b, &k, 4);
}
static void w_out_str(WBuf *b, WStr *s) { w_out_len32(b, s->len); w_out(b, s->data, (size_t)s->len); }

/* A function JavaScript passed: a closure that holds the number JavaScript
   knows it by. Calling it hands JavaScript the arguments and puts the task
   aside, and JavaScript calls the function once the program is not running:
   it may call the program again, or return a promise. */
W_JS(call) int32_t w_js_call(int32_t fn, const char *p, int32_t n);     /* the call's number */
W_JS(answer) int32_t w_js_answer(int32_t id);                           /* the length of what it returned, -1 when it has not yet, or -2 when it threw (w_js_error) */
W_JS(take) void w_js_take(int32_t id, char *to);
typedef struct { WClo base; int32_t id; } WJsFn;
static inline WClo *w_js_fn_new(WIn *in, void *fn) {
  WJsFn *f = (WJsFn *)w_alloc_k(sizeof *f, WK_PLAIN);
  memset(f, 0, sizeof *f);
  f->base.rc = 1; f->base.fn = fn; f->id = (int32_t)w_in_len32(in);
  return (WClo *)f;
}
/* Calls k with the arguments in b, which it frees. `in` reads what k
   returned from the memory this gives, to free after. It lets go of k only
   by itself panicking or being cancelled. */
static char *w_js_ask(WClo *k, WBuf *b, WIn *in) {
  int32_t id = w_js_call(((WJsFn *)k)->id, b->p, (int32_t)b->len), n;
  free(b->p);
  while ((n = w_js_answer(id)) == -1)
    if (w_wait_fd_until(id, 0, 0) == -2) {
      w_js_close(id);
      w_update_waits();
      w_cancel_unwind();
    }
  if (n < 0) {
    char m[600];
    int32_t l = w_js_error(id, m, (int32_t)sizeof m - 1);
    m[l] = 0;
    w_js_close(id);
    w_panic_c(m, "?");
  }
  char *p = (char *)w_raw((size_t)n + 1);
  w_js_take(id, p);
  w_js_close(id);
  in->p = p; in->end = p + n;
  return p;
}

/* A call. JavaScript reads the first three fields. */
typedef struct {
  int32_t state;             /* 0: under way; 1: returned, `out` is the result; 2: panicked, `out` is the message, a NUL and the place */
  char *out; int32_t out_len;
  int32_t fn; char *in; int32_t in_len;
  WBuf buf;                  /* the result as it is written */
} WExport;
static void w_export_run(int32_t fn, WIn *in, WBuf *out);

static void w_export_entry(void *p) {
  WExport *x = (WExport *)p;
  WCatch c;
  w_catch_init(&c);
  c.prev = NULL;
  WCatch **slot = w_catch_slot();
  if (_setjmp(c.jb) == 0) {
    WCatch *guard __attribute__((cleanup(w_catch_land))) = &c;
    *slot = &c;
    WIn in = { x->in, x->in + x->in_len };
    buf_init(&x->buf);
    w_export_run(x->fn, &in, &x->buf);
    *slot = NULL;
    w_catch_release(&c);
    x->out = x->buf.p; x->out_len = (int32_t)x->buf.len;
    x->state = 1;
  } else {
    w_catch_release(&c);
    free(x->buf.p);
    size_t m = strlen(c.msg), w = strlen(c.where);
    x->out = (char *)w_raw(m + 1 + w); x->out_len = (int32_t)(m + 1 + w);
    memcpy(x->out, c.msg, m + 1); memcpy(x->out + m + 1, c.where, w);
    free(c.msg); free(c.where);
    x->state = 2;
  }
  fflush(stdout);
}
#define W_EXPORT(name) __attribute__((export_name(#name))) name
void W_EXPORT(limen_init)(void) {
  w_init(0, NULL);
  /* JavaScript's root.net is any host: the page's own rules hold, and
     net.only narrows it */
  g_hosts = (char **)w_raw(sizeof(char *));
  g_hosts[g_nhosts++] = w_strdup("*");
  /* and root.fs the files the page keeps, which limen_wasm.js has */
  g_fs_root = w_strdup("/");
  w_one_start();
}
void *W_EXPORT(limen_alloc)(int32_t n) { return w_raw((size_t)n); }
/* `in` is the call's from here on */
WExport *W_EXPORT(limen_call)(int32_t fn, char *in, int32_t len) {
  WExport *x = (WExport *)w_raw(sizeof *x);
  memset(x, 0, sizeof *x);
  x->fn = fn; x->in = in; x->in_len = len;
  size_t stack = w_stack_size > 1 << 20 ? w_stack_size : 1 << 20;
  w_ready(w_fiber_new(w_export_entry, x, stack));
  return x;
}
/* Runs what can run, until x (if given) is over or about ms have passed
   (if not 0). Returns how many ms until something can run again, 0 when
   it can now, -1 when nothing will, or -2 when only limen_ready can. */
double W_EXPORT(limen_run)(const WExport *x, double ms) {
  int64_t d = w_one_run(x ? &x->state : NULL, ms > 0 ? w_mono_ns() + (int64_t)(ms * 1e6) : 0);
  return d > 0 ? (double)d / 1e6 : d < 0 && w_js_waits ? -2 : (double)d;
}
/* connection id has something to read, or an error */
void W_EXPORT(limen_ready)(int32_t id) { w_fd_wake_all(id); }
void W_EXPORT(limen_end)(WExport *x) { free(x->in); free(x->out); free(x); }
/* for tests: how many objects are alive */
double W_EXPORT(limen_live)(void) { return (double)w_live(); }
#endif
#endif /* LIMEN_ONE */
