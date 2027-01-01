/* Limen C runtime: what the std `inspect` module (src/std/inspect.lmn) asks
   of a running program: where its CPU time goes, what holds its memory, and
   what its tasks wait for. Pasted in after limen_rt.c (selfhost/sources.lmn).

   All three are lists of stacks: the places in the program's code that led
   somewhere, innermost first. A stack is read by its frame pointers, which
   the C and the machine code the compiler writes itself keep (native.lmn,
   c_flags), never further than the task's own stack goes: a function that
   keeps none (in a C library) costs the list a caller or its end, and
   nothing else. Places become names last, in limen_inspect_names, from the
   program's own table of symbols.

   Only a program that uses the module has any of this: LIMEN_INSPECT is
   defined for it, in its runtime and in its own C (native.for_libs). Until
   it asks (limen_inspect_start) that costs it a comparison in each
   allocation and one in each wait. */
#ifdef W_INSPECT
#include <signal.h>
#include <time.h>
#include <sys/ucontext.h>   /* ucontext_t alone: on macOS the other one asks for more */
#ifdef __linux__
#include <sys/auxv.h>
#include <sys/syscall.h>
#include <elf.h>
#include <link.h>
#else
#include <dlfcn.h>
#endif

#define W_INSP_DEPTH 64
/* These read stacks that belong to other tasks, or are in use: what they
   find is checked before it is believed, which the sanitizers can't see. */
#define W_INSP_RAW __attribute__((noinline, no_sanitize("address", "thread", "undefined")))

/* The places that led to pc, whose frame is at fp, in a stack from lo to
   hi. A caller's is its call, not where it goes on after that. */
W_INSP_RAW static int w_insp_walk(uintptr_t pc, uintptr_t fp, uintptr_t lo, uintptr_t hi, uintptr_t *out, int most) {
  int n = 0;
  if (pc) out[n++] = pc;
  while (n < most && fp >= lo && fp < hi && hi - fp >= 16 && fp % sizeof(void *) == 0) {
    uintptr_t up = __atomic_load_n((uintptr_t *)fp, __ATOMIC_RELAXED), ret = __atomic_load_n((uintptr_t *)fp + 1, __ATOMIC_RELAXED);
    if (ret < 4096) break;
    out[n++] = ret - 1;
    if (up <= fp) break;
    fp = up;
  }
  return n;
}
static uint64_t w_insp_hash(const uintptr_t *pc, int n, uint64_t h) {
  for (int i = 0; i < n; i++) { h = (h ^ pc[i]) * UINT64_C(0x9E3779B97F4A7C15); h ^= h >> 29; }
  return h ? h : 1;
}
/* The stack of the task that runs here. Without a task (a thread for
   blocking calls), only where it is called from. */
W_INSP_RAW static int w_insp_here(WStacks *s, uintptr_t *out, int most) {
  uintptr_t fp = (uintptr_t)__builtin_frame_address(0);
  WFiber *f = s->self ? s->self->current : NULL;
  uintptr_t lo = f && f->map ? (uintptr_t)f->map : 0, hi = lo + (f ? f->map_size : 0);
  if (lo && fp >= lo && fp < hi) {
    int n = w_insp_walk(0, fp, lo, hi, out, most);
    __asm__ volatile("" : : "r"(out) : "memory");   /* not a jump there, which would end the frame it begins with */
    return n;
  }
  out[0] = (uintptr_t)__builtin_return_address(0) - 1;
  return 1;
}
typedef struct { int64_t *p; int64_t n, cap; } WInspOut;
static void w_insp_put(WInspOut *o, int64_t v) {
  if (o->n == o->cap) { o->cap = o->cap ? o->cap * 2 : 1024; o->p = (int64_t *)w_realloc(o->p, w_bytes(o->cap, sizeof *o->p)); }
  o->p[o->n++] = v;
}
static WStr *w_insp_done(WInspOut *o) {
  WStr *s = Str_from((const char *)o->p, o->n * (int64_t)sizeof *o->p);
  free(o->p);
  return s;
}

/* ---- memory ----
   One allocation in every W_HP_RATE bytes of them, on average, is noted with
   its stack, and noted again when it is freed: a service allocates GBs a
   minute, and this way what it still holds is known for nearly nothing. How
   far apart two are is random, evenly up to twice the rate, so nothing the
   program does in step is missed. One of `size` bytes is then noted with
   the chance w_hp_chance gives, and stands for as many like it. */
#define W_HP_RATE (512 * 1024)
#define W_HP_DEPTH 40
#define W_HP_BUCKETS 4096
typedef struct WHpSite {
  struct WHpSite *next;
  uint64_t hash;
  int64_t held_n, held_b, made_n, made_b;
  int depth;
  uintptr_t pc[];
} WHpSite;
typedef struct { WHpSite *site; int64_t size; int64_t next; } WHpOne;   /* site NULL: free, and the next that is */
static pthread_mutex_t w_hp_mu = PTHREAD_MUTEX_INITIALIZER;   /* all below */
static WHpSite *w_hp_sites[W_HP_BUCKETS];
static WHpOne *w_hp_ones;
static int64_t w_hp_n, w_hp_cap, w_hp_free = -1;
static double w_hp_chance(int64_t size) {
  double x = (double)size / W_HP_RATE;
  return x >= 2 ? 1 : x - x * x / 4;
}
static void w_hp_count(WHpSite *t, int64_t size, int sign, bool made) {
  double p = w_hp_chance(size);
  int64_t n = (int64_t)(1 / p + 0.5), b = (int64_t)((double)size / p + 0.5);
  t->held_n += sign * n; t->held_b += sign * b;
  if (made) { t->made_n += n; t->made_b += b; }
}
static int64_t w_hp_gap(WStacks *s) {
  s->sample_rand ^= s->sample_rand << 13; s->sample_rand ^= s->sample_rand >> 7; s->sample_rand ^= s->sample_rand << 17;
  return 1 + (int64_t)(s->sample_rand % (2 * W_HP_RATE));
}
/* Note an allocation of `size` bytes. Returns the size_class its block has
   until it is freed; 0: this thread only begins to count. */
W_NOINLINE static int32_t w_hp_take(WStacks *s, size_t size) {
  bool begins = !s->sample_rand;
  if (begins) s->sample_rand = ((uint64_t)(uintptr_t)s ^ (uint64_t)w_mono_ns()) | 1;
  __atomic_store_n(&s->sample_at, s->bytes + w_hp_gap(s), __ATOMIC_RELAXED);
  if (begins) return 0;
  uintptr_t pc[W_HP_DEPTH];
  int depth = w_insp_here(s, pc, W_HP_DEPTH);
  uint64_t h = w_insp_hash(pc, depth, 0);
  pthread_mutex_lock(&w_hp_mu);
  int64_t i = w_hp_free;
  if (i >= 0) w_hp_free = w_hp_ones[i].next;
  else {
    if (w_hp_n == INT32_MAX - W_SAMPLED) { pthread_mutex_unlock(&w_hp_mu); return 0; }
    if (w_hp_n == w_hp_cap) { w_hp_cap = w_hp_cap ? w_hp_cap * 2 : 256; w_hp_ones = (WHpOne *)w_realloc(w_hp_ones, w_bytes(w_hp_cap, sizeof *w_hp_ones)); }
    i = w_hp_n++;
  }
  WHpSite *t = w_hp_sites[h % W_HP_BUCKETS];
  while (t && !(t->hash == h && t->depth == depth && memcmp(t->pc, pc, sizeof *pc * (size_t)depth) == 0)) t = t->next;
  if (!t) {
    t = (WHpSite *)w_raw(sizeof *t + sizeof *pc * (size_t)depth);
    memset(t, 0, sizeof *t);
    t->hash = h; t->depth = depth;
    memcpy(t->pc, pc, sizeof *pc * (size_t)depth);
    t->next = w_hp_sites[h % W_HP_BUCKETS]; w_hp_sites[h % W_HP_BUCKETS] = t;
  }
  w_hp_ones[i] = (WHpOne){ t, (int64_t)size, -1 };
  w_hp_count(t, (int64_t)size, 1, true);
  pthread_mutex_unlock(&w_hp_mu);
  return W_SAMPLED + (int32_t)i;
}
W_NOINLINE static void w_hp_gone(int32_t class) {
  int64_t i = class - W_SAMPLED;
  pthread_mutex_lock(&w_hp_mu);
  w_hp_count(w_hp_ones[i].site, w_hp_ones[i].size, -1, false);
  w_hp_ones[i] = (WHpOne){ NULL, 0, w_hp_free };
  w_hp_free = i;
  pthread_mutex_unlock(&w_hp_mu);
}
static size_t w_hp_size(int32_t class) {
  pthread_mutex_lock(&w_hp_mu);
  int64_t n = w_hp_ones[class - W_SAMPLED].size;
  pthread_mutex_unlock(&w_hp_mu);
  return (size_t)n;
}
static void w_hp_grown(int32_t class, size_t size) {
  WHpOne *o;
  pthread_mutex_lock(&w_hp_mu);
  o = &w_hp_ones[class - W_SAMPLED];
  w_hp_count(o->site, o->size, -1, false);
  o->size = (int64_t)size;
  w_hp_count(o->site, o->size, 1, false);
  pthread_mutex_unlock(&w_hp_mu);
}
/* The bytes between two that are noted, then for each place that allocated:
   the objects and bytes held, those ever made
   since the start, how many places follow, and they. */
W_RT WStr *w_inspect_memory(void) {
  w_from_outside();
  WInspOut o = { 0 };
  w_insp_put(&o, W_HP_RATE);
  pthread_mutex_lock(&w_hp_mu);
  for (int b = 0; b < W_HP_BUCKETS; b++)
    for (WHpSite *t = w_hp_sites[b]; t; t = t->next) {
      w_insp_put(&o, t->held_n); w_insp_put(&o, t->held_b); w_insp_put(&o, t->made_n); w_insp_put(&o, t->made_b);
      w_insp_put(&o, t->depth);
      for (int i = 0; i < t->depth; i++) w_insp_put(&o, (int64_t)t->pc[i]);
    }
  pthread_mutex_unlock(&w_hp_mu);
  return w_insp_done(&o);
}

/* ---- CPU ----
   A timer of each thread's own CPU time interrupts it W_CPU_HZ times a
   second of it (one timer for the whole process where there are none such),
   and the stack it was in is counted in a table that the handler, which may
   not allocate or take a lock, only adds to. The same signal asks the
   threads for what they are doing now (w_insp_snap). */
#define W_CPU_HZ 100
#define W_CPU_SLOTS 8192
#define W_CPU_TRIES 32
typedef struct { uint64_t hash; int64_t n; int ready, depth; uintptr_t pc[W_INSP_DEPTH]; } WCpuSlot;
static WCpuSlot *w_cpu_slots;
static int64_t w_cpu_lost;
static int w_cpu_on, w_cpu_busy, w_insp_inside;   /* inside: handlers running now */
/* What a worker was doing when it was asked: `asked` counts the askings, and
   the handler sets `said` to it once the rest is there. */
typedef struct { uint32_t asked, said; WFiber *f; int depth; uintptr_t pc[W_INSP_DEPTH]; } WInspSnap;
static WInspSnap *w_insp_snaps;

static void w_insp_signal(int sig, siginfo_t *si, void *at) {
  (void)sig;
  int keep = errno;
  __atomic_add_fetch(&w_insp_inside, 1, __ATOMIC_ACQUIRE);
  ucontext_t *u = (ucontext_t *)at;
  uintptr_t pc, fp, sp;
#if defined(__linux__) && defined(__x86_64__)
  pc = (uintptr_t)u->uc_mcontext.gregs[REG_RIP]; fp = (uintptr_t)u->uc_mcontext.gregs[REG_RBP]; sp = (uintptr_t)u->uc_mcontext.gregs[REG_RSP];
#elif defined(__linux__)
  pc = (uintptr_t)u->uc_mcontext.pc; fp = (uintptr_t)u->uc_mcontext.regs[29]; sp = (uintptr_t)u->uc_mcontext.sp;
#elif defined(__x86_64__)
  pc = (uintptr_t)u->uc_mcontext->__ss.__rip; fp = (uintptr_t)u->uc_mcontext->__ss.__rbp; sp = (uintptr_t)u->uc_mcontext->__ss.__rsp;
#else
  pc = (uintptr_t)__darwin_arm_thread_state64_get_pc(u->uc_mcontext->__ss); fp = (uintptr_t)__darwin_arm_thread_state64_get_fp(u->uc_mcontext->__ss);
  sp = (uintptr_t)__darwin_arm_thread_state64_get_sp(u->uc_mcontext->__ss);
#endif
  WWorker *w = w_self();
  WFiber *f = w ? w->current : NULL;
  uintptr_t stack[W_INSP_DEPTH], lo = f ? (uintptr_t)f->map : 0, hi = f ? lo + f->map_size : 0;
  /* in the scheduler, or on a thread that runs no tasks: no task's stack */
  bool task = lo && sp >= lo && sp < hi;
  int n = task ? w_insp_walk(pc, fp, sp, hi, stack, W_INSP_DEPTH) : (stack[0] = pc, 1);
  WInspSnap *q = w && __atomic_load_n(&w_insp_snaps, __ATOMIC_ACQUIRE) ? &w_insp_snaps[w->id] : NULL;
  uint32_t asked = q ? __atomic_load_n(&q->asked, __ATOMIC_ACQUIRE) : 0;
#ifdef __linux__
  bool timer = si && si->si_code == SI_TIMER;
  int64_t ticks = timer ? 1 + (si->si_overrun > 0 ? si->si_overrun : 0) : 0;
#else
  (void)si;
  int64_t ticks = !(q && asked != q->said);
#endif
  if (q && asked != q->said) {
    q->f = task ? f : NULL; q->depth = n;
    memcpy(q->pc, stack, sizeof *stack * (size_t)n);
    __atomic_store_n(&q->said, asked, __ATOMIC_RELEASE);
  }
  if (ticks && __atomic_load_n(&w_cpu_on, __ATOMIC_ACQUIRE)) {
    uint64_t h = w_insp_hash(stack, n, 0);
    int i = 0;
    for (; i < W_CPU_TRIES; i++) {
      WCpuSlot *c = &w_cpu_slots[(h + (uint64_t)i) % W_CPU_SLOTS];
      uint64_t was = 0;
      if (__atomic_compare_exchange_n(&c->hash, &was, h, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
        c->depth = n;
        memcpy(c->pc, stack, sizeof *stack * (size_t)n);
        __atomic_store_n(&c->ready, 1, __ATOMIC_RELEASE);
        was = h;
      }
      if (was == h) { __atomic_add_fetch(&c->n, ticks, __ATOMIC_RELAXED); break; }
    }
    if (i == W_CPU_TRIES) __atomic_add_fetch(&w_cpu_lost, ticks, __ATOMIC_RELAXED);
  }
  __atomic_sub_fetch(&w_insp_inside, 1, __ATOMIC_RELEASE);
  errno = keep;
}
static void w_insp_listen(void) {
  struct sigaction sa; memset(&sa, 0, sizeof sa);
  sa.sa_sigaction = w_insp_signal; sa.sa_flags = SA_RESTART | SA_SIGINFO | SA_ONSTACK;
  sigemptyset(&sa.sa_mask);
  sigaction(SIGPROF, &sa, NULL);
}
#ifdef __linux__
/* The kernel's own calls: what the C libraries make of them differs (musl
   has no name for the thread a timer tells). */
#ifndef SIGEV_THREAD_ID
#define SIGEV_THREAD_ID 4
#endif
static void w_cpu_arm(WStacks *s) {   /* under w_stk_mu */
  if (s->timed || !s->tid) return;
  struct { union sigval value; int signo, notify, tid, pad[11]; } ev;
  memset(&ev, 0, sizeof ev);
  ev.signo = SIGPROF; ev.notify = SIGEV_THREAD_ID; ev.tid = s->tid;
  clockid_t clock = (clockid_t)((~(unsigned)s->tid << 3) | 6);   /* that thread's CPU time */
  if (syscall(SYS_timer_create, clock, &ev, &s->timer) != 0) return;
  s->timed = true;
  struct itimerspec t = { { 0, 1000000000 / W_CPU_HZ }, { 0, 1000000000 / W_CPU_HZ } };
  syscall(SYS_timer_settime, s->timer, 0, &t, NULL);
}
static void w_cpu_disarm(WStacks *s) { if (s->timed) { syscall(SYS_timer_delete, s->timer); s->timed = false; } }
#endif
/* A thread that begins while the CPU is watched is watched too (w_stk_new,
   under w_stk_mu). */
static void w_insp_thread(WStacks *s) {
  s->thread = pthread_self();
  s->sample_at = __atomic_load_n(&w_insp_on, __ATOMIC_ACQUIRE) ? 0 : INT64_MAX;
#ifdef __linux__
  s->tid = (int)syscall(SYS_gettid);
  if (w_cpu_on) w_cpu_arm(s);
#endif
}
static void w_insp_thread_ends(WStacks *s) {
#ifdef __linux__
  w_cpu_disarm(s);
#else
  (void)s;
#endif
}
/* 1: it is watched now. 0: it was already. */
W_RT int64_t w_inspect_cpu(void) {
  w_from_outside();
  int no = 0;
  if (w_prof_calls) return 0;       /* built with --profile, which has the timer */
  if (!__atomic_compare_exchange_n(&w_cpu_busy, &no, 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) return 0;
  w_cpu_slots = (WCpuSlot *)calloc(W_CPU_SLOTS, sizeof *w_cpu_slots);
  if (!w_cpu_slots) w_oom();
  w_cpu_lost = 0;
  w_insp_listen();
  pthread_mutex_lock(&w_stk_mu);
  __atomic_store_n(&w_cpu_on, 1, __ATOMIC_RELEASE);
#ifdef __linux__
  for (WStacks *s = w_stk_all; s; s = s->next) w_cpu_arm(s);
#else
  struct itimerval t = { { 0, 1000000 / W_CPU_HZ }, { 0, 1000000 / W_CPU_HZ } };
  setitimer(ITIMER_PROF, &t, NULL);
#endif
  pthread_mutex_unlock(&w_stk_mu);
  return 1;
}
/* The end of what w_inspect_cpu began: the nanoseconds of CPU a count
   stands for and the counts that found no room, then for each stack its
   count, how many places follow, and they. */
W_RT WStr *w_inspect_cpu_end(void) {
  WInspOut o = { 0 };
  if (!w_cpu_busy) return Str_new(0);
  pthread_mutex_lock(&w_stk_mu);
  __atomic_store_n(&w_cpu_on, 0, __ATOMIC_SEQ_CST);
#ifdef __linux__
  for (WStacks *s = w_stk_all; s; s = s->next) w_cpu_disarm(s);
#else
  struct itimerval t; memset(&t, 0, sizeof t);
  setitimer(ITIMER_PROF, &t, NULL);
#endif
  pthread_mutex_unlock(&w_stk_mu);
  while (__atomic_load_n(&w_insp_inside, __ATOMIC_SEQ_CST)) sched_yield();
  w_insp_put(&o, 1000000000 / W_CPU_HZ); w_insp_put(&o, w_cpu_lost);
  for (int i = 0; i < W_CPU_SLOTS; i++) {
    WCpuSlot *c = &w_cpu_slots[i];
    if (!__atomic_load_n(&c->ready, __ATOMIC_ACQUIRE)) continue;
    w_insp_put(&o, c->n); w_insp_put(&o, c->depth);
    for (int k = 0; k < c->depth; k++) w_insp_put(&o, (int64_t)c->pc[k]);
  }
  free(w_cpu_slots);
  w_cpu_slots = NULL;
  __atomic_store_n(&w_cpu_busy, 0, __ATOMIC_RELEASE);
  return w_insp_done(&o);
}

/* ---- tasks ----
   From the start on, a task is on a list from its first wait to its end, and
   says at each wait when it began. The lists are many, by the task's
   address, so that tasks that come and go don't wait for each other. While
   one is locked no task on it can end, so their stacks can be read. */
#define W_INSP_LISTS 64
static struct WInspList { pthread_mutex_t mu; WFiber *first; } __attribute__((aligned(64))) w_insp_lists[W_INSP_LISTS] = { [0 ... W_INSP_LISTS - 1] = { PTHREAD_MUTEX_INITIALIZER, NULL } };
static struct WInspList *w_insp_list(WFiber *f) { return &w_insp_lists[((uintptr_t)f * UINT64_C(0x9E3779B97F4A7C15)) >> 58]; }
/* To some ms, which it gives for less than the exact time */
static int64_t w_insp_now(void) {
  struct timespec ts;
#ifdef __linux__
  clock_gettime(CLOCK_MONOTONIC_COARSE, &ts);
#else
  clock_gettime(CLOCK_MONOTONIC_RAW_APPROX, &ts);
#endif
  return (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}
static void w_insp_wait(WFiber *f) {
  __atomic_store_n(&f->waits, f->waits + 1, __ATOMIC_RELAXED);
  __atomic_store_n(&f->since, w_insp_now(), __ATOMIC_RELAXED);
  if (f->listed) return;
  f->listed = true;
  struct WInspList *l = w_insp_list(f);
  pthread_mutex_lock(&l->mu);
  f->lprev = NULL; f->lnext = l->first;
  if (l->first) l->first->lprev = f;
  l->first = f;
  pthread_mutex_unlock(&l->mu);
}
static void w_insp_gone(WFiber *f) {
  struct WInspList *l = w_insp_list(f);
  pthread_mutex_lock(&l->mu);
  if (f->lprev) f->lprev->lnext = f->lnext; else l->first = f->lnext;
  if (f->lnext) f->lnext->lprev = f->lprev;
  pthread_mutex_unlock(&l->mu);
}
W_RT void w_inspect_start(void) {
  pthread_mutex_lock(&w_stk_mu);
  if (!w_insp_on) {
    __atomic_store_n(&w_insp_on, 1, __ATOMIC_RELEASE);
    for (WStacks *s = w_stk_all; s; s = s->next) __atomic_store_n(&s->sample_at, 0, __ATOMIC_RELAXED);
  }
  pthread_mutex_unlock(&w_stk_mu);
}
/* Tasks that do the same: wait for the same in the same place, or run there. */
typedef struct { uint64_t hash; int64_t n, longest, shortest; int why, depth; uintptr_t pc[W_INSP_DEPTH]; } WInspSame;
typedef struct { WInspSame **at; int64_t n, cap; } WInspSames;
static void w_insp_same(WInspSames *g, int why, int64_t ns, const uintptr_t *pc, int depth) {
  if (g->n * 2 >= g->cap) {
    int64_t cap = g->cap ? g->cap * 2 : 256;
    WInspSame **at = (WInspSame **)calloc((size_t)cap, sizeof *at);
    if (!at) w_oom();
    for (int64_t i = 0; i < g->cap; i++) if (g->at[i]) {
      int64_t k = (int64_t)(g->at[i]->hash % (uint64_t)cap);
      while (at[k]) k = (k + 1) % cap;
      at[k] = g->at[i];
    }
    free(g->at);
    g->at = at; g->cap = cap;
  }
  uint64_t h = w_insp_hash(pc, depth, (uint64_t)why + 1);
  int64_t k = (int64_t)(h % (uint64_t)g->cap);
  while (g->at[k] && g->at[k]->hash != h) k = (k + 1) % g->cap;
  WInspSame *e = g->at[k];
  if (!e) {
    e = g->at[k] = (WInspSame *)w_raw(sizeof *e);
    *e = (WInspSame){ h, 0, ns, ns, why, depth, { 0 } };
    memcpy(e->pc, pc, sizeof *pc * (size_t)depth);
    g->n++;
  }
  e->n++;
  if (ns > e->longest) e->longest = ns;
  if (ns < e->shortest) e->shortest = ns;
}
/* Ask each worker where it is. One that doesn't answer in time is in a call
   that holds signals back, and is left out. */
static void w_insp_snap(WInspSames *g, int64_t now, int64_t least, int64_t *running) {
  static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
  static uint32_t round;
  WWorker *me = w_self();
  /* the task is not to wait here, and another may hold mu for long */
  if (pthread_mutex_trylock(&mu) != 0) return;
  if (w_prof_calls) { pthread_mutex_unlock(&mu); return; }
  if (!w_insp_snaps) {
    WInspSnap *q = (WInspSnap *)calloc(W_MAX_WORKERS, sizeof *q);
    if (!q) w_oom();
    __atomic_store_n(&w_insp_snaps, q, __ATOMIC_RELEASE);
  }
  w_insp_listen();
  round++;
  bool asked[W_MAX_WORKERS] = { 0 };
  pthread_mutex_lock(&w_stk_mu);
  for (WStacks *s = w_stk_all; s; s = s->next) {
    WWorker *w = __atomic_load_n(&s->self, __ATOMIC_ACQUIRE);   /* a thread that begins sets it later */
    if (!w || w == me || __atomic_load_n(&w->state, __ATOMIC_SEQ_CST) == W_ASLEEP) continue;
    __atomic_store_n(&w_insp_snaps[w->id].asked, round, __ATOMIC_RELEASE);
    asked[w->id] = pthread_kill(s->thread, SIGPROF) == 0;
  }
  pthread_mutex_unlock(&w_stk_mu);
  int64_t until = w_mono_ns() + 50000000;
  for (int i = 0; i < W_MAX_WORKERS; i++) {
    WInspSnap *q = &w_insp_snaps[i];
    while (asked[i] && __atomic_load_n(&q->said, __ATOMIC_ACQUIRE) != round && w_mono_ns() < until) {
      struct timespec nap = { 0, 50000 };
      nanosleep(&nap, NULL);
    }
    if (!asked[i] || __atomic_load_n(&q->said, __ATOMIC_ACQUIRE) != round || !q->f) continue;
    ++*running;
    /* how long is the task's to say, if it is still there: on a list */
    int64_t ns = 0;
    struct WInspList *l = w_insp_list(q->f);
    pthread_mutex_lock(&l->mu);
    for (WFiber *f = l->first; f; f = f->lnext) if (f == q->f) { int64_t at = __atomic_load_n(&f->since, __ATOMIC_RELAXED); if (at && at < now) ns = now - at; break; }
    pthread_mutex_unlock(&l->mu);
    if (ns >= least) w_insp_same(g, W_FOR_CPU, ns, q->pc, q->depth);
  }
  pthread_mutex_unlock(&mu);
}
/* The stack of a task that waits, and for what; false if it doesn't, or went
   on while it was read. */
W_INSP_RAW static bool w_insp_waiting(WFiber *f, int64_t now, int *why, int64_t *ns, uintptr_t *pc, int *depth) {
  uint32_t waits = __atomic_load_n(&f->waits, __ATOMIC_ACQUIRE);
  if (__atomic_load_n(&f->park_state, __ATOMIC_ACQUIRE) != W_PARKED) return false;
  int64_t since = __atomic_load_n(&f->since, __ATOMIC_RELAXED);
  *why = f->why;
  *ns = now > since ? now - since : 0;
  uintptr_t lo = (uintptr_t)f->map, hi = lo + f->map_size, sp = (uintptr_t)__atomic_load_n(&f->sp, __ATOMIC_RELAXED);
  if (!lo || sp < lo || sp >= hi || hi - sp < W_FRAME_WORDS * sizeof(void *)) return false;
#ifdef __x86_64__
  uintptr_t fp = ((uintptr_t *)sp)[5], at = ((uintptr_t *)sp)[6];
#else
  uintptr_t fp = ((uintptr_t *)sp)[10], at = ((uintptr_t *)sp)[11];
#endif
  *depth = w_insp_walk(at - 1, fp, sp, hi, pc, W_INSP_DEPTH);
  __atomic_thread_fence(__ATOMIC_ACQUIRE);
  return __atomic_load_n(&f->park_state, __ATOMIC_ACQUIRE) == W_PARKED && __atomic_load_n(&f->waits, __ATOMIC_ACQUIRE) == waits;
}
/* The tasks there are, those that wait, those that run, then for each group
   that has done the same for at least `least` ns: what (W_FOR_*), how many,
   for how long at most and at least, how many places follow, and they. */
W_RT WStr *w_inspect_tasks(int64_t least) {
  w_from_outside();
  WInspOut o = { 0 };
  WInspSames g = { 0 };
  int64_t now = w_insp_now(), waiting = 0, running = 1;   /* this one runs */
  for (int i = 0; i < W_INSP_LISTS; i++) {
    struct WInspList *l = &w_insp_lists[i];
    pthread_mutex_lock(&l->mu);
    for (WFiber *f = l->first; f; f = f->lnext) {
      int why, depth; int64_t ns; uintptr_t pc[W_INSP_DEPTH];
      if (!w_insp_waiting(f, now, &why, &ns, pc, &depth)) continue;
      waiting++;
      if (ns >= least) w_insp_same(&g, why, ns, pc, depth);
    }
    pthread_mutex_unlock(&l->mu);
  }
  w_insp_snap(&g, now, least, &running);
  int64_t started, finished;
  w_tasks_counted(&started, &finished);
  w_insp_put(&o, started - finished + 1);   /* and main */
  w_insp_put(&o, waiting); w_insp_put(&o, running);
  for (int64_t i = 0; i < g.cap; i++) {
    WInspSame *e = g.at[i];
    if (!e) continue;
    w_insp_put(&o, e->why); w_insp_put(&o, e->n); w_insp_put(&o, e->longest); w_insp_put(&o, e->shortest); w_insp_put(&o, e->depth);
    for (int k = 0; k < e->depth; k++) w_insp_put(&o, (int64_t)e->pc[k]);
    free(e);
  }
  free(g.at);
  return w_insp_done(&o);
}

/* ---- names ---- */
#ifdef __linux__
typedef struct { uintptr_t at, size; uint32_t name; } WInspSym;
static int w_insp_sym_cmp(const void *a, const void *b) {
  uintptr_t x = ((const WInspSym *)a)->at, y = ((const WInspSym *)b)->at;
  return x < y ? -1 : x > y;
}
static void *w_insp_read(int fd, uint64_t at, uint64_t n) {
  if (n > (uint64_t)1 << 31) return NULL;
  char *p = (char *)malloc(n + 1);
  if (!p) return NULL;
  for (uint64_t got = 0; got < n;) {
    ssize_t k = pread(fd, p + got, n - got, (off_t)(at + got));
    if (k < 0 && errno == EINTR) continue;
    if (k <= 0) { free(p); return NULL; }
    got += (uint64_t)k;
  }
  p[n] = 0;
  return p;
}
typedef struct { WInspSym *sym; int64_t n; char *text; uint64_t text_n; uintptr_t lo, hi; } WInspSyms;
/* The functions in the program's own file, where they are in memory. */
static WInspSyms w_insp_syms(void) {
  WInspSyms r = { 0 };
  int fd = open("/proc/self/exe", O_RDONLY | O_CLOEXEC);
  if (fd < 0) return r;
  Elf64_Ehdr *e = (Elf64_Ehdr *)w_insp_read(fd, 0, sizeof *e);
  Elf64_Shdr *s = NULL; Elf64_Phdr *ph = NULL; Elf64_Sym *y = NULL;
  if (!e || memcmp(e->e_ident, ELFMAG, SELFMAG) != 0 || e->e_shentsize != sizeof *s || e->e_phentsize != sizeof *ph) goto out;
  ph = (Elf64_Phdr *)w_insp_read(fd, e->e_phoff, (uint64_t)e->e_phnum * sizeof *ph);
  s = (Elf64_Shdr *)w_insp_read(fd, e->e_shoff, (uint64_t)e->e_shnum * sizeof *s);
  if (!ph || !s) goto out;
  uintptr_t slid = 0, heads = (uintptr_t)getauxval(AT_PHDR);
  for (int i = 0; i < e->e_phnum; i++)
    if (ph[i].p_type == PT_LOAD && ph[i].p_offset <= e->e_phoff && e->e_phoff < ph[i].p_offset + ph[i].p_filesz) slid = heads - (ph[i].p_vaddr + e->e_phoff - ph[i].p_offset);
  r.lo = UINTPTR_MAX;
  for (int i = 0; i < e->e_phnum; i++) if (ph[i].p_type == PT_LOAD) {
    uintptr_t a = slid + ph[i].p_vaddr;
    if (a < r.lo) r.lo = a;
    if (a + ph[i].p_memsz > r.hi) r.hi = a + ph[i].p_memsz;
  }
  for (int i = 0; i < e->e_shnum; i++) {
    if (s[i].sh_type != SHT_SYMTAB || s[i].sh_link >= e->e_shnum) continue;
    Elf64_Shdr *t = &s[s[i].sh_link];
    int64_t n = (int64_t)(s[i].sh_size / sizeof *y);
    y = (Elf64_Sym *)w_insp_read(fd, s[i].sh_offset, (uint64_t)n * sizeof *y);
    r.text = (char *)w_insp_read(fd, t->sh_offset, t->sh_size);
    r.text_n = t->sh_size;
    r.sym = (WInspSym *)malloc(((size_t)n + 1) * sizeof *r.sym);
    if (!y || !r.text || !r.sym) break;
    for (int64_t k = 0; k < n; k++) {
      int kind = ELF64_ST_TYPE(y[k].st_info);
      if ((kind != STT_FUNC && kind != STT_NOTYPE) || y[k].st_shndx == SHN_UNDEF || y[k].st_shndx >= e->e_shnum || y[k].st_name >= r.text_n) continue;
      const char *name = r.text + y[k].st_name;
      if (!*name || *name == '$' || *name == '.' || !(s[y[k].st_shndx].sh_flags & SHF_EXECINSTR)) continue;
      r.sym[r.n++] = (WInspSym){ slid + y[k].st_value, y[k].st_size, y[k].st_name };
    }
    qsort(r.sym, (size_t)r.n, sizeof *r.sym, w_insp_sym_cmp);
    break;
  }
out:
  free(e); free(s); free(ph); free(y);
  close(fd);
  return r;
}
static bool w_insp_sym(const WInspSyms *y, uintptr_t pc, WBuf *b) {
  if (pc < y->lo || pc >= y->hi) return false;
  int64_t lo = 0, hi = y->n;
  while (lo < hi) { int64_t m = (lo + hi) / 2; if (y->sym[m].at <= pc) lo = m + 1; else hi = m; }
  /* of names for one place, one that says how long it is */
  for (int64_t i = lo - 1; i >= 0 && i > lo - 8; i--) {
    const WInspSym *s = &y->sym[i];
    if (s->size ? pc - s->at >= s->size : i < lo - 1) continue;
    buf_puts(b, y->text + s->name);
    return true;
  }
  return false;
}
/* The library a place is in, by its file's name: [libssl.so.3] */
static bool w_insp_lib(uintptr_t pc, WBuf *b) {
  FILE *f = fopen("/proc/self/maps", "re");
  if (!f) return false;
  char line[4400];
  bool found = false;
  while (!found && fgets(line, sizeof line, f)) {
    unsigned long long a, z;
    if (sscanf(line, "%llx-%llx", &a, &z) != 2 || pc < a || pc >= z) continue;
    line[strcspn(line, "\n")] = 0;
    char *slash = strrchr(line, '/'), *own = strrchr(line, '[');
    if (!slash && !own) break;
    if (slash) { buf_puts(b, "["); buf_puts(b, slash + 1); buf_puts(b, "]"); } else buf_puts(b, own);
    found = true;
  }
  fclose(f);
  return found;
}
#else
typedef int WInspSyms;
static WInspSyms w_insp_syms(void) { return 0; }
#endif
/* The names of places, a line for each: the C function's, a library's in
   brackets, or nothing where neither is known (a stripped program). */
W_RT WStr *w_inspect_names(WStr *places) {
  int64_t n = places->len / 8;
  WBuf b; buf_init(&b);
  WInspSyms y = w_insp_syms();
  for (int64_t i = 0; i < n; i++) {
    int64_t v;
    memcpy(&v, places->data + 8 * i, 8);
#ifdef __linux__
    uintptr_t pc = (uintptr_t)v;
    if (!w_insp_sym(&y, pc, &b) && !(pc >= y.lo && pc < y.hi)) w_insp_lib(pc, &b);
#else
    Dl_info d;
    (void)y;
    if (dladdr((void *)(uintptr_t)v, &d) && d.dli_sname) buf_puts(&b, d.dli_sname);
    else if (d.dli_fname) { const char *s = strrchr(d.dli_fname, '/'); buf_puts(&b, "["); buf_puts(&b, s ? s + 1 : d.dli_fname); buf_puts(&b, "]"); }
#endif
    buf_puts(&b, "\n");
  }
#ifdef __linux__
  free(y.sym); free(y.text);
#endif
  return buf_take(&b);
}
#else
/* One thread, or no operating system: -1 and nothing say so. */
W_RT void w_inspect_start(void) {}
W_RT WStr *w_inspect_memory(void) { return Str_new(0); }
W_RT int64_t w_inspect_cpu(void) { return -1; }
W_RT WStr *w_inspect_cpu_end(void) { return Str_new(0); }
W_RT WStr *w_inspect_tasks(int64_t least) { (void)least; return Str_new(0); }
W_RT WStr *w_inspect_names(WStr *places) { (void)places; return Str_new(0); }
#endif
