/* Limen C runtime: the declarations. `limen eval`
   (selfhost/eval.lmn) behaves as it does.

   The runtime is two files. This one holds what generated code needs to see:
   includes, macros, types, the small functions it inlines, and a prototype
   or extern declaration for everything else. limen_rt.c holds the rest of
   the definitions. Beside them: limen_sandbox.h (the sandbox), limen_sql.h
   (the SQL core) and limen_core.h (the built-ins written once, shared with
   the interpreter). A native build compiles limen_sandbox.h,
   limen_core_inline.h, this file, limen_sql.h, limen_core.h and limen_rt.c,
   in that order, as one object, once per C compiler and set of flags, and
   keeps it in the build cache; each piece of a program includes
   limen_core_inline.h and then this file. `limen build --emit-c`
   writes all of them ahead of the program, as one file that needs nothing
   else.

   So: a function the program calls goes in limen_rt.c, marked W_RT, with
   its prototype here; one small and hot enough to be worth inlining into
   generated code is `static inline` here. Variables are defined in
   limen_rt.c and declared `extern` here.

   W_RT is `static` when everything is one file, so the C compiler leaves
   out what a program doesn't use, and empty when the runtime is an object
   of its own, so the program's pieces can call it. */
#ifndef W_RT
#define W_RT static
#endif
/* The builds with one thread (limen_rt.c, "the builds with one thread"):
   WebAssembly, and a microcontroller with no operating system. */
#if (defined(LIMEN_WASM) || defined(LIMEN_BOARD)) && !defined(LIMEN_ONE)   /* limen_sandbox.h says so too */
#define LIMEN_ONE
#endif
/* never inlined: see "Thread-locals and fibers" below */
#define W_TLS_FN __attribute__((noinline)) W_RT
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#include <math.h>
#include <unistd.h>
#ifndef LIMEN_ONE   /* which starts no programs and looks up no names */
#include <spawn.h>
#include <sys/wait.h>
#endif
#include <sys/stat.h>
#include <dirent.h>
#include <sys/time.h>
#include <time.h>
#include <errno.h>
#include <signal.h>
#include <fcntl.h>
#ifndef LIMEN_ONE
#include <netdb.h>
#endif
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <sys/resource.h>
#include <pthread.h>
#include <setjmp.h>
#include <unwind.h>

#ifdef LIMEN_BOARD   /* one thread, and no register that says where its variables are */
#define __thread
#endif

/* Interrupts of a microcontroller. The code of one runs between any two
   instructions of a task and to its end, so what both use (the channels, the
   tasks that can run) is changed with interrupts masked: w_mask gives what
   w_unmask puts back. w_in_handler: whether this is an interrupt's code. */
#ifdef LIMEN_BOARD
#ifdef __riscv
static inline uint32_t w_mask(void) { uint32_t m; __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(m) : : "memory"); return m & 8; }
static inline void w_unmask(uint32_t m) { __asm__ volatile("csrs mstatus, %0" : : "r"(m) : "memory"); }
extern int w_handler_now;   /* limen_board.c, as are the two after */
static inline bool w_in_handler(void) { return w_handler_now != 0; }
void w_board_wfi(void);
void w_board_irq(uint32_t what, uint32_t n);
#else
static inline uint32_t w_mask(void) { uint32_t m; __asm__ volatile("mrs %0, primask\n\tcpsid i" : "=r"(m) : : "memory"); return m; }
static inline void w_unmask(uint32_t m) { __asm__ volatile("msr primask, %0" : : "r"(m) : "memory"); }
static inline bool w_in_handler(void) { uint32_t n; __asm__ volatile("mrs %0, ipsr" : "=r"(n)); return n >= 16; }
#endif
__attribute__((noreturn)) void w_handler_panic(const char *msg, const char *where);   /* limen_board.c */
#else
static inline uint32_t w_mask(void) { return 0; }
static inline void w_unmask(uint32_t m) { (void)m; }
static inline bool w_in_handler(void) { return false; }
#endif

extern char **environ;
typedef uint8_t W_Unit;

/* Counted allocations: every runtime object (strings, lists, closures,
   capabilities, boxed enums) goes through w_alloc/w_free, so tests can check
   that reference counting frees everything (LIMEN_LEAKCHECK=1). */
W_RT int64_t w_live(void);
W_RT int64_t w_allocs(void);  /* allocations ever made: `limen test --bench` reports them per operation */

/* Every allocation has a header. While a panic boundary (a `catch` or a
   task) is active, each object the task allocates is linked into the
   boundary's list until it is freed or shared. Code a panic abandons can
   only have left unshared objects nothing outside refers to (closures
   capture by value, and anything another task can see is shared first), so
   on a panic the boundary frees everything still on its list, by kind:
   lists their data, maps their tables, sockets their descriptors. */
typedef struct WHdr { struct WHdr *prev, *next; int32_t kind, size_class; void (*kids)(void *); } WHdr;
/* kids: drops what the object refers to, without freeing the object; used
   when a panic abandons it. */
enum { WK_BUF, WK_PLAIN, WK_LIST, WK_MAP, WK_CAP, WK_CHAN, WK_GROUP };
/* a word, so that a definition's name is still the one before its first
   bracket (native.lmn, name_of) */
#define W_NOINLINE __attribute__((noinline))
typedef struct WCatch {
  jmp_buf jb; struct WCatch *prev; char *msg; char *where; WHdr objs;
  int unwinding;                   /* a panic is unwinding to this boundary */
  int cancel;                      /* it is the task's cancellation (1) or a `stop` (2), not a panic (msg is NULL) */
  void *to;                        /* a `stop`: the cell of the `handle` it ends */
  struct _Unwind_Exception uexc;   /* in the boundary's frame, which unwinding does not touch */
  void *cl;                        /* WebAssembly: the innermost WCl when the boundary was set up */
} WCatch;

/* An owned local: its value, whether it still owns it, and how to drop it.
   Generated code gives every local that owns memory one of these (W_CL)
   with __attribute__((cleanup)), so unwinding after a panic drops it.
   Nothing unwinds WebAssembly's stack for C, so a build for it links them
   together, and w_wasm_abandon runs those above a boundary: unless the
   program has no task and never catches (LIMEN_WASM_NO_CATCH), when a panic
   ends it. */
#if defined(LIMEN_WASM) && !(defined(LIMEN_NO_TASKS) && defined(LIMEN_WASM_NO_CATCH))
#define W_CL_CHAIN
#endif
#ifdef W_CL_CHAIN
typedef struct WCl { void *v; uint8_t *o; void (*d)(void *); struct WCl *up; } WCl;
extern WCl *w_cl_top;
static inline void w_cl_run(WCl *c) { w_cl_top = c->up; if (*c->o) { *c->o = 0; c->d(c->v); } }
#define W_CL(x, drop) WCl x##_cl __attribute__((cleanup(w_cl_run))) = { (void *)&x, (uint8_t *)&x##_o, drop, w_cl_top }; w_cl_top = &x##_cl
#else
typedef struct { void *v; uint8_t *o; void (*d)(void *); } WCl;
/* for size always inlined, so that the compiler sees which locals gave up
   what they own and leaves those out: gcc -Os keeps the call otherwise. Not
   elsewhere: gcc -O3 inlines it by itself, and with sanitizers a function of
   thousands of locals (unicode's tables) took over twice as long to compile */
#if defined(__OPTIMIZE_SIZE__) || defined(LIMEN_BOARD)
__attribute__((always_inline))
#endif
static inline void w_cl_run(WCl *c) { if (*c->o) { *c->o = 0; c->d(c->v); } }
#define W_CL(x, drop) WCl x##_cl __attribute__((cleanup(w_cl_run))) = { (void *)&x, (uint8_t *)&x##_o, drop }
#endif
#ifdef LIMEN_WASM
/* What a `defer` or a deadline guards is a block there (cgen.lmn, Cg.wasm):
   run under boundary c, which is set up. How it was left: 0 at its end, 1, 2
   and 3 by a return, break or continue, -1 when c caught a panic or a
   cancellation. Left any other way than that, its boundary is the block's to
   take down (w_guard_end). */
W_RT int w_guarded(WCatch *c, int (^body)(void));
W_RT void w_guard_end(WCatch *c);
#endif
#ifndef LIMEN_ONE
/* The boundary of a `defer` or of a group's deadline in a function Limen's
   own backend wrote, in that function's frame (mc.lmn, which leaves
   W_BOUND_ROOM bytes for it). The function sets it up (w_bound_start, or
   w_bound_scope for a deadline), calls _setjmp on it, enters it, and leaves
   it at the end of what it guards; unwinding lands there through
   w_bound_land, which the function's landing pad calls. */
#define W_BOUND_ROOM 2304
typedef struct WBound WBound;
struct WGroup;
W_RT void w_bound_start(WBound *b);
W_RT void w_bound_scope(WBound *b, struct WGroup *g);
W_RT void w_bound_enter(WBound *b);
W_RT void w_bound_leave(WBound *b);
W_RT void w_bound_land(WBound *b);
W_RT void w_bound_landed(WBound *b);  /* before the deferred code */
__attribute__((noreturn)) W_RT void w_bound_pass(WBound *b);  /* after it: the panic or cancellation goes on */
W_RT void w_bound_scope_landed(WBound *b);
W_RT void w_bound_scope_end(WBound *b);
#endif
W_RT WCatch **w_catch_slot(void);  /* the current fiber's innermost boundary, or NULL outside fibers */
W_RT void w_mark_unwinding(void);  /* the current fiber's cancellation is unwinding it */
W_RT void w_mark_stops(int on);  /* a `stop` is, or no longer */
W_RT void w_update_waits(void);  /* a wait refused in update's function: panic */

static inline void w_hdr_unlink(WHdr *h) {
  if (h->prev) { h->prev->next = h->next; h->next->prev = h->prev; h->prev = h->next = NULL; }
}
static inline void w_hdr_link(WHdr *list, WHdr *h) {
  h->next = list->next; h->prev = list; list->next->prev = h; list->next = h;
}
W_TLS_FN void *w_alloc_k(size_t n, int kind);
static inline void w_set_kids(void *o, void (*k)(void *)) { ((WHdr *)o - 1)->kids = k; }
W_RT void *w_alloc(size_t n);
W_TLS_FN void w_free(void *p);
W_TLS_FN void w_arena_open(void);
W_TLS_FN void w_arena_close(void);
W_TLS_FN void w_caught_at(char *where);
/* Free an object whose count has reached zero: drop what it refers to
   (its kids function), then free it, by kind. Dropping a child that dies
   too does not recurse: the child is queued and the outermost call frees
   the queue, so a list of a million `Option[Node]`s, or a list of lists as
   deep, is freed with constant stack. Dropping never waits, so the queue
   can be the thread's. */
typedef struct { int64_t rc, len, cap; void *data; } WListAny;
extern WListAny w_no_list;  /* the list `[]` of every type: immortal, so its first change copies it */
/* The room a list has at least, once it has any: four small items, but one
   large one. Lists of one item are common (a pod's containers), and often
   kept in their thousands. layout.list_room says the same. */
static inline int64_t w_list_room(int64_t want, size_t item) {
  int64_t least = item >= 128 ? 1 : item >= 48 ? 2 : 4;
  return want > least ? want : least;
}
/* The variants without a payload of every boxed enum, by number: immortal,
   and no longer than what is read of them, their tag (None of a large
   `Option[T]` takes no memory). */
#define W_BARE 64
typedef struct { int64_t rc; int32_t tag; } WBare;
extern const WBare w_bare[W_BARE];
typedef struct { uint64_t a, b; } WTxt;   /* a text key: see W_TXT_FROM */
typedef struct { int64_t rc, len, n, cap, icap; void *keys, *vals, *live, *idx; int64_t hot; WTxt *txt; } WMapAny;
W_TLS_FN void w_release(void *o);
W_RT void w_catch_init(WCatch *c);
W_RT void w_catch_end(WCatch *c);
W_RT void w_catch_release(WCatch *c);  /* after a panic: free what the abandoned code left */
W_RT void *w_brealloc(void *p, size_t n);

/* Reference counts. rc > 0: owned by one thread, plain arithmetic.
   rc < 0: shared between threads (count is -rc), atomic arithmetic.
   rc == 0: immortal (string literals). An object is switched to shared,
   together with everything it references, before a task can see it, and back
   by the task that has its last reference, when it changes it. */
static inline void w_rc_inc(int64_t *rc) {
  int64_t r = __atomic_load_n(rc, __ATOMIC_RELAXED);
  if (r > 0) *rc = r + 1;
  else if (r < 0) __atomic_fetch_sub(rc, 1, __ATOMIC_RELAXED);
}
/* True when this was the last reference. */
static inline bool w_rc_dec(int64_t *rc) {
  int64_t r = __atomic_load_n(rc, __ATOMIC_RELAXED);
  if (r > 0) { *rc = r - 1; return r == 1; }
  if (r < 0) return __atomic_fetch_add(rc, 1, __ATOMIC_ACQ_REL) == -1;
  return false;
}
/* Whether the caller holds the only reference, and may change the object in
   place. One that other threads had a part in, and all let go of, is owned by
   this one again: what a channel hands from task to task is not copied by
   each. What it refers to stays shared until it is changed itself. */
W_TLS_FN bool w_rc_mine(int64_t *rc);
static inline bool w_rc_unique(int64_t *rc) {
  int64_t r = __atomic_load_n(rc, __ATOMIC_RELAXED);
  return r == 1 || (r == -1 && w_rc_mine(rc));
}
/* Switch to shared; returns true if it was owned (so children need sharing too).
   Within limen_forever it becomes immortal instead: nobody else can be
   counting an owned one at that moment. What was shared before stays so. */
W_TLS_FN int64_t w_share_count(int64_t *rc, int64_t r);
W_TLS_FN void w_forever(int64_t on);
static inline bool w_rc_share(int64_t *rc) {
  int64_t r = __atomic_load_n(rc, __ATOMIC_RELAXED);
  if (r > 0) {
    /* another task may hold it now, so it is no longer this boundary's to free
       (every shared object has its count first, right after the header) */
    w_hdr_unlink((WHdr *)rc - 1);
    __atomic_store_n(rc, w_share_count(rc, r), __ATOMIC_RELAXED);
    return true;
  }
  return false;
}
W_RT void *w_raw(size_t n);
__attribute__((noreturn)) W_RT void w_oom(void);
W_RT size_t w_bytes(int64_t count, size_t size);
W_RT void *w_realloc(void *p, size_t n);
W_RT char *w_strdup(const char *c);
W_RT char *w_strndup(const char *c, size_t n);
W_RT void w_leakcheck(void);
W_RT void w_cov_start(const char *const *files, const int32_t *at, unsigned char *hit, int32_t n);

/* A panic boundary: `catch(|| ...)`, and every task. A panic inside one
   jumps back to it; memory and OS handles the abandoned code owned are not
   freed.

   Invariant for jumping out safely: the runtime only panics where no runtime
   structure is half-updated and no lock is held. Range, division and map-key
   checks happen before any write; channel send/close release the channel
   lock first. A failure that cannot meet this (the deadlock detector) calls
   w_fatal_c instead. Keep it that way when adding a w_panic_c call. */


W_TLS_FN void w_out_release_all(void);
__attribute__((noreturn)) W_RT void w_fatal_c(const char *msg, const char *where);
W_RT _Unwind_Reason_Code w_unwind_stop(int version, _Unwind_Action actions, _Unwind_Exception_Class cls, struct _Unwind_Exception *exc, struct _Unwind_Context *ctx, void *param);
W_RT void w_catch_land(WCatch **g);
__attribute__((noreturn)) W_RT void w_unwind_to(WCatch **slot, WCatch *c);
__attribute__((noreturn)) W_RT void w_panic_c(const char *msg, const char *where);
__attribute__((noreturn)) W_RT void w_cancel_unwind(void);
__attribute__((noreturn)) W_RT void w_stop_unwind(void *cell);
__attribute__((noreturn)) W_RT void w_pass_on(int cancel, void *to);
W_RT bool w_stopped(WCatch *c, void *cell);
__attribute__((noreturn)) W_RT void w_unreachable(void);

/* ---------- strings ---------- */

/* rc == 0: immortal literal. cap: the bytes data has room for (a NUL
   always follows the len bytes, in one more); a literal's is 0. Bytes in
   a `mut` place grow into it (Bytes_own), and so does the left side of a
   `+` that nothing else holds (Str_append). */
typedef struct WStr { int64_t rc; int64_t len; char *data; int64_t cap; } WStr;
W_RT WStr *Str_new(int64_t len);
W_RT WStr *Str_from(const char *p, int64_t len);
static inline WStr *Str_dup(WStr *s) { w_rc_inc(&s->rc); return s; }
static inline void Str_drop(WStr *s) { if (w_rc_dec(&s->rc)) w_free(s); }
static inline void Str_share(WStr *s) { w_rc_share(&s->rc); }
/* `limen test --fuzz` builds with LIMEN_FUZZ: texts the program compares are
   told to the fuzzer, which tries one in the other's place. */
#ifdef LIMEN_FUZZ
void w_fuzz_text(WStr *a, WStr *b);
#else
#define w_fuzz_text(a, b) ((void)0)
#endif
static inline bool Str_eq(WStr *a, WStr *b) { w_fuzz_text(a, b); return a->len == b->len && memcmp(a->data, b->data, (size_t)a->len) == 0; }
/* == of two secret texts (std's secret.Secret): it reads all of both, so
   the time it takes says nothing of where they differ, only of their lengths */
static inline bool w_same(WStr *a, WStr *b) {
  if (a->len != b->len) return false;
  volatile unsigned char d = 0;
  for (int64_t i = 0; i < a->len; i++) d = (unsigned char)(d | ((unsigned char)a->data[i] ^ (unsigned char)b->data[i]));
  return d == 0;
}
W_RT int Str_cmp(WStr *a, WStr *b);
W_RT WStr *Str_concat(WStr *a, WStr *b);
/* a + b where nothing reads a afterwards (own.lmn): a is taken, and grows
   in place when nothing else holds it and it has room; b is only read. */
W_RT WStr *Str_append(WStr *a, WStr *b);

/* ---------- buffers and printing ---------- */

typedef struct { char *p; int64_t len, cap; } WBuf;
W_TLS_FN void buf_init(WBuf *b);
W_RT void buf_putn(WBuf *b, const char *s, int64_t n);
W_RT void buf_puts(WBuf *b, const char *s);
W_TLS_FN WStr *buf_take(WBuf *b);
W_RT void fmt_float(char *out, size_t n, double x);
W_RT void buf_escaped(WBuf *b, WStr *s);

/* Deep values without deep recursion. Sharing, comparing and showing a
   value recurse into the objects it holds (enums that contain themselves,
   lists, maps, `dyn`, closures) only W_DEEP objects deep; past that, the
   object is put on a work stack of the thread's, and the outermost call
   finishes the stack before it returns, so a list of a million `Cons`es
   takes no more native stack than a short one. Like dropping (w_release),
   none of these waits or runs Limen code, so the stacks can be the
   thread's.
   - w_share(o, kids): kids shares what o holds; o's count is shared already.
   - w_eq(f, a, b, i): f compares two objects, its i saying where to resume
     (a list's next element); an object put on the stack counts as equal for
     now and is compared later, in the order the recursion would have taken,
     and the first difference ends the whole comparison. A map finding a key
     needs a real answer, so it holds the stack (w_eq_hold) while it looks.
   - w_show(b, f, v, i): f writes v to b. An object put on the stack is
     written later; the text written after it in the meantime is moved to a
     second stack and written back after it, so the output is the same.
   - w_cmp(f, a, b, i): f orders two objects (negative, zero, positive),
     resuming at i as w_eq's does. An object put on the stack counts as
     equal for now and is ordered later, in the order the recursion would
     have taken. A difference found after something was put on the stack in
     the same step comes later in that order, so it goes on the stack too, as
     an answer (w_cmp_res), and the first difference off the stack decides.
   - w_hash(f, o): f hashes o from part i on, starting from h. A hash needs
     its parts' hashes, so when a part goes on the stack, every call waiting
     for it goes on the stack too (w_hash_wait), with the hash so far, and
     each resumes once the part below it is done. The hash is the same as
     the recursion's. Parts are passed by address, so a struct's address
     must outlive the walk: the public X_hash always starts a fresh one. */
#define W_DEEP 32
typedef bool (*WEqFn)(void *, void *, int64_t);
typedef void (*WShowFn)(WBuf *, void *, int64_t);
/* Thread-locals and fibers. A fiber can resume on another thread after it
   waits, and the C compiler takes a thread-local's address to be the same
   all through a function: it may compute it once, before a loop, and use
   it after the fiber has moved. So code that may wait in between (any
   generated function: everything is inlined into it) never touches a
   thread-local itself. It asks a function that is never inlined for the
   address (w_sh_here and the like), and the runtime functions that use
   thread-locals are never inlined (W_TLS_FN). Code that only runs inside
   a walk (the kids, eq_k, cmp_k, show_k and hash functions) may read them
   directly: a walk never waits, and it starts in one of those functions. */
/* `errno` is one of them: the C library declares the function that gives its
   address as one whose answer never changes, so a compiler asks once and
   keeps it over a wait, and the task then reads what a call failed with on
   the thread that it has left. */
#ifndef LIMEN_ONE
__attribute__((noinline, unused)) static int *w_errno_at(void) {
  int *e = &errno;
  __asm__ volatile("" : "+r"(e) : : "memory");
  return e;
}
#undef errno
#define errno (*w_errno_at())
#endif
typedef struct { int busy, depth; } WShTls;
typedef struct { int busy, depth; int64_t n; } WEqTls;
typedef struct { WBuf *buf; int depth; int64_t n; } WShowTls;
extern __thread WShTls w_sh_tls;
extern __thread WEqTls w_eq_tls;
extern __thread WShowTls w_show_tls;
#define w_sh_busy (w_sh_tls.busy)
#define w_sh_depth (w_sh_tls.depth)
#define w_eq_busy (w_eq_tls.busy)
#define w_eq_depth (w_eq_tls.depth)
#define w_eq_n (w_eq_tls.n)
#define w_show_buf (w_show_tls.buf)
#define w_show_depth (w_show_tls.depth)
#define w_show_n (w_show_tls.n)
W_TLS_FN WShTls *w_sh_here(void);
W_TLS_FN WEqTls *w_eq_here(void);
W_TLS_FN WShowTls *w_show_here(void);
W_TLS_FN void w_share_outer(void *o, void (*kids)(void *));
W_TLS_FN void w_share_push(void *o, void (*kids)(void *));
W_TLS_FN bool w_eq_outer(WEqFn f, void *a, void *b, int64_t i);
W_TLS_FN void w_eq_push(WEqFn f, void *a, void *b, int64_t i);
W_TLS_FN void w_show_outer(WBuf *b, WShowFn f, void *v, int64_t i);
W_TLS_FN void w_show_push(WBuf *b, WShowFn f, void *v, int64_t i);
static inline void w_share(void *o, void (*kids)(void *)) {
  WShTls *t = w_sh_here();
  if (__builtin_expect(t->busy && t->depth < W_DEEP, 1)) { t->depth++; kids(o); t->depth--; }
  else if (!t->busy) w_share_outer(o, kids);
  else w_share_push(o, kids);
}
static inline bool w_eq(WEqFn f, void *a, void *b, int64_t i) {
  WEqTls *t = w_eq_here();
  if (__builtin_expect(t->busy && t->depth < W_DEEP, 1)) { t->depth++; bool r = f(a, b, i); t->depth--; return r; }
  if (!t->busy) return w_eq_outer(f, a, b, i);
  w_eq_push(f, a, b, i);
  return true;
}
static inline int w_eq_hold(void) { WEqTls *t = w_eq_here(); int h = t->busy; t->busy = 0; return h; }
static inline void w_eq_resume(int h) { w_eq_here()->busy = h; }
static inline void w_show(WBuf *b, WShowFn f, void *v, int64_t i) {
  WShowTls *t = w_show_here();
  if (__builtin_expect(t->buf == b && t->depth < W_DEEP, 1)) { t->depth++; f(b, v, i); t->depth--; }
  else if (t->buf != b) w_show_outer(b, f, v, i);
  else w_show_push(b, f, v, i);
}
typedef int (*WCmpFn)(void *, void *, int64_t);
typedef uint64_t (*WHashFn)(void *, int64_t, uint64_t);
typedef struct { int busy, depth; int64_t n, base; } WCmpTls;
typedef struct { int busy, depth, susp; } WHashTls;
extern __thread WCmpTls w_cmp_tls;
extern __thread WHashTls w_hash_tls;
#define w_cmp_busy (w_cmp_tls.busy)
#define w_cmp_depth (w_cmp_tls.depth)
#define w_cmp_n (w_cmp_tls.n)
#define w_cmp_base (w_cmp_tls.base)
#define w_hash_busy (w_hash_tls.busy)
#define w_hash_depth (w_hash_tls.depth)
#define w_hash_susp (w_hash_tls.susp)
W_TLS_FN WCmpTls *w_cmp_here(void);
W_TLS_FN WHashTls *w_hash_here(void);
W_TLS_FN int w_cmp_outer(WCmpFn f, void *a, void *b, int64_t i);
W_TLS_FN void w_cmp_push(WCmpFn f, void *a, void *b, int64_t i);
W_TLS_FN uint64_t w_hash_outer(WHashFn f, void *o);
W_TLS_FN void w_hash_push(WHashFn f, void *o);
W_TLS_FN void w_hash_wait(WHashFn f, void *o, int64_t i, uint64_t h);
static inline int w_cmp(WCmpFn f, void *a, void *b, int64_t i) {
  WCmpTls *t = w_cmp_here();
  if (__builtin_expect(t->busy && t->depth < W_DEEP, 1)) { t->depth++; int r = f(a, b, i); t->depth--; return r; }
  if (!t->busy) return w_cmp_outer(f, a, b, i);
  w_cmp_push(f, a, b, i);
  return 0;
}
/* r, a difference just found: the answer now, or on the stack if something
   before it in the order is still to come */
static inline int w_cmp_res(int r) {
  WCmpTls *t = w_cmp_here();
  if (__builtin_expect(t->n == t->base, 1)) return r;
  w_cmp_push(NULL, NULL, NULL, r);
  return 0;
}
#define W_HASH_SEED 0x2545F4914F6CDD1DULL
static inline uint64_t w_hash(WHashFn f, void *o) {
  WHashTls *t = w_hash_here();
  if (__builtin_expect(t->busy && t->depth < W_DEEP, 1)) { t->depth++; uint64_t h = f(o, 0, W_HASH_SEED); t->depth--; return h; }
  if (!t->busy) return w_hash_outer(f, o);
  w_hash_push(f, o);
  return 0;
}

#define Int_dup(x) (x)
#define Int_drop(x) ((void)0)
#define Int_eq(a, b) ((a) == (b))
#define Int_cmp(a, b) ((a) < (b) ? -1 : ((a) > (b) ? 1 : 0))
#define Float_dup(x) (x)
#define Float_drop(x) ((void)0)
#define Float_eq(a, b) ((a) == (b))
#define Bool_dup(x) (x)
#define Bool_drop(x) ((void)0)
#define Bool_eq(a, b) ((a) == (b))
#define Bool_cmp(a, b) ((int)(a) - (int)(b))
#define Unit_dup(x) (x)
#define Unit_drop(x) ((void)0)
#define Unit_eq(a, b) true
#define Unit_cmp(a, b) 0
#define Int_share(x) ((void)0)
#define UInt8_dup(x) (x)
#define UInt16_dup(x) (x)
#define UInt32_dup(x) (x)
#define UInt64_dup(x) (x)
#define UInt8_drop(x) ((void)0)
#define UInt16_drop(x) ((void)0)
#define UInt32_drop(x) ((void)0)
#define UInt64_drop(x) ((void)0)
#define UInt8_share(x) ((void)0)
#define UInt16_share(x) ((void)0)
#define UInt32_share(x) ((void)0)
#define UInt64_share(x) ((void)0)
#define UInt8_eq(a, b) ((a) == (b))
#define UInt16_eq(a, b) ((a) == (b))
#define UInt32_eq(a, b) ((a) == (b))
#define UInt64_eq(a, b) ((a) == (b))
#define UInt8_cmp(a, b) ((a) < (b) ? -1 : ((a) > (b) ? 1 : 0))
#define UInt16_cmp(a, b) ((a) < (b) ? -1 : ((a) > (b) ? 1 : 0))
#define UInt32_cmp(a, b) ((a) < (b) ? -1 : ((a) > (b) ? 1 : 0))
#define UInt64_cmp(a, b) ((a) < (b) ? -1 : ((a) > (b) ? 1 : 0))
#define UInt8_show(b, x, t) UInt_show(b, (uint64_t)(x), t)
#define UInt16_show(b, x, t) UInt_show(b, (uint64_t)(x), t)
#define UInt32_show(b, x, t) UInt_show(b, (uint64_t)(x), t)
#define UInt64_show(b, x, t) UInt_show(b, (uint64_t)(x), t)
/* Int8 to Int32: C's int8_t to int32_t, shown and hashed as the Int of
   the same value */
#define Int8_dup(x) (x)
#define Int16_dup(x) (x)
#define Int32_dup(x) (x)
#define Int8_drop(x) ((void)0)
#define Int16_drop(x) ((void)0)
#define Int32_drop(x) ((void)0)
#define Int8_share(x) ((void)0)
#define Int16_share(x) ((void)0)
#define Int32_share(x) ((void)0)
#define Int8_eq(a, b) ((a) == (b))
#define Int16_eq(a, b) ((a) == (b))
#define Int32_eq(a, b) ((a) == (b))
#define Int8_cmp(a, b) ((a) < (b) ? -1 : ((a) > (b) ? 1 : 0))
#define Int16_cmp(a, b) ((a) < (b) ? -1 : ((a) > (b) ? 1 : 0))
#define Int32_cmp(a, b) ((a) < (b) ? -1 : ((a) > (b) ? 1 : 0))
#define Int8_show(b, x, t) Int_show(b, (int64_t)(x), t)
#define Int16_show(b, x, t) Int_show(b, (int64_t)(x), t)
#define Int32_show(b, x, t) Int_show(b, (int64_t)(x), t)
#define Float_share(x) ((void)0)
#define Float32_dup(x) (x)
#define Float32_drop(x) ((void)0)
#define Float32_share(x) ((void)0)
#define Float32_eq(a, b) ((a) == (b))
W_RT int Float32_cmp(float a, float b);
W_RT void Float32_show(WBuf *b, float x, bool top);
#define Bool_share(x) ((void)0)
#define Unit_share(x) ((void)0)
W_RT int Float_cmp(double a, double b);
W_RT void Int_show(WBuf *b, int64_t x, bool top);
W_RT void UInt_show(WBuf *b, uint64_t x, bool top);
W_RT void Float_show(WBuf *b, double x, bool top);
W_RT void Bool_show(WBuf *b, bool x, bool top);
W_RT void Unit_show(WBuf *b, W_Unit x, bool top);
W_RT void Str_show(WBuf *b, WStr *s, bool top);

/* ---------- arithmetic ---------- */

/* `+`, `-` and `*` on integers: a result the type does not hold panics.
   (`+%`, `-%` and `*%` wrap, and are C's own operators under -fwrapv.) */
#define W_OVER(NAME, T)                                                                        \
  static inline T w_add##NAME(T a, T b, const char *where) {                                   \
    T r; if (__builtin_expect(__builtin_add_overflow(a, b, &r), 0)) w_panic_c("integer overflow", where); return r; } \
  static inline T w_sub##NAME(T a, T b, const char *where) {                                   \
    T r; if (__builtin_expect(__builtin_sub_overflow(a, b, &r), 0)) w_panic_c("integer overflow", where); return r; } \
  static inline T w_mul##NAME(T a, T b, const char *where) {                                   \
    T r; if (__builtin_expect(__builtin_mul_overflow(a, b, &r), 0)) w_panic_c("integer overflow", where); return r; }
W_OVER(, int64_t)
W_OVER(_i8, int8_t) W_OVER(_i16, int16_t) W_OVER(_i32, int32_t)
W_OVER(_u8, uint8_t) W_OVER(_u16, uint16_t) W_OVER(_u32, uint32_t) W_OVER(_u64, uint64_t)

/* The division of a Simd's lanes, which wrap: the smallest over -1 is
   itself. */
static inline int64_t w_div_wrap(int64_t a, int64_t b, const char *where) {
  if (b == 0) w_panic_c("division by zero", where);
  if (b == -1) return (int64_t)(0 - (uint64_t)a);
  return a / b;
}
/* Of integers of `bits` bits, whose smallest over -1 does not fit. */
static inline int64_t w_div_n(int64_t a, int64_t b, int bits, const char *where) {
  if (b == 0) w_panic_c("division by zero", where);
  if (b == -1) {
    if (a == (int64_t)(~(uint64_t)0 << (bits - 1))) w_panic_c("integer overflow", where);
    return -a;
  }
  return a / b;
}
static inline int64_t w_div(int64_t a, int64_t b, const char *where) { return w_div_n(a, b, 64, where); }
static inline int64_t w_mod(int64_t a, int64_t b, const char *where) {
  if (b == 0) w_panic_c("division by zero", where);
  if (b == -1) return 0;
  return a % b;
}
/* Shifts: a negative count panics, a count of 64 or more shifts every bit
   out (no undefined behaviour in C). `>>` keeps the sign; w_ushr is
   Int.shift_right_unsigned, which shifts in zeros. */
static inline int64_t w_shl(int64_t a, int64_t n, const char *where) {
  if (n < 0) w_panic_c("negative shift count", where);
  return n >= 64 ? 0 : (int64_t)((uint64_t)a << n);
}
static inline int64_t w_shr(int64_t a, int64_t n, const char *where) {
  if (n < 0) w_panic_c("negative shift count", where);
  return a >> (n >= 64 ? 63 : n);
}
static inline int64_t w_ushr(int64_t a, int64_t n, const char *where) {
  if (n < 0) w_panic_c("negative shift count", where);
  return n >= 64 ? 0 : (int64_t)((uint64_t)a >> n);
}
/* Int8 to Int32 are worked out with the Int helpers, then cast to the
   width (selfhost/cgen.lmn). UInt8 to UInt64: C's unsigned types, which wrap; the operators cast
   back to the type, since C promotes the narrow ones to int. Division by
   zero panics, and a shift of the type's width or more shifts every bit
   out. */
static inline uint64_t w_udiv(uint64_t a, uint64_t b, const char *where) {
  if (b == 0) w_panic_c("division by zero", where);
  return a / b;
}
static inline uint64_t w_umod(uint64_t a, uint64_t b, const char *where) {
  if (b == 0) w_panic_c("division by zero", where);
  return a % b;
}
static inline uint64_t w_ushl_n(uint64_t a, uint64_t n, int bits) { return n >= (uint64_t)bits ? 0 : a << n; }
static inline uint64_t w_ushr_n(uint64_t a, uint64_t n, int bits) { return n >= (uint64_t)bits ? 0 : a >> n; }
static inline uint64_t w_urot(uint64_t x, int64_t k, int bits, int left) {
  int64_t r = k % bits; if (r < 0) r += bits;
  if (!left) r = (bits - r) % bits;
  if (r == 0) return x;
  uint64_t m = bits == 64 ? ~(uint64_t)0 : (((uint64_t)1 << bits) - 1);
  return ((x << r) | (x >> (bits - r))) & m;
}
static inline double w_u2f(uint64_t x) { return lc_u2f(x); }
static inline int64_t w_f2i(double x) { return lc_f2i(x); }
static inline int64_t w_abs(int64_t x, int bits, const char *where) {
  if (x == (int64_t)(~(uint64_t)0 << (bits - 1))) w_panic_c("integer overflow", where);
  return x < 0 ? -x : x;
}
__attribute__((noreturn)) W_RT void w_panic_index(int64_t i, int64_t len, const char *where);
__attribute__((noreturn)) W_RT void w_panic_truncate(int64_t n, int64_t len, const char *where);

/* Bounds check for fixed-size arrays; with a constant size and a loop guard
   the C compiler removes it. */
static inline int64_t w_idx(int64_t i, int64_t n, const char *where) {
  if ((uint64_t)i >= (uint64_t)n) w_panic_index(i, n, where);
  return i;
}

/* ---------- lists ---------- */

#define LIMEN_LIST_STRUCT(L, T) struct L { int64_t rc; int64_t len; int64_t cap; T *data; };

#define LIMEN_LIST_FUNCS(L, T, P)                                                              \
  static inline void L##_kids(void *o) { L *l = (L *)o; for (int64_t i = 0; i < l->len; i++) P##_drop(l->data[i]); } \
  static inline L *L##_new(int64_t cap) {                                                     \
    L *l = (L *)w_alloc_k(sizeof(L), WK_LIST);                                                \
    w_set_kids(l, L##_kids);                                                                  \
    l->rc = 1; l->len = 0; l->cap = w_list_room(cap, sizeof(T));                              \
    l->data = (T *)w_alloc(w_bytes(l->cap, sizeof(T)));                                       \
    return l;                                                                                 \
  }                                                                                           \
  static inline L *L##_dup(L *l) { w_rc_inc(&l->rc); return l; }                       \
  static inline void L##_drop(L *l) { if (w_rc_dec(&l->rc)) w_release(l); }                  \
  __attribute__((noinline, cold)) static inline void L##_copy(L **p) {                       \
    L *l = *p;                                                                                \
    L *c = L##_new(l->len);                                                                   \
    for (int64_t i = 0; i < l->len; i++) c->data[i] = P##_dup(l->data[i]);                   \
    c->len = l->len;                                                                          \
    *p = c;                                                                                   \
    L##_drop(l);                                                                              \
  }                                                                                           \
  static inline void L##_share_kids(void *o) { L *l = (L *)o; for (int64_t i = 0; i < l->len; i++) P##_share(l->data[i]); } \
  static inline void L##_share(L *l) { if (w_rc_share(&l->rc)) w_share(l, L##_share_kids); } \
  static inline void L##_unique(L **p) { if (__builtin_expect(!w_rc_unique(&(*p)->rc), 0)) L##_copy(p); } \
  __attribute__((noinline)) static inline void L##_grow(L *l) {                              \
    if (l->cap > INT64_MAX / 2) w_oom();                                                      \
    l->cap *= 2; l->data = (T *)w_brealloc(l->data, w_bytes(l->cap, sizeof(T)));              \
  }                                                                                           \
  static inline void L##_push_u(L **p, T v) {                                          \
    L *l = *p;                                                                                \
    if (__builtin_expect(l->len == l->cap, 0)) L##_grow(l);                                   \
    l->data[l->len++] = v;                                                                    \
  }                                                                                           \
  static inline void L##_push(L **p, T v) { L##_unique(p); L##_push_u(p, v); }         \
  /* keeps the first n items, dropping the rest; the room stays */                            \
  static inline void L##_truncate(L **p, int64_t n, const char *where) {                      \
    if (n < 0 || n > (*p)->len) w_panic_truncate(n, (*p)->len, where);                        \
    if (n == (*p)->len) return;                                                               \
    L##_unique(p);                                                                            \
    L *l = *p;                                                                                \
    for (int64_t i = n; i < l->len; i++) P##_drop(l->data[i]);                                \
    l->len = n;                                                                               \
  }                                                                                           \
  static inline void L##_reserve(L **p, int64_t cap) {                                        \
    L##_unique(p);                                                                            \
    L *l = *p;                                                                                \
    if (l->cap < cap) { l->data = (T *)w_brealloc(l->data, w_bytes(cap, sizeof(T))); l->cap = cap; } \
  }                                                                                           \
  static inline T *L##_at(L *l, int64_t i, const char *where) {                        \
    if (i < 0 || i >= l->len) w_panic_index(i, l->len, where);                                \
    return &l->data[i];                                                                       \
  }                                                                                           \
  /* from element i on; once an element is left on the stack, the rest of   \
     the list goes on after it */                                                             \
  static inline bool L##_eq_k(void *pa, void *pb, int64_t i) {                                \
    L *a = (L *)pa, *b = (L *)pb;                                                             \
    for (; i < a->len; i++) {                                                                 \
      int64_t n = w_eq_n;                                                                     \
      if (!P##_eq(a->data[i], b->data[i])) return false;                                      \
      if (w_eq_n != n) { if (i + 1 < a->len) w_eq_push(L##_eq_k, a, b, i + 1); return true; } \
    }                                                                                         \
    return true;                                                                              \
  }                                                                                           \
  static inline bool L##_eq(L *a, L *b) { return a->len == b->len && w_eq(L##_eq_k, a, b, 0); }     \
  static inline void L##_show_k(WBuf *b, void *o, int64_t i) {                                \
    L *l = (L *)o;                                                                            \
    if (i == 0) buf_puts(b, "[");                                                             \
    for (; i < l->len; i++) {                                                                 \
      if (i) buf_puts(b, ", ");                                                               \
      int64_t n = w_show_n;                                                                   \
      P##_show(b, l->data[i], false);                                                         \
      if (w_show_n != n && i + 1 < l->len) { w_show_push(b, L##_show_k, l, i + 1); return; }  \
    }                                                                                         \
    buf_puts(b, "]");                                                                         \
  }                                                                                           \
  static inline void L##_show(WBuf *b, L *l, bool top) { (void)top; w_show(b, L##_show_k, l, 0); }  \
  static inline L *L##_slice(L *l, int64_t from, int64_t to) {                                \
    if (from < 0) from = 0; if (to > l->len) to = l->len; if (to < from) to = from;           \
    L *c = L##_new(to - from);                                                                \
    for (int64_t i = from; i < to; i++) c->data[c->len++] = P##_dup(l->data[i]);             \
    return c;                                                                                 \
  }                                                                                           \
  static inline L *L##_concat(L *a, L *b) {                                                   \
    L *c = L##_new(a->len + b->len);                                                          \
    for (int64_t i = 0; i < a->len; i++) c->data[c->len++] = P##_dup(a->data[i]);           \
    for (int64_t i = 0; i < b->len; i++) c->data[c->len++] = P##_dup(b->data[i]);           \
    return c;                                                                                 \
  }                                                                                           \
  static inline L *L##_reverse(L *l) {                                                        \
    L *c = L##_new(l->len);                                                                   \
    for (int64_t i = l->len - 1; i >= 0; i--) c->data[c->len++] = P##_dup(l->data[i]);      \
    return c;                                                                                 \
  }                                                                                           \
  static inline bool L##_contains(L *l, T x) {                                                \
    for (int64_t i = 0; i < l->len; i++) if (P##_eq(l->data[i], x)) return true;             \
    return false;                                                                             \
  }

/* A stable sort by the element type's P##_cmp order. What it moves are items:
   an element's number with its lead, 64 bits that go in the order of what the
   element starts with (limen_sort.h). The sorted list is built only once they
   are in order: a cancellation at one of the checkpoints on the way frees the
   two buffers of items and leaves the list as it was. LEAD is the lead of
   element x, and CMP then L##_by, or NULL if a lead is all there is to an
   element. TEXT is how far into an element the text is that comes next: the
   one it starts with (LEAD is 0 then), or the one after what the lead tells
   all of, as in (count, word); -1 if there is none. Instantiated for Int and
   Str after W_CHECK, below. */
typedef struct { uint64_t k; int64_t i; } WSortItem;
typedef int (*WSortCmp)(const void *data, int64_t i, int64_t j);
W_RT void w_sort_ints(int64_t *a, int64_t *b, int64_t n);
W_RT void w_sort_items(WSortItem *a, WSortItem *b, int64_t n, const void *data, WSortCmp cmp, const void *texts, int64_t size);
#define W_SORT_SMALL 12   /* so few are put in their places one by one */
static inline uint64_t w_lead_int(int64_t x) { return (uint64_t)x ^ (uint64_t)1 << 63; }
/* Float_cmp's order: a NaN first, and -0.0 with 0.0 */
static inline uint64_t w_lead_float(double x) {
  uint64_t k;
  if (x != x) return 0;
  x += 0.0;
  memcpy(&k, &x, sizeof k);
  return k >> 63 ? ~k : k | (uint64_t)1 << 63;
}
static inline void w_raw_drop(void *p) { free(*(void **)p); }
#define LIMEN_LIST_SORT(L, T, P, LEAD, CMP, TEXT)                                              \
  static inline int L##_by(const void *data, int64_t i, int64_t j) { const T *d = (const T *)data; return P##_cmp(d[i], d[j]); } \
  static inline L *L##_sort(L *l) {                                                           \
    int64_t n = l->len;                                                                       \
    if (n <= W_SORT_SMALL) {                                                                  \
      L *c = L##_new(n);                                                                      \
      for (int64_t i = 0; i < n; i++) {                                                       \
        T x = l->data[i];                                                                     \
        int64_t j = i;                                                                        \
        for (; j > 0 && P##_cmp(x, c->data[j - 1]) < 0; j--) c->data[j] = c->data[j - 1];     \
        c->data[j] = x;                                                                       \
      }                                                                                       \
      for (int64_t i = 0; i < n; i++) (void)P##_dup(c->data[i]);                              \
      c->len = n;                                                                             \
      return c;                                                                               \
    }                                                                                         \
    uint8_t a_o = 1, b_o = 1;                                                                 \
    WSortItem *a = (WSortItem *)w_raw(w_bytes(n, sizeof *a)); W_CL(a, w_raw_drop);            \
    WSortItem *b = (WSortItem *)w_raw(w_bytes(n, sizeof *b)); W_CL(b, w_raw_drop);            \
    for (int64_t i = 0; i < n; i++) { T x = l->data[i]; (void)x; a[i].k = LEAD; a[i].i = i; } \
    w_sort_items(a, b, n, l->data, CMP, TEXT < 0 ? NULL : (char *)l->data + (TEXT), sizeof(T)); \
    free(b);                                                                                  \
    b = NULL;                                                                                 \
    L *c = L##_new(n);                                                                        \
    for (int64_t i = 0; i < n; i++) c->data[c->len++] = P##_dup(l->data[a[i].i]);           \
    return c;                                                                                 \
  }

/* ---------- maps: insertion-ordered hash tables with copy-on-write ----------
   Entries live in arrays in insertion order; removed entries stay as holes
   (live = 0) until the next rehash compacts them. idx is an open-addressing
   table, at most half full, of entry positions, each under the high bits of
   its key's hash: a place with other bits there is passed by without a look
   at its key. An entry's place is W_IDX_GONE once it is removed.
   hot is one more than the entry the last `get` found, or 0. It is a guess,
   checked against the key itself, for the `m[k] = v` that often follows
   (`m[w] = (m.get(w) ?? 0) + 1`): that one then neither hashes nor looks for
   the key again. A shared map, which others may be reading, has none. */
#define W_IDX_BITS 40
/* From W_TXT_FROM entries on, a map whose keys are text keeps of each key, in
   txt, what tells it apart without going to where the text is, which is
   somewhere else in memory for every key: a text of up to 15 bytes itself
   (SipHash's last two words of it: b has the length in its high byte), or of
   a longer one its hash and length, with 255 up there. Two short texts are
   the same when their WTxts are; two long ones, when their bytes are too. */
#define W_TXT_FROM 64
#ifdef LIMEN_FUZZ
#define W_IS_TEXT(K) 0      /* the fuzzer is to see the texts compared */
#else
#define W_IS_TEXT(K) _Generic((K *)0, WStr **: 1, default: 0)
#endif
#define W_TXT_LONG(x) ((x).b >> 56 == 255)
/* the hash of a text, Str_hash's, and its WTxt; the hash again */
W_RT uint64_t w_txt_hash(WTxt *x, const WStr *s);
/* a text of up to 15 bytes, itself */
static inline WTxt w_txt_short(const WStr *s) {
  const unsigned char *in = (const unsigned char *)s->data;
  uint64_t n = (uint64_t)s->len;
  WTxt x = { 0, 0 };
  if (n >= 8) {
    memcpy(&x.a, in, 8);
    if (n > 8) { memcpy(&x.b, in + n - 8, 8); x.b >>= 8 * (16 - n); }
  } else if (n >= 4) {
    uint32_t lo, hi;
    memcpy(&lo, in, 4); memcpy(&hi, in + n - 4, 4);
    x.b = (uint64_t)lo | (uint64_t)hi << (8 * (n - 4));
  } else if (n) x.b = (uint64_t)in[0] | (uint64_t)in[n / 2] << (8 * (n / 2)) | (uint64_t)in[n - 1] << (8 * (n - 1));
  x.b |= n << 56;
  return x;
}
static inline bool w_txt_is(const WTxt *y, const WStr *s) {
  if (s->len > 15) return false;
  WTxt x = w_txt_short(s);
  return x.a == y->a && x.b == y->b;
}
W_RT uint64_t w_txt_again(WTxt x);
#define W_IDX_GONE (-2)   /* -1: free */
#define W_IDX_TAG(h) ((int64_t)((h) >> (W_IDX_BITS + 1) << W_IDX_BITS))
#define W_IDX_AT(e) ((e) & (((int64_t)1 << W_IDX_BITS) - 1))

/* A random seed per process, so nobody can choose keys that collide (hash
   flooding). Iteration follows insertion order, so output never depends on it. */
/* SipHash-1-3 with a 128-bit key from /dev/urandom: a keyed hash, so keys
   cannot be chosen to collide without knowing the key. Texts are hashed so;
   integers by w_int_hash, with keys of its own. */
extern uint64_t g_hash_k0, g_hash_k1, g_hash_int0, g_hash_int1;
W_RT void w_seed_hash(void);
/* Held while the tables of a `@const` function's maps are filled, once. */
W_RT void w_const_lock(void);
W_RT void w_const_unlock(void);
#define W_ROTL(x, b) (uint64_t)(((x) << (b)) | ((x) >> (64 - (b))))
#define W_SIPROUND                                                          \
  do {                                                                      \
    v0 += v1; v1 = W_ROTL(v1, 13); v1 ^= v0; v0 = W_ROTL(v0, 32);           \
    v2 += v3; v3 = W_ROTL(v3, 16); v3 ^= v2;                                \
    v0 += v3; v3 = W_ROTL(v3, 21); v3 ^= v0;                                \
    v2 += v1; v1 = W_ROTL(v1, 17); v1 ^= v2; v2 = W_ROTL(v2, 32);           \
  } while (0)
W_RT uint64_t w_siphash13(const unsigned char *in, size_t len);
/* The two halves of a * b, one on the other. */
static inline uint64_t w_mul_fold(uint64_t a, uint64_t b) {
#ifdef __SIZEOF_INT128__
  unsigned __int128 p = (unsigned __int128)a * b;
  return (uint64_t)p ^ (uint64_t)(p >> 64);
#else
  uint64_t al = (uint32_t)a, ah = a >> 32, bl = (uint32_t)b, bh = b >> 32;
  uint64_t ll = al * bl, m = ah * bl + (ll >> 32), n = al * bh + (uint32_t)m;
  return (n << 32 | (uint32_t)ll) ^ (ah * bh + (m >> 32) + (n >> 32));
#endif
}
/* An integer's hash: multiplied twice by keys that are random in each process,
   as Go does without AES instructions. In a large map a SipHash costs more
   than the rest of the lookup: its hundred instructions leave the processor
   no room to look ahead to the next one. Nobody can choose integers that
   collide without the random keys, which no output depends on. */
static inline uint64_t UInt_hash_(uint64_t x) {
  return w_mul_fold(w_mul_fold(x ^ g_hash_int0, g_hash_int1) ^ g_hash_int1, g_hash_int0);
}
static inline uint64_t Int_hash(int64_t x) { return UInt_hash_((uint64_t)x); }
#define UInt8_hash(x) UInt_hash_((uint64_t)(x))
#define UInt16_hash(x) UInt_hash_((uint64_t)(x))
#define UInt32_hash(x) UInt_hash_((uint64_t)(x))
#define UInt64_hash(x) UInt_hash_((uint64_t)(x))
#define Int8_hash(x) UInt_hash_((uint64_t)(int64_t)(x))
#define Int16_hash(x) UInt_hash_((uint64_t)(int64_t)(x))
#define Int32_hash(x) UInt_hash_((uint64_t)(int64_t)(x))
static inline uint64_t Unit_hash(W_Unit u) { (void)u; return 0; }
static inline uint64_t Bool_hash(bool b) { return b ? 0x51ED27F1ULL : 0x2545F491ULL; }
/* Combine the hashes of a struct's fields (boost's hash_combine). */
static inline uint64_t w_hash_mix(uint64_t h, uint64_t x) { return h ^ (x + 0x9E3779B97F4A7C15ULL + (h << 6) + (h >> 2)); }
static inline uint64_t Str_hash(WStr *s) { return w_siphash13((const unsigned char *)s->data, (size_t)s->len); }
__attribute__((noreturn)) W_RT void w_panic_key(WBuf *key, const char *where);

/* A map of up to W_MAP_SMALL entries has no table: looking at each is as
   quick as working out a hash, and most maps are small (an object's labels).
   Its keys, values and live are one block then, which keys points to, and
   idx is NULL. An empty one has no block. */
#define W_MAP_SMALL 8
typedef struct { size_t vals, live, size; } WMapRoom;
static inline WMapRoom w_map_room(int64_t cap, size_t key, size_t val) {
  WMapRoom r;
  r.vals = (w_bytes(cap, key) + 15) & ~(size_t)15;
  r.live = r.vals + w_bytes(cap, val);
  r.size = r.live + (size_t)cap;
  return r;
}
/* the room of a map that had cap and is full, but for len of its entries gone */
static inline int64_t w_map_more(int64_t cap, int64_t len) { return cap == 0 ? 4 : len * 2 < cap ? cap : cap * 2; }
#define LIMEN_MAP_STRUCT(M, K, V) \
  struct M { int64_t rc; int64_t len, n, cap, icap; K *keys; V *vals; uint8_t *live; int64_t *idx; int64_t hot; WTxt *txt; };

#define LIMEN_MAP_FUNCS(M, K, KN, V, VN)                                                       \
  static inline void M##_kids(void *o) {                                                      \
    M *m = (M *)o;                                                                            \
    for (int64_t i = 0; i < m->n; i++) if (m->live[i]) { KN##_drop(m->keys[i]); VN##_drop(m->vals[i]); } \
  }                                                                                           \
  static inline M *M##_new(void) {                                                            \
    M *m = (M *)w_alloc_k(sizeof(M), WK_MAP);                                                 \
    w_set_kids(m, M##_kids);                                                                  \
    m->rc = 1; m->len = 0; m->n = 0; m->cap = 0; m->icap = 0; m->hot = 0; m->txt = NULL;      \
    m->keys = NULL; m->vals = NULL; m->live = NULL; m->idx = NULL;                            \
    return m;                                                                                 \
  }                                                                                           \
  static inline M *M##_dup(M *m) { w_rc_inc(&m->rc); return m; }                       \
  static inline void M##_drop(M *m) { if (w_rc_dec(&m->rc)) w_release(m); }                  \
  static inline void M##_share_kids(void *o) {                                                \
    M *m = (M *)o;                                                                            \
    for (int64_t i = 0; i < m->n; i++) if (m->live[i]) { KN##_share(m->keys[i]); VN##_share(m->vals[i]); } \
  }                                                                                           \
  static inline void M##_share(M *m) { if (w_rc_share(&m->rc)) w_share(m, M##_share_kids); } \
  /* k's hash, and what txt would have of it */                                               \
  static inline uint64_t M##_hash_of(M *m, K *k, WTxt *x) {                                   \
    if (W_IS_TEXT(K) && m->txt) return w_txt_hash(x, *(WStr **)(void *)k);                    \
    return KN##_hash(*k);                                                                     \
  }                                                                                           \
  static inline bool M##_same(M *m, int64_t j, K k, WTxt x) {                                 \
    if (W_IS_TEXT(K) && m->txt)                                                               \
      return m->txt[j].a == x.a && m->txt[j].b == x.b && (!W_TXT_LONG(x) || KN##_eq(m->keys[j], k));\
    return KN##_eq(m->keys[j], k);                                                            \
  }                                                                                           \
  /* the same, of a k not hashed yet */                                                       \
  static inline bool M##_is(M *m, int64_t j, K k) {                                           \
    return (W_IS_TEXT(K) && m->txt && w_txt_is(&m->txt[j], *(WStr **)(void *)&k)) || KN##_eq(m->keys[j], k);\
  }                                                                                           \
  /* the place in idx of k, whose hash is h: where it would go if it is not there */          \
  static inline uint64_t M##_place(M *m, K k, uint64_t h, WTxt x) {                           \
    uint64_t mask = (uint64_t)m->icap - 1;                                                    \
    int64_t tag = W_IDX_TAG(h);                                                               \
    for (h &= mask;; h = (h + 1) & mask) {                                                    \
      int64_t e = m->idx[h];                                                                  \
      if (e == -1 || ((uint64_t)(e ^ tag) >> W_IDX_BITS == 0 && M##_same(m, W_IDX_AT(e), k, x))) return h;\
    }                                                                                         \
  }                                                                                           \
  /* the entry of k, or -1: then h is its hash and at where it goes in idx, if there is one */\
  static inline int64_t M##_find(M *m, K *k, uint64_t *h, int64_t *at, WTxt *x) {             \
    if (!m->idx) {                                                                            \
      *h = 0; *at = -1;                                                                       \
      for (int64_t j = 0; j < m->n; j++) if (m->live[j] && KN##_eq(m->keys[j], *k)) return j; \
      return -1;                                                                              \
    }                                                                                         \
    *h = M##_hash_of(m, k, x); *at = (int64_t)M##_place(m, *k, *h, *x);                       \
    int64_t e = m->idx[*at];                                                                  \
    return e == -1 ? -1 : W_IDX_AT(e);                                                        \
  }                                                                                           \
  /* fill the table: of a map that is the program's data (`@const`) too */                    \
  static inline void M##_index(M *m) {                                                        \
    uint64_t mask = (uint64_t)m->icap - 1;                                                    \
    memset(m->idx, 0xff, (size_t)m->icap * sizeof(int64_t));                                  \
    for (int64_t j = 0; j < m->n; j++) {                                                      \
      uint64_t h = W_IS_TEXT(K) && m->txt ? w_txt_again(m->txt[j]) : KN##_hash(m->keys[j]);   \
      int64_t tag = W_IDX_TAG(h);                                                             \
      for (h &= mask; m->idx[h] != -1;) h = (h + 1) & mask;                                   \
      m->idx[h] = tag | j;                                                                    \
    }                                                                                         \
  }                                                                                           \
  /* compact the holes away and rebuild idx, sized for cap entries */                         \
  static inline void M##_rehash(M *m, int64_t cap) {                                          \
    int64_t w = 0;                                                                            \
    for (int64_t i = 0; i < m->n; i++)                                                        \
      if (m->live[i]) {                                                                       \
        if (W_IS_TEXT(K) && m->txt) m->txt[w] = m->txt[i];                                    \
        m->keys[w] = m->keys[i]; m->vals[w] = m->vals[i]; m->live[w] = 1; w++;                \
      }                                                                                       \
    m->n = w;                                                                                 \
    if (cap <= W_MAP_SMALL) {                                                                 \
      if (cap == m->cap) return;                                                              \
      WMapRoom to = w_map_room(cap, sizeof(K), sizeof(V));                                    \
      char *p = (char *)w_alloc(to.size);                                                     \
      if (w) { memcpy(p, m->keys, (size_t)w * sizeof(K)); memcpy(p + to.vals, m->vals, (size_t)w * sizeof(V)); }\
      memset(p + to.live, 1, (size_t)w);                                                      \
      w_free(m->keys);                                                                        \
      m->keys = (K *)(void *)p; m->vals = (V *)(void *)(p + to.vals); m->live = (uint8_t *)p + to.live;\
      m->cap = cap;                                                                           \
      return;                                                                                 \
    }                                                                                         \
    if (!m->idx) {                                                                            \
      /* the first table: each part has a block of its own from here on */                    \
      K *keys = m->keys; V *vals = m->vals;                                                   \
      m->keys = (K *)w_alloc(w_bytes(cap, sizeof(K)));                                        \
      m->vals = (V *)w_alloc(w_bytes(cap, sizeof(V)));                                        \
      m->live = (uint8_t *)w_alloc((size_t)cap);                                              \
      if (w) { memcpy(m->keys, keys, (size_t)w * sizeof(K)); memcpy(m->vals, vals, (size_t)w * sizeof(V)); }\
      memset(m->live, 1, (size_t)w);                                                          \
      w_free(keys);                                                                           \
    }                                                                                         \
    if (cap != m->cap) {                                                                      \
      m->keys = (K *)w_brealloc(m->keys, w_bytes(cap, sizeof(K)));                            \
      m->vals = (V *)w_brealloc(m->vals, w_bytes(cap, sizeof(V)));                            \
      m->live = (uint8_t *)w_brealloc(m->live, (size_t)cap);                                  \
      if (W_IS_TEXT(K) && cap >= W_TXT_FROM) {                                                \
        bool had = m->txt != NULL;                                                            \
        m->txt = (WTxt *)(had ? w_brealloc(m->txt, w_bytes(cap, sizeof(WTxt))) : w_alloc(w_bytes(cap, sizeof(WTxt))));\
        if (!had) for (int64_t i = 0; i < w; i++) (void)w_txt_hash(&m->txt[i], *(WStr **)(void *)&m->keys[i]);\
      }                                                                                       \
      m->cap = cap;                                                                           \
    }                                                                                         \
    int64_t icap = 16;                                                                        \
    while (icap < 2 * cap) icap *= 2;                                                         \
    if (icap != m->icap) {                                                                    \
      w_free(m->idx);                                                                         \
      m->idx = (int64_t *)w_alloc(w_bytes(icap, sizeof(int64_t)));                            \
      m->icap = icap;                                                                         \
    }                                                                                         \
    M##_index(m);                                                                             \
  }                                                                                           \
  __attribute__((noinline)) static inline void M##_grow(M *m) {                              \
    if (m->cap > (int64_t)1 << (W_IDX_BITS - 2)) w_oom();                                     \
    M##_rehash(m, w_map_more(m->cap, m->len));                                                \
  }                                                                                           \
  /* a new entry, whose key has the hash h (and x) and would go to place at, or anywhere (-1) */\
  static inline void M##_insert_new(M *m, K k, V v, uint64_t h, int64_t at, WTxt x) {         \
    if (__builtin_expect(m->n == m->cap, 0)) {                                                \
      bool had = m->idx != NULL;                                                              \
      M##_grow(m); at = -1;                                                                   \
      if (!had && m->idx) h = M##_hash_of(m, &k, &x);                                         \
      else if (W_IS_TEXT(K) && m->txt) (void)w_txt_hash(&x, *(WStr **)(void *)&k);   /* it may be new */\
    }                                                                                         \
    int64_t j = m->n++;                                                                       \
    m->keys[j] = k; m->vals[j] = v; m->live[j] = 1; m->len++;                                 \
    if (W_IS_TEXT(K) && m->txt) m->txt[j] = x;                                                \
    if (!m->idx) return;                                                                      \
    if (at < 0) {                                                                             \
      uint64_t mask = (uint64_t)m->icap - 1, i = h & mask;                                    \
      while (m->idx[i] != -1) i = (i + 1) & mask;                                             \
      at = (int64_t)i;                                                                        \
    }                                                                                         \
    m->idx[at] = W_IDX_TAG(h) | j;                                                            \
  }                                                                                           \
  __attribute__((noinline, cold)) static inline void M##_copy(M **p) {                       \
    M *m = *p;                                                                                \
    M *c = M##_new();                                                                         \
    int64_t cap = m->len ? 4 : 0;                                                             \
    while (cap < m->len) cap *= 2;                                                            \
    if (cap != c->cap) M##_rehash(c, cap);                                                    \
    for (int64_t i = 0; i < m->n; i++)                                                        \
      if (m->live[i]) {                                                                       \
        WTxt x = { 0, 0 };                                                                    \
        uint64_t h = c->idx ? M##_hash_of(c, &m->keys[i], &x) : 0;                            \
        M##_insert_new(c, KN##_dup(m->keys[i]), VN##_dup(m->vals[i]), h, -1, x);              \
      }                                                                                       \
    *p = c;                                                                                   \
    M##_drop(m);                                                                              \
  }                                                                                           \
  static inline void M##_unique(M **p) { if (__builtin_expect(!w_rc_unique(&(*p)->rc), 0)) M##_copy(p); } \
  /* m[k] = v: consumes k and v */                                                            \
  static inline void M##_put(M **p, K k, V v) {                                               \
    M##_unique(p);                                                                            \
    M *m = *p;                                                                                \
    WTxt x = { 0, 0 };                                                                        \
    int64_t t = m->hot - 1;                                                                   \
    m->hot = 0;                                                                               \
    if (t < 0 || t >= m->n || !m->live[t] || !M##_is(m, t, k)) {                              \
      uint64_t h; int64_t at;                                                                 \
      t = M##_find(m, &k, &h, &at, &x);                                                       \
      if (t < 0) { M##_insert_new(m, k, v, h, at, x); return; }                               \
    }                                                                                         \
    V *w = &m->vals[t]; KN##_drop(k); VN##_drop(*w); *w = v;                                  \
  }                                                                                           \
  /* consumes k */                                                                            \
  static inline void M##_remove(M **p, K k) {                                                 \
    M##_unique(p);                                                                            \
    M *m = *p;                                                                                \
    WTxt x = { 0, 0 };                                                                        \
    uint64_t h; int64_t at, j = M##_find(m, &k, &h, &at, &x);                                 \
    if (j >= 0) {                                                                             \
      if (m->idx) m->idx[at] = W_IDX_GONE;                                                    \
      m->live[j] = 0; m->len--;                                                               \
      KN##_drop(m->keys[j]); VN##_drop(m->vals[j]);                                           \
    }                                                                                         \
    KN##_drop(k);                                                                             \
  }                                                                                           \
  static inline V *M##_get(M *m, K k) {                                                       \
    WTxt x = { 0, 0 };                                                                        \
    uint64_t h; int64_t at, e = M##_find(m, &k, &h, &at, &x);                                 \
    if (e < 0) return NULL;                                                                   \
    if (__atomic_load_n(&m->rc, __ATOMIC_RELAXED) == 1) m->hot = e + 1;                       \
    return &m->vals[e];                                                                       \
  }                                                                                           \
  static inline bool M##_eq_k(void *pa, void *pb, int64_t from) {                             \
    M *a = (M *)pa, *b = (M *)pb;                                                             \
    (void)from;                                                                               \
    for (int64_t i = 0; i < a->n; i++)                                                        \
      if (a->live[i]) {                                                                       \
        /* a key lookup needs a real answer: its own == starts a fresh walk */                \
        int h = w_eq_hold(); V *w = M##_get(b, a->keys[i]); w_eq_resume(h);                   \
        if (!w || !VN##_eq(a->vals[i], *w)) return false;                                     \
      }                                                                                       \
    return true;                                                                              \
  }                                                                                           \
  static inline bool M##_eq(M *a, M *b) { return a->len == b->len && w_eq(M##_eq_k, a, b, 0); }     \
  static inline void M##_show_k(WBuf *b, void *o, int64_t from) {                             \
    M *m = (M *)o;                                                                            \
    (void)from;                                                                               \
    buf_puts(b, "{");                                                                         \
    bool first = true;                                                                        \
    for (int64_t i = 0; i < m->n; i++)                                                        \
      if (m->live[i]) {                                                                       \
        if (!first) buf_puts(b, ", ");                                                        \
        first = false;                                                                        \
        KN##_show(b, m->keys[i], false); buf_puts(b, ": "); VN##_show(b, m->vals[i], false);  \
      }                                                                                       \
    buf_puts(b, "}");                                                                         \
  }                                                                                           \
  static inline void M##_show(WBuf *b, M *m, bool top) { (void)top; w_show(b, M##_show_k, m, 0); }  \
  static inline V *M##_slot(M *m, K k, const char *where) {                                  \
    V *v = M##_get(m, k);                                                                     \
    if (!v) { WBuf kb; buf_init(&kb); KN##_show(&kb, k, false); w_panic_key(&kb, where); }   \
    return v;                                                                                 \
  }                                                                                           \
  static inline V M##_at(M *m, K k, const char *where) { return VN##_dup(*M##_slot(m, k, where)); }

/* ---------- lists and maps by description ----------
   What the debug backend (selfhost/mc.lmn) calls in place of the functions
   above, which only C can instantiate: one function for every element type,
   told its size and how to copy, drop and share a value at an address
   (NULL: its bytes are all there is to it). The objects are the same. */
typedef struct { int64_t size; void (*dup)(void *), (*drop)(void *), (*share)(void *), (*kids)(void *); } WElem;
/* What the values of a type are, for showing, comparing, ordering and
   hashing one at an address, as the functions cgen writes for each type do
   (the w_type_ functions). `of` points to the cases of a struct (one) or an
   enum, `a` to the type of what a list or an array holds; show, eq, cmp and
   hash are the walks of what an object holds, for w_show and the like: they
   call w_type_show_k and the rest with their type. */
typedef struct WType WType;
/* a part: how far into the value, its type, and the text shown before it */
typedef struct { int64_t at; const WType *type; const char *text; } WPart;
/* the text a case's show starts with, its parts, and the text it ends with */
typedef struct { const char *open; int64_t n; const WPart *parts; const char *end; } WCase;
enum { WT_INT, WT_UINT, WT_FLOAT, WT_FLOAT32, WT_BOOL, WT_UNIT, WT_STR, WT_BYTES, /* 0 to 7 */
       WT_POINTER, /* shown by the function `of`, equal when it is the same */
       WT_STRUCT, WT_SECRET, /* 9, 10 */
       WT_BITS,  /* a struct of its integer; a second case has its fields: at is the first bit | how many << 8 */
       WT_ENUM, WT_BOXED, WT_LIST, WT_MAP, WT_ARRAY, /* 12 to 16 */
       WT_NAMES, /* an enum in a bit field: a part for each number (at), and one of a type for the others */
       WT_SIMD   /* 18: as an array, but for how it is shown */ };
struct WType {
  int64_t kind, size;
  int64_t n;            /* an array's items, WT_NAMES' parts */
  int64_t tag;          /* where an enum's tag is */
  const void *of;
  const WType *a, *b;   /* b: a map's values (a: its keys) */
  void (*show)(WBuf *, void *, int64_t);
  bool (*eq)(void *, void *, int64_t);
  int (*cmp)(void *, void *, int64_t);
  uint64_t (*hash)(void *, int64_t, uint64_t);
};
W_TLS_FN void w_type_show(WBuf *b, void *p, const WType *t, bool top);
W_TLS_FN bool w_type_eq(void *p, void *q, const WType *t);
W_TLS_FN int w_type_cmp(void *p, void *q, const WType *t);
W_TLS_FN uint64_t w_type_hash(void *p, const WType *t);
W_TLS_FN void w_type_show_k(WBuf *b, void *o, int64_t i, const WType *t);
W_TLS_FN bool w_type_eq_k(void *p, void *q, int64_t i, const WType *t);
W_TLS_FN int w_type_cmp_k(void *p, void *q, int64_t i, const WType *t);
W_TLS_FN uint64_t w_type_hash_k(void *o, int64_t i, uint64_t h, const WType *t);
/* kind: a key's hash and ==, 0 an Int's (or any 8-byte integer's), 1 a
   Str's, 2 what `key` says */
typedef struct { WElem k, v; int64_t kind; void (*kids)(void *); const WType *key; } WPair;
W_RT void w_each(void *p, int64_t n, size_t size, void (*f)(void *));
W_RT bool w_str_same(WStr *a, WStr *b);
/* What cgen writes in place, for the backends of selfhost/mc.lmn. */
W_RT uint64_t w_shift_left(uint64_t a, uint64_t n, int64_t bits);
W_RT uint64_t w_shift_right(uint64_t a, uint64_t n, int64_t bits);
W_RT void w_keep(void *at);
W_RT void w_hold(int64_t n);
W_RT void w_share_one(int64_t *rc);
W_RT void w_share_deep(int64_t *rc, void (*kids)(void *));
W_RT void w_list_share_kids(void *l, const WElem *e);
W_RT void *w_list_slice(void *l, int64_t from, int64_t to, const WElem *e);
W_RT void *w_list_concat(void *a, void *b, const WElem *e);
W_RT void *w_list_reverse(void *l, const WElem *e);
W_RT bool w_list_contains(void *l, void *x, int64_t kind);  /* kind as WPair's: 0 or 1 */
W_RT bool w_list_has(void *l, void *x, const WType *t);
W_RT void *w_list_sort(void *l, const WElem *e, const WType *t);
W_RT void w_bytes_push(WStr **p, int64_t v, const char *where);
W_RT int64_t w_bytes_at(WStr *s, int64_t i, const char *where);
W_RT void w_bytes_set(WStr **p, int64_t i, int64_t v, const char *where);
W_RT void w_list_truncate(void **p, int64_t n, const char *where, const WElem *e);
/* A map of the pairs in a list, the value part bytes into each. */
W_RT void *w_map_from(void *pairs, const WElem *item, int64_t part, const WPair *t);
/* The maps in a `@const` function's value, whose tables are filled the first
   time it is read: hashes are the program's to work out. */
typedef struct { int64_t ready, n; struct { WMapAny *m; const WPair *t; } maps[]; } WConstMaps;
W_RT void w_const_maps(WConstMaps *c);
W_RT void *w_map_new(const WPair *t);
W_RT void w_map_kids(void *m, const WPair *t);
W_RT void w_map_share_kids(void *m, const WPair *t);
W_RT void w_map_unique(void **p, const WPair *t);
W_RT void *w_map_get(void *m, void *k, const WPair *t);
W_RT void *w_map_slot(void *m, void *k, const char *where, const WPair *t);
W_RT void w_map_put(void **p, void *k, void *v, const WPair *t);
W_RT void w_map_remove(void **p, void *k, const WPair *t);
W_RT void *w_map_list(void *m, const WElem *item, int64_t part, const WPair *t);

typedef struct L_Int L_Int;
typedef struct L_Str L_Str;
LIMEN_LIST_STRUCT(L_Int, int64_t)
LIMEN_LIST_STRUCT(L_Str, WStr *)
LIMEN_LIST_FUNCS(L_Int, int64_t, Int)
LIMEN_LIST_FUNCS(L_Str, WStr *, Str)
W_RT int64_t L_Int_sum(L_Int *l, const char *where);
W_RT WStr *L_Str_join(L_Str *l, WStr *sep);
W_RT int64_t Str_find(WStr *s, WStr *sub, int64_t from);
W_RT int64_t Str_rfind(WStr *s, WStr *sub);
W_RT L_Str *Str_split(WStr *s, WStr *sep);
/* `for x in s.split(sep)` and `for x in s.lines()`, which make no list
   (selfhost/pieces.lmn): where the piece from byte `from` on ends, or -1 when
   there are no more. The next starts at its end + sep's length. */
W_RT int64_t Str_split_end(WStr *s, WStr *sep, int64_t from);
/* where the \n (or the end) of the line from `from` on is, or -1 */
W_RT int64_t Str_line_end(WStr *s, int64_t from);
/* the line from..end, without a trailing \r */
W_RT WStr *Str_line(WStr *s, int64_t from, int64_t end);
W_RT L_Str *Str_lines(WStr *s);
W_RT WStr *Str_trim(WStr *s);
W_RT WStr *Str_map_case(WStr *s, bool upper);
W_RT WStr *Str_replace(WStr *s, WStr *a, WStr *b);
W_RT bool Str_starts(WStr *s, WStr *p);
W_RT bool Str_ends(WStr *s, WStr *p);
W_RT bool Str_parse_int(WStr *s, int64_t *out);
W_RT WStr *Str_slice(WStr *s, int64_t lo, int64_t hi);
W_RT L_Int *Str_bytes(WStr *s);
/* Bytes: a WStr holding binary data; only printing differs from Str. */
#define Bytes_dup Str_dup
#define Bytes_drop Str_drop
#define Bytes_share Str_share
#define Bytes_eq Str_eq
#define Bytes_cmp Str_cmp
#define Bytes_hash Str_hash
W_RT void Bytes_show(WBuf *b, WStr *s, bool top);
W_RT WStr *Bytes_from_list(L_Int *l, const char *where);
W_RT WStr *Bytes_of(int64_t v, int64_t n, const char *where);
/* Bytes that change in place, as lists do: a write first makes the bytes
   the place's own, copying them if anything else holds them (a literal and
   a Str's bytes included), with room for need bytes, doubling as they grow.
   Each takes the place, *p, and replaces it when it copies. */
__attribute__((noreturn)) W_RT void w_panic_byte(int64_t v, const char *where);
__attribute__((noreturn)) W_RT void w_panic_bytes_index(int64_t i, int64_t len, const char *where);
static inline int64_t Bytes_at(WStr *s, int64_t i, const char *where) {
  if (__builtin_expect((uint64_t)i >= (uint64_t)s->len, 0)) w_panic_bytes_index(i, s->len, where);
  return (int64_t)(unsigned char)s->data[i];
}
__attribute__((noreturn)) W_RT void w_panic_bytes_span(int64_t at, int64_t n, int64_t len, const char *where);
__attribute__((noreturn)) W_RT void w_panic_list_span(int64_t at, int64_t n, int64_t len, const char *where);
__attribute__((noreturn)) W_RT void w_panic_simd_lane(int64_t i, int64_t n, int two, const char *where);
__attribute__((noreturn)) W_RT void w_panic_bytes_count(int64_t n, const char *where);
W_NOINLINE W_RT void Bytes_make(WStr **p, int64_t need);
static inline void Bytes_own(WStr **p, int64_t need) {
  WStr *s = *p;
  if (__builtin_expect(!w_rc_unique(&s->rc) || s->cap < need, 0)) Bytes_make(p, need);
}
static inline void Bytes_push(WStr **p, int64_t v, const char *where) {
  if ((uint64_t)v > 255) w_panic_byte(v, where);
  Bytes_own(p, (*p)->len + 1);
  WStr *s = *p;
  s->data[s->len++] = (char)v;
  s->data[s->len] = 0;
}
W_RT void Bytes_push_all(WStr **p, WStr *b, const char *where);
/* x as it prints: what a list of texts that is only joined becomes
   (selfhost/pieces.lmn), as is the next one, s without its last n bytes */
W_RT void Bytes_push_int(WStr **p, int64_t x, const char *where);
W_RT WStr *Str_but_last(WStr *s, int64_t n);
W_RT void Bytes_push_slice(WStr **p, WStr *b, int64_t lo, int64_t hi, const char *where);
static inline void Bytes_set(WStr **p, int64_t i, int64_t v, const char *where) {
  if ((uint64_t)i >= (uint64_t)(*p)->len) w_panic_bytes_index(i, (*p)->len, where);
  if ((uint64_t)v > 255) w_panic_byte(v, where);
  Bytes_own(p, (*p)->len);
  (*p)->data[i] = (char)v;
}
W_RT void Bytes_truncate(WStr **p, int64_t n, const char *where);
W_RT void Bytes_clear(WStr **p, const char *where);
W_RT void Bytes_reserve(WStr **p, int64_t n, const char *where);
/* The bytes a foreign `mut b: Bytes` parameter gets: its own, to write. */
static inline void *Bytes_data_mut(WStr **p) { Bytes_own(p, (*p)->len); return (*p)->data; }
/* Fixed-size integers at an offset: n bytes, big- or little-endian. */
__attribute__((always_inline)) static inline uint64_t w_load(const char *q, int n, bool be) {
  uint8_t a; uint16_t b; uint32_t c; uint64_t d;
  switch (n) {
    case 1: memcpy(&a, q, 1); return a;
    case 2: memcpy(&b, q, 2); return be ? __builtin_bswap16(b) : b;
    case 4: memcpy(&c, q, 4); return be ? __builtin_bswap32(c) : c;
    default: memcpy(&d, q, 8); return be ? __builtin_bswap64(d) : d;
  }
}
__attribute__((always_inline)) static inline void w_store(char *q, uint64_t x, int n, bool be) {
  uint8_t a = (uint8_t)x; uint16_t b = (uint16_t)x; uint32_t c = (uint32_t)x;
  switch (n) {
    case 1: memcpy(q, &a, 1); return;
    case 2: if (be) b = __builtin_bswap16(b); memcpy(q, &b, 2); return;
    case 4: if (be) c = __builtin_bswap32(c); memcpy(q, &c, 4); return;
    default: if (be) x = __builtin_bswap64(x); memcpy(q, &x, 8); return;
  }
}
static inline uint64_t w_bytes_rd(WStr *b, int64_t at, int n, bool be, const char *where) {
  if (at < 0 || at > b->len - n) w_panic_bytes_span(at, n, b->len, where);
  return w_load(b->data + at, n, be);
}
static inline void w_bytes_wr(WStr **p, int64_t at, uint64_t x, int n, bool be, const char *where) {
  if (at < 0 || at > (*p)->len - n) w_panic_bytes_span(at, n, (*p)->len, where);
  Bytes_own(p, (*p)->len);
  w_store((*p)->data + at, x, n, be);
}
/* A Simd's n bytes at an offset, in the machine's order: little-endian
   on every target Limen builds for, so lane i is bytes at + i*size on. */
static inline const unsigned char *w_simd_rd(WStr *b, int64_t at, int64_t n, const char *where) {
  if (at < 0 || at > b->len - n) w_panic_bytes_span(at, n, b->len, where);
  return (const unsigned char *)b->data + at;
}
static inline unsigned char *w_simd_wr(WStr **p, int64_t at, int64_t n, const char *where) {
  if (at < 0 || at > (*p)->len - n) w_panic_bytes_span(at, n, (*p)->len, where);
  Bytes_own(p, (*p)->len);
  return (unsigned char *)(*p)->data + at;
}
#define Bytes_put_simd(p, at, v, where)                                     \
  do {                                                                      \
    __typeof__(v) v_ = (v);                                                 \
    memcpy(w_simd_wr((p), (at), (int64_t)sizeof v_, (where)), &v_, sizeof v_); \
  } while (0)
/* `xs.put_simd(at, v)` on a list made unique: its n items from at are
   v's lanes, all checked before any is written. */
#define W_LIST_PUT_SIMD(l, at, v, n, where)                                 \
  do {                                                                      \
    __typeof__(v) v_ = (v);                                                 \
    int64_t a_ = (at);                                                      \
    if (a_ < 0 || a_ > (l)->len - (n)) w_panic_list_span(a_, (n), (l)->len, (where)); \
    for (int i_ = 0; i_ < (n); i_++) (l)->data[a_ + i_] = v_[i_];           \
  } while (0)
#define W_BYTES_FIXED(name, T, n, be)                                                                                  \
  static inline T Bytes_##name(WStr *b, int64_t at, const char *where) { return (T)w_bytes_rd(b, at, n, be, where); } \
  static inline void Bytes_put_##name(WStr **p, int64_t at, T x, const char *where) { w_bytes_wr(p, at, (uint64_t)x, n, be, where); }
W_BYTES_FIXED(u8, uint8_t, 1, true)
W_BYTES_FIXED(i8, int8_t, 1, true)
W_BYTES_FIXED(u16_be, uint16_t, 2, true)
W_BYTES_FIXED(u16_le, uint16_t, 2, false)
W_BYTES_FIXED(i16_be, int16_t, 2, true)
W_BYTES_FIXED(i16_le, int16_t, 2, false)
W_BYTES_FIXED(u32_be, uint32_t, 4, true)
W_BYTES_FIXED(u32_le, uint32_t, 4, false)
W_BYTES_FIXED(i32_be, int32_t, 4, true)
W_BYTES_FIXED(i32_le, int32_t, 4, false)
W_BYTES_FIXED(u64_be, uint64_t, 8, true)
W_BYTES_FIXED(u64_le, uint64_t, 8, false)
W_BYTES_FIXED(i64_be, int64_t, 8, true)
W_BYTES_FIXED(i64_le, int64_t, 8, false)
W_RT L_Str *Str_chars(WStr *s);
W_RT L_Int *L_Int_range(int64_t lo, int64_t hi);
W_RT WStr *Int_to_char(int64_t n);
W_RT WStr *Float_to_fixed(double x, int64_t d);
W_RT bool Str_parse_float(WStr *s, double *out);

/* ---------- closures ---------- */

typedef struct WClo WClo;
struct WClo { int64_t rc; void *fn; void (*drop)(WClo *); void (*share)(WClo *); };
static inline WClo *Clo_dup(WClo *c) { w_rc_inc(&c->rc); return c; }
W_RT void Clo_drop(WClo *c);
W_RT void Clo_share(WClo *c);
static inline bool Clo_eq(WClo *a, WClo *b) { return a == b; }
W_RT void Clo_show(WBuf *b, WClo *c, bool top);

/* `dyn I`: a boxed value with a vtable generated per (type, interface):
   drop, share and show for the value, then one entry per method. */
typedef struct WDyn WDyn;
typedef struct { void (*drop)(WDyn *); void (*share)(WDyn *); void (*show)(WBuf *, WDyn *, bool); } WVtHead;
typedef struct { WVtHead h; void *m[]; } WVt;
struct WDyn { int64_t rc; const WVt *vt; };
static inline WDyn *Dyn_dup(WDyn *d) { w_rc_inc(&d->rc); return d; }
W_RT void Dyn_drop(WDyn *d);
W_RT void Dyn_share(WDyn *d);
static inline bool Dyn_eq(WDyn *a, WDyn *b) { return a == b; }
W_RT void Dyn_show(WBuf *b, WDyn *d, bool top);
W_RT void w_dyn_kids(void *o);
/* A `dyn` value of the value at v, taken over, and the box at *d made the
   place's own before a `mut self` method changes the value in it. */
W_RT WDyn *w_dyn_make(void *v, const WElem *e, const WVt *vt);
W_RT void w_dyn_own(WDyn **d, const WElem *e);

/* ---------- capabilities ---------- */

enum { CAP_ROOT, CAP_NET, CAP_FS, CAP_STDOUT, CAP_CLOCK, CAP_LISTEN, CAP_LISTENER, CAP_CONN, CAP_RAND, CAP_STDIN, CAP_ENV, CAP_EXEC, CAP_FOREIGN, CAP_STDERR, CAP_REVOKER, CAP_SIGNALS, CAP_UDP_CONN, CAP_UDP_LISTENER, CAP_UDP_PEER, CAP_UI, CAP_FAULTS, CAP_PROCESS };
typedef struct WCap WCap;
/* A revocation switch (`x.revocable()`): once `off`, every capability made
   from it, narrowed from those or obtained through them, is withdrawn.
   `parent` is the switch of the capability it was made from, if any. */
typedef struct WRevoke { int64_t rc; int off; struct WRevoke *parent; } WRevoke;
struct WCap {
  int64_t rc; int kind;
  char **hosts; int nhosts;   /* Net: allowlist entries */
  char *at;                   /* Net: the one address its connections go to, whatever the name resolves to (w_net_at), or NULL */
  char *root; bool ro;        /* Fs: realpath of root, NULL = not granted */
  bool named;                 /* Fs: `fs=args`, the files the command line names (w_named), with no root */
  int fd; int port;           /* Listener, Conn, UdpConn, UdpListener: the socket */
  int64_t inflight; int closing; /* operations in progress; close requested */
  int poked;  /* a UDP read's wait is to end early (w_quic, op 6) */
  int drained;                   /* a Conn: the last read emptied the socket (w_conn_drained); a Listener: accept no longer waits (w_listen_last) */
  int reading, writing;          /* a task is in a read (or accept) / a write that has had to wait */
  void *tls;                     /* Listener: its SSL_CTX; Conn: its VTls (NULL for plain TCP); UdpConn, UdpListener: its VQuic, VQuicServer once QUIC runs over it */
  void *client;                  /* Net, and a Conn or UdpConn opened through it: the VTlsClient its TLS clients use (`trusting`, `presenting`, `offering`), NULL for the default */
  char *alpn; int nalpn;         /* Listen: the protocols its TLS listeners agree on (`offering`), in ALPN's wire form, or NULL */
  WRevoke *rv;                   /* the switch that can withdraw it (Revoker: its own), or NULL */
  void *to;                      /* UdpPeer: its WUdpTo */
  void *train;                   /* UdpConn, UdpListener: its WUdpTrain once QUIC runs over it, or NULL */
  struct WKept *kept;            /* Fs: the files it keeps in memory (`cached`), or NULL */
  int pipe;                      /* a Conn that is one end of a pipe to a program (w_child) */
  struct WChild *child;          /* Process: the program that runs */
  WCap *rnext, *rprev;           /* a socket with a switch: in w_revocable_socks, closed at revoke */
};
W_RT WCap *cap_new(int kind);
W_RT void w_sock_release_fd(int fd);
W_RT void w_udp_train_free(void *p);
W_RT void w_tls_release(WCap *c);
static inline WCap *Cap_dup(WCap *c) { w_rc_inc(&c->rc); return c; }
static inline void Cap_share(WCap *c) { w_rc_share(&c->rc); }
W_RT void w_rv_release(WCap *c);
W_RT void Cap_release(WCap *c);
W_RT void Cap_drop(WCap *c);
static inline bool Cap_eq(WCap *a, WCap *b) { return a == b; }
W_RT void Cap_show(WBuf *b, WCap *c, bool top);

/* ---------- revocation ----------
   `x.revocable()` gives a copy of x tied to a new switch (whose parent is
   x's, so revoking x's withdraws it too) and a Revoker holding the switch.
   Narrowing keeps the switch, and so do the sockets obtained
   through it; those sit in w_revocable_socks, and revoking closes the ones
   under it as close() does, waking the tasks that wait on them. */
extern pthread_mutex_t w_rv_lock;
extern WCap *w_revocable_socks;
W_RT bool w_rv_off(WRevoke *r);
W_RT bool w_revoked(WCap *c);
W_RT bool w_rv_under(WRevoke *r, WRevoke *top);
W_RT void w_rv_drop(WRevoke *r);
W_RT void Cap_sock_close(WCap *c);
W_RT void w_rv_release(WCap *c);
W_RT void w_rv_inherit(WCap *to, WCap *from);
W_RT WCap *Cap_copy_kind(WCap *x);
W_RT WCap *Cap_revocable(WCap *x, WCap **revoker);
W_RT bool Cap_is_revoked(WCap *k);
W_RT void Cap_revoke(WCap *k);

extern char **g_hosts;
extern int g_nhosts;
extern char *g_fs_root;
extern bool g_fs_ro;
extern char **g_listen;
extern int g_nlisten;
extern char **g_env;
extern int g_nenv;
extern char **g_exec;
extern int g_nexec;
extern char **g_foreign;
extern int g_nforeign;
extern bool g_no_sandbox;
extern char **g_args;
extern int g_nargs;
extern uint64_t g_rand_state;
extern bool g_rand_seeded;
W_RT char *w_exec_entry(const char *g);
W_RT void w_usage(const char *m);
W_RT void w_init(int argc, char **argv);
W_RT WCap *w_root(void);
W_RT WCap *Cap_root_field(WCap *root, const char *f);
W_RT void w_from_outside(void);
W_RT int w_alone_arg(int argc, char **argv);
W_RT void w_alone_say(void);
extern bool w_mem_net;   /* a test's `virtual Net`: connections are in memory */

/* Rand. Without --seed every number comes from the operating system's
   cryptographically secure generator (arc4random_buf on macOS, getrandom on
   Linux, /dev/urandom where that is missing), drawn into a buffer per
   thread so a number costs a copy, not a system call; `int` rejects the
   draws that would make some values likelier than others. With --seed they
   come from splitmix64, the interpreter's sequence too: its state only ever
   advances by a constant, so an atomic add keeps it correct across
   threads. */
#if defined(__linux__)
#include <sys/random.h>
#endif
W_RT uint64_t w_rand_next(void);
W_RT void w_os_random(unsigned char *p, int64_t n, const char *where);
#ifdef LIMEN_BOARD
#define W_RAND_BUF 64
#else
#define W_RAND_BUF 4096
#endif
extern __thread unsigned char w_rand_buf[W_RAND_BUF];
extern __thread int w_rand_left;
W_TLS_FN uint64_t w_rand_u64(const char *where);
W_RT int64_t Cap_rand_int(int64_t lo, int64_t hi, const char *where);
W_RT double Cap_rand_float(void);
W_RT WStr *Cap_rand_bytes(int64_t n, const char *where);
/* a test's `Faults`: what goes wrong on its virtual Fs, Net and Listen */
W_RT void Cap_faults_disk_space(int64_t bytes, const char *where);
W_RT void Cap_faults_fs(WStr *op, WStr *path, WStr *message, const char *where);
W_RT void Cap_faults_fs_at(int64_t n, WStr *message, const char *where);
W_RT int64_t Cap_faults_fs_count(void);
W_RT void Cap_faults_refuse(WStr *addr, const char *where);
W_RT void Cap_faults_reset(WStr *addr, const char *where);
W_RT void Cap_faults_silent(WStr *addr, const char *where);
W_RT void Cap_faults_delay(WStr *addr, int64_t ms, const char *where);
W_RT void Cap_faults_pieces(int64_t n, const char *where);
W_RT void Cap_faults_clear(void);
W_RT L_Str *Cap_args(void);
W_RT WStr *Cap_env_get(WCap *env, WStr *name, bool *ok);

/* I/O results: kind 0 = ok, 1 = denied, 2 = failed. */
typedef struct { int kind; WStr *val; WStr *msg; void *ptr; } WIo;
W_RT WIo io_ok(WStr *v);
W_RT WIo io_ok_ptr(void *p);
W_RT WIo io_err(int kind, const char *m);
W_RT void lower_ascii(char *s);
W_RT bool parse_entry(const char *entry, char *host, size_t hn, int *port, bool *udp);
W_RT bool w_entry_error(const char *e, bool listen, char *m, size_t mn);
W_RT bool net_permits(WCap *n, const char *host, int port);
W_RT bool net_permits_udp(WCap *n, const char *host, int port);
W_RT WCap *Cap_net_only(WCap *n, WStr *req_s);
W_RT int parse_url(const char *u, char *host, size_t hn, int *port, int *is_https, const char **path, char *err, size_t en);
W_RT WStr *read_fd(int fd);

/* Fs: every operation walks its path with the functions in
   limen_sandbox.h (w_fs_at and the ones after it), which the interpreter
   uses too, from the granted directory (w_fs_top) down to the capability's
   root and on to the file, through directory descriptors. */
#define W_FS_NOT_GRANTED "fs: not granted (run with --grant fs=DIR)"
W_RT const char *w_fs_top(const char *root);
W_RT WCap *Cap_root_folder(WCap *root, WStr *name);
W_RT WCap *Cap_fs_under(WCap *fs, WStr *rel);
W_RT WCap *Cap_fs_read_only(WCap *fs);
W_RT WCap *Cap_fs_cached(WCap *fs, int64_t max);
W_RT void w_kept_drop(struct WKept *k);
W_RT bool Cap_fs_is_read_only(WCap *fs);
W_RT WIo Cap_fs_read(WCap *fs, WStr *rel);
W_RT WIo w_fs_put(WCap *fs, WStr *rel, WStr *data, int mode);
W_RT WIo Cap_fs_write(WCap *fs, WStr *rel, WStr *data);
W_RT WIo Cap_fs_append(WCap *fs, WStr *rel, WStr *data);
W_RT WIo Cap_fs_full_path(WCap *fs, WStr *rel);
W_RT bool Cap_fs_exists(WCap *fs, WStr *rel);
W_RT int w_cmp_cstr(const void *a, const void *b);
W_RT WIo Cap_fs_list(WCap *fs, WStr *rel);
W_RT WStr *w_fs_dir(WCap *fs, WStr *rel);  /* for std path.walk */
W_RT WStr *w_fs_items(WCap *fs, WStr *rel, WStr *only);  /* for std path.items */
W_RT WStr *w_fs_make(WCap *fs, WStr *rel, WStr *data, int64_t link);  /* for std path.write_new and make_link */
W_RT bool Cap_fs_is_dir(WCap *fs, WStr *rel);
W_RT WIo Cap_fs_remove(WCap *fs, WStr *rel);
W_RT WIo Cap_fs_make_dir(WCap *fs, WStr *rel);
W_RT WIo Cap_fs_rename(WCap *fs, WStr *from, WStr *to);
W_RT WIo Cap_fs_copy(WCap *fs, WStr *from, WStr *to);
W_RT WIo Cap_fs_touch(WCap *fs, WStr *rel);
W_RT WIo Cap_fs_set_executable(WCap *fs, WStr *rel, bool on);
W_RT WIo Cap_fs_read_link(WCap *fs, WStr *rel);
/* Fs.info: size, modification time in milliseconds and kind, following
   links. */
typedef struct { int64_t size; int64_t mtime_ms; bool is_file; bool is_dir; } WFileInfo;
W_RT WIo Cap_fs_info(WCap *fs, WStr *rel);
/* Virtual time, for a test that takes `clock: virtual Clock`: the clock
   starts at 2026-01-01T00:00:00Z and moves only when every task is blocked
   (see w_tm_advance). w_vnow_ns is how far it has moved. */
#define W_VIRTUAL_START_MS ((int64_t)1767225600000)
extern int w_virtual;
extern int64_t w_vnow_ns;
W_RT void w_virtual_start(void);
W_RT int64_t Cap_now_ms(void);
/* Clock.now_ns(): nanoseconds since the Unix epoch, as finely as the system
   gives them (the same moment as now_ms, a million times finer) */
W_RT int64_t Cap_now_ns(void);
/* the system's time zone database: Clock.zone_name() and Clock.zone_data(name) */
W_RT WStr *Cap_zone_name(void);
W_RT WIo Cap_zone_data(WStr *name);

/* ---------- fibers and the work-stealing scheduler ----------
   Every Limen task, and main itself, runs as a fiber: a small mmap'd stack
   plus saved registers. Worker threads (one per core, LIMEN_THREADS to
   override) each keep a local run queue; an idle worker steals from the
   others. A fiber that must wait (for a group, a channel or a socket)
   parks: it switches back to its worker's scheduler, which then runs the
   park's "after" action (unlock a mutex, register a socket). Doing that
   after the switch means a waker can never resume a fiber that is still
   running. */

/* GCC before 14 has no __has_feature; it says so with __SANITIZE_*__. Without
   this, a gcc build never told the sanitizers about fiber switches: TSan's
   shadow stack underflowed and it faulted in its own code, then deadlocked
   in our fault handler's sigaction (the CI hang on arm64 Linux). */
#if defined(__SANITIZE_ADDRESS__)
#define W_ASAN 1
#elif defined(__has_feature)
#if __has_feature(address_sanitizer)
#define W_ASAN 1
#endif
#endif
#if defined(__SANITIZE_THREAD__)
#define W_TSAN 1
#elif defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define W_TSAN 1
#endif
#endif
#ifdef W_ASAN
#include <sanitizer/common_interface_defs.h>
#include <sanitizer/asan_interface.h>
#endif
#ifdef W_TSAN
#include <sanitizer/tsan_interface.h>
#endif
#ifndef LIMEN_ONE
#include <sys/mman.h>
#endif
#include <sched.h>

/* limen_inspect.h: in programs that use it (native.for_libs), not with one
   thread, nor without an operating system */
#if defined(LIMEN_INSPECT) && !defined(LIMEN_ONE) && !defined(LIMEN_VM)
#define W_INSPECT
#endif
typedef struct WFiber WFiber;
typedef struct WOut WOut;
/* A group body under its deadline (`group g until ...`): the deadline stops
   the body at its next wait, as it does the group's tasks. stop points at
   the group's cancelled flag. */
typedef struct WScope { struct WScope *prev; int *stop; struct WGroup *g; } WScope;
typedef struct WStackSlab WStackSlab;
struct WFiber {
  WFiber *next;                         /* these two first, as in WTask: a queue holds both */
  WFiber *(*start)(WFiber *);           /* NULL: it is a fiber, not a task that has none yet */
  void *sp;
  char *map; size_t map_size;          /* mmap'd stack: NULL for a worker's own context, and until the fiber first runs */
  void (*entry)(void *); void *arg;
  int park_state;                       /* W_RUNNING, W_PARKING, W_PARKED or W_NOTIFIED */
  bool stays;                           /* stepped aside where it may not change threads (w_step_aside) */
  WCatch *catch_top;                    /* innermost panic boundary */
  struct WArena *arena;                 /* the arena it has open, innermost (limen_rt.c) */
  int cancelled;                        /* its group cancelled it: stop at the next wait */
  int wlock;                            /* guards wait */
  struct WSel *wait;                    /* the token of the wait it is parked in, if cancellable */
  WScope *scopes;                       /* deadline scopes it is in, innermost first (under wlock) */
  const char *in_cb;                    /* in a callback from C: where the callback is declared */
  int stops;                            /* a `stop` is unwinding it: groups it leaves are cancelled */
  int unwinding;                        /* its cancellation is unwinding it: checkpoints let defers finish */
  int hold;                             /* so are they while this is over 0 (limen_hold): what must not stop halfway */
  int32_t prof;                         /* `--profile`: the function it was in when it switched out */
  int in_update;                        /* running the function of a Shared's update: it must not wait */
  const char *upd_where;                /* where that update was called */
  WOut *out;                            /* where its output goes (NULL: stdout); see Cap_print */
  size_t want;                          /* the stack size it asked for: the stack is mapped when it first runs */
  int poolable;                         /* its stack is the default size: it can go back to a worker's pool */
  int bare;                             /* its stack's guard is protected only while it runs (WStackSlab) */
  struct WStackSlab *slab;                   /* where its stack is from, if from one */
  struct WCap *cb_foreign;              /* in a foreign call: its Foreign, for callbacks that take one */
#ifdef W_INSPECT
  int why;                              /* what it waits for, or did last: W_FOR_* */
  bool listed;                          /* it is on a list of w_insp_lists, between these */
  uint32_t waits;                       /* once it is, how often it waited (atomic) */
  int64_t since;                        /* and when it last began to wait, or went on (atomic) */
  WFiber *lprev, *lnext;
#endif
#ifndef LIMEN_ONE
  void *ord;                            /* what limen_orders.h knows of it, in a test run in every order */
#endif
#ifdef LIMEN_WASM
  WCl *cl;                              /* its innermost WCl while it is switched out */
  struct { char *cur, *end; } saved;    /* what a switched-out fiber keeps of its wasm frames (w_one_resume) */
  char *save; size_t save_cap;
#endif
#ifdef LIMEN_ONE
  void *upd; WCatch *upd_catch;         /* the Shared whose update runs, and the boundary around it (w_wasm_abandon) */
#endif
#ifdef W_ASAN
  const void *asan_bottom; size_t asan_size;
#endif
#ifdef W_TSAN
  void *tsan;
#endif
};
enum { W_RUNNING = 0, W_PARKING = 1, W_PARKED = 2, W_NOTIFIED = 3 };

void w_ctx_switch(void **save, void *to);
void w_ctx_tramp(void);
void w_fiber_main(WFiber *f);

#if defined(__aarch64__) || defined(__arm64__)
#ifdef __APPLE__
#define W_ASM_SYM(s) "_" #s
#else
#define W_ASM_SYM(s) #s
#endif
#define W_FRAME_WORDS 20
W_RT void w_frame_init(void **frame, WFiber *f);
#elif defined(__x86_64__)
#ifdef __APPLE__
#define W_ASM_SYM(s) "_" #s
#else
#define W_ASM_SYM(s) #s
#endif
/* six saved registers and the return address. Odd on purpose: after
   w_ctx_switch's ret into w_ctx_tramp, %rsp must be 16-byte aligned, as
   before any call, so w_fiber_main starts with the stack the ABI promises
   (with 8 it was 8 bytes off, and aligned SSE stores on the stack faulted) */
#define W_FRAME_WORDS 7
W_RT void w_frame_init(void **frame, WFiber *f);
#elif defined(LIMEN_BOARD)
/* see "the builds with one thread" in limen_rt.c */
#elif defined(LIMEN_WASM)
/* WebAssembly cannot switch stacks: a waiting fiber's frames are unwound and
   rebuilt (see "the builds with one thread" in limen_rt.c) */
#else
#error "Limen fibers need arm64 or x86_64"
#endif

struct WTimers;
typedef struct WTimer {
  int64_t at;                           /* monotonic deadline, ns */
  int64_t seq;                          /* orders timers due at the same time: the one set first */
  int64_t pos;                          /* index in the heap, -1 when not in it */
  struct WTimers *in;                   /* whose heap it was put in */
  WFiber *f; struct WSel *sel; int idx; /* claim sel (fired = idx), then wake f */
  bool quiet;                           /* not what keeps a program alive (w_tm_pending): the wait it limits is */
  void (*fire)(void *); void *arg;      /* or call fire(arg) */
  uint64_t ord;                         /* its name in every order (limen_orders.h) */
} WTimer;
/* A heap of timers, the earliest first. Each worker has one, for what its
   tasks set, and rings them itself; the monitor does it for a worker that
   is busy with one long task. */
typedef struct WTimers {
  pthread_mutex_t mu;
  WTimer **heap;
  int64_t n, cap, seq;
  int64_t loud;                         /* those not `quiet` (atomic) */
  int64_t next;                         /* when the earliest is due, W_NEVER if none (atomic) */
} WTimers;
#define W_NEVER INT64_MAX

#define W_RQ 256
#define W_GLOBAL_EVERY 61
#define W_NEXT_STREAK 64
typedef struct WWorker {
  int id;
  WFiber sched;                         /* this thread's own context */
  WFiber *current;
  void (*after)(void *); void *after_arg;
  /* local run queue, without locks (as Go's): a ring the owner appends to
     at tail; the owner and thieves take from head with a compare-and-swap.
     When it is full, half of it moves to the global queue. */
  uint32_t rq_head, rq_tail;
  WFiber *rq[W_RQ];
  WFiber *runnext;                      /* the fiber this worker readied last, run before the ring (atomic) */
  int next_streak;                      /* fibers run from runnext in a row (owner only) */
  WFiber *yielded;                      /* fibers that stepped aside (w_yield), linked by next, under yielded_lock (read
                                           without it to see there is work); one that `stays` is resumed by this
                                           worker, since a task changes threads only where it waits */
  WFiber *yielded_last;                 /* the last of them, while there is one */
  int yielded_lock;
  uint32_t tick;                        /* rounds of w_find_work (owner only): every W_GLOBAL_EVERY, one that is not from the ring */
  char *pool; int npool;                /* default-size stacks of finished fibers, kept for reuse (owner only) */
  int64_t spin_ns;                      /* how long it is worth looking for work before sleeping (owner only) */
  uint32_t slept;                       /* times it went to sleep (owner only) */
  int64_t looked_at, task_ns;           /* when it last asked its poller, and what a fiber has taken since, on average (owner only) */
  uint32_t looked_ran;                  /* `ran` at that time (owner only) */
  /* what other threads look at, away from the rest */
  _Alignas(64) int state;               /* W_AWAKE, W_ASLEEP or W_TOLD */
  uint32_t ran;                         /* fibers run: the monitor sees by it that one takes long */
  int poll_fd, kick_fd;                 /* its poller, and the eventfd in it that gets it out of there */
  WTimers tm;                           /* the timers set by the tasks it ran */
  _Alignas(64) int64_t fds;             /* sockets its poller watches */
  int64_t fd_waits;                     /* tasks that wait on one of them, see w_io_waiting */
} WWorker;
enum { W_AWAKE, W_ASLEEP, W_TOLD };

#define W_MAX_WORKERS 256
extern WWorker *w_workers[W_MAX_WORKERS];
extern int w_nworkers;
extern __thread WWorker *w_self_tls;
extern pthread_mutex_t w_global_mu;  /* global queue, for wakeups from non-workers */
extern WFiber *w_global_head, *w_global_tail;
W_RT int w_any_work(void);  /* some queue holds a runnable fiber */
extern int64_t w_nidle;
extern int64_t w_nspinning;  /* workers looking for work before they sleep */
extern int64_t w_io_waiters;  /* fibers parked on sockets */
W_RT int w_tm_pending(void);  /* some timer (a sleep, a timeout, a deadline) will ring */
extern int w_main_done;
W_RT int w_tm_advance(void);
extern size_t w_stack_size;  /* reserved lazily, so 10k tasks are cheap */
#define W_GUARD_BYTES (64 * 1024)                                 /* larger than any runtime stack frame */
W_TLS_FN void w_count_fiber(int n);
W_RT int64_t w_fibers_alive(void);  /* created and not yet freed */
__attribute__((noinline)) W_RT WWorker *w_self(void);
W_RT void w_switch(WFiber *from, WFiber *to, int from_exiting);
W_RT WFiber *w_fiber_new(void (*entry)(void *), void *arg, size_t size);
W_RT void w_fiber_free(void *p);
W_RT void w_fiber_stack(WFiber *f);
W_RT void w_wake_one(void);
W_RT void w_ready(WFiber *f);
#ifdef LIMEN_ONE
extern int64_t w_one_queued;  /* fibers ready to run */
static inline uint32_t w_rq_len(WWorker *w) { (void)w; return (uint32_t)w_one_queued; }
#endif
#ifdef LIMEN_WASM
W_RT void w_wasm_abandon(WCatch *c);
#endif
W_RT WFiber *w_take(WWorker *w);
W_RT WFiber *w_steal(WWorker *me, WWorker *v, int steal_next);
W_RT void w_global_push(WFiber *first, WFiber *last, int64_t n);
W_RT WFiber *w_global_pop(void);
W_RT WFiber *w_find_work(WWorker *w, int steal_next);
W_RT WFiber *w_spin(WWorker *w, int is_main, int counted, int *looked);
W_RT void w_sched_loop(WWorker *w, int is_main);
W_RT void w_yield(void);
#define W_SPAWN_YIELD 256

/* ---- stack overflow ----
   Every fiber's stack has a guard region at its low end (w_fiber_new), so
   running past the stack faults there. A handler for SIGSEGV and SIGBUS, on
   an alternate signal stack of each worker thread (the fiber's own stack
   is the one that ran out), recognises a fault in the current fiber's guard
   region and ends the program as an unhandled panic does: `panic: stack
   overflow` on stderr and exit status 1. A stack overflow cannot be caught.
   Any other fault goes to the handler that was there before (the default,
   or a sanitizer's). */
extern WFiber *w_main_fiber;
/* A program with windows (the std `ui` module) links the platform's
   backend (limen_ui_gtk.c, limen_ui_mac.m), which puts its hooks here
   before main. Under `ui=files`, `files` starts the program once more to
   show file dialogs from outside the sandbox (limen_ui_files.h), and on
   Linux `connect` does to reach screen readers (limen_ui_reader.h) and to
   follow the desktop's style (limen_ui_style.h): each
   helper is named W_UI_HELP and what it is for, and there `help` does the
   work and does not return. `picked` is for a folder the user picked while the
   program runs: it widens the sandbox by it, with what the helper gave for
   that, and gives NULL or what went wrong. Linux's sandbox does not widen:
   there the helper does what is done to that folder's files, asked through
   the descriptor `far`, which it has as its 5; `allow` has it do so for a
   folder (limen_sandbox.h, the folders of others). Under `ui=recent` the
   helper also remembers the folders that were picked. Under `ui=window`, `connect` runs before the
   sandbox is entered, `loop` on the process's first thread, which macOS
   keeps for windows, while Limen's tasks run on others; `loop` returns after
   `done`. */
typedef struct { void (*help)(const char *name, void (*allow)(const char *dir)); void (*files)(const char *(*picked)(const char *token, const char *dir), int far, bool recent); void (*connect)(int sandboxed); void (*loop)(void); void (*done)(void); char **(*args)(int *argc, char **argv); } WUiHooks;
extern const WUiHooks *w_ui_hooks;
#define W_UI_HELP "limen-ui-"
W_RT bool Cap_ui_allows(WCap *c, WStr *what);
W_RT WCap *Cap_ui_folder(WCap *c, WStr *path);
#ifndef LIMEN_ONE
extern struct sigaction w_old_segv, w_old_bus;
W_RT void w_stack_fault(int sig, siginfo_t *si, void *uc);
#endif
W_RT void w_sig_puts(const char *m);
W_RT void w_sig_putu(uint64_t v);
#define W_ALTSTACK_BYTES (64 * 1024)
W_RT void w_altstack(void);
W_RT void w_stack_fault_install(void);
W_RT WWorker *w_worker_new(void);
W_RT void *w_worker_thread(void *arg);

extern pthread_once_t w_pool_once;
W_RT void w_pool_start(void);

/* Park the current fiber; [after] runs on the scheduler once it is off its stack. */
#define W_CB_WAIT "a callback from C cannot wait (for a task, a channel, a timer or input)"
W_RT void w_park(void (*after)(void *), void *arg);
W_RT WFiber *w_current(void);
__attribute__((noinline)) W_RT WCatch **w_catch_slot(void);
W_RT void w_mark_unwinding(void);
W_RT void w_prepare_park(void);
W_RT void w_park_commit(void *p);
/* What a task waits for, as std's inspect names them (src/std/inspect.lmn);
   W_FOR_CPU is none of these: it runs. */
enum { W_FOR_ANY, W_FOR_CPU, W_FOR_TIME, W_FOR_RECV, W_FOR_SEND, W_FOR_SELECT, W_FOR_GROUP, W_FOR_READ, W_FOR_WRITE, W_FOR_CALL, W_FOR_LOCK };
W_RT void w_park_now(int why);
/* std's inspect (limen_inspect.h) */
W_RT void w_inspect_start(void);
W_RT int64_t w_inspect_cpu(void);
W_RT WStr *w_inspect_cpu_end(void);
W_RT WStr *w_inspect_memory(void);
W_RT WStr *w_inspect_tasks(int64_t least);
W_RT WStr *w_inspect_names(WStr *places);
W_RT void w_wake(WFiber *f);
void w_fiber_main(WFiber *f);
W_RT void w_run(void (*entry)(void *), void *arg);
W_RT void w_main_finished(void);
W_RT W_Unit w_main_error(WStr *text);

/* ---------- timers ----------
   Sleeps, `select` timeouts and group deadlines. A timer thread keeps a
   min-heap of deadlines on the monotonic clock and sleeps until the
   earliest; a sleeping task parks its fiber, so no worker thread waits.

   A timer either wakes a fiber or calls a function. Waking goes through a
   WSel token that every waker of that wait must claim first (done 0 -> 1),
   so a fiber is woken once even when a timer races a channel. A function
   runs on the timer thread with the timer lock held; removing the timer
   under that lock is therefore enough to know it will not run. */

typedef struct WSel { int done; int fired; uint64_t ord; } WSel;   /* ord: whose wait it is, for limen_orders.h (0: nobody's) */
#define W_CANCEL (-2)                   /* fired: the task was cancelled */

/* ---- cancellation ----
   A group cancels its tasks at its deadline. A cancelled task stops at its
   next wait: one it is parked in is woken at once, a later one does not
   park; either way the task unwinds as for a panic, freeing what it owns.
   Every cancellable wait publishes its token in the fiber (under wlock),
   so the canceller can claim it like any other waker. Waits that clean up
   after a cancellation (joining a group being unwound) are not cancellable. */
static inline void w_flock(WFiber *f) { while (__atomic_exchange_n(&f->wlock, 1, __ATOMIC_ACQUIRE)) sched_yield(); }
static inline void w_funlock(WFiber *f) { __atomic_store_n(&f->wlock, 0, __ATOMIC_RELEASE); }
W_RT int w_scopes_stopped(WScope *sc);
W_RT int w_fiber_stopped(WFiber *f);
W_RT int w_is_cancelled(void);
W_RT int w_wait_begin(WSel *tok);
W_RT void w_update_waits(void);
W_RT void w_wait_end(void);
W_RT void w_interrupt_fiber(WFiber *f, int task);
W_RT void w_cancel_fiber(WFiber *f);

/* ---- checkpoints ----
   A cancelled task also stops where it does not wait: generated code checks
   at the top of every loop iteration and on entry to every function. The
   check is one relaxed load of w_stopping, the number of groups that are
   cancelling (their deadline passed, or the code running them is being
   abandoned) and have not been joined yet; only while it is not zero does a
   check look at the current fiber. So code outside any cancelled group, the
   main task's included, pays a load and a branch the CPU predicts. A
   callback from C never stops at a checkpoint (nothing unwinds through C's
   frames); it stops at the first checkpoint after the foreign call. Once a
   cancellation is unwinding the fiber, checkpoints let the deferred code it
   runs finish (a wait in it still stops it); a group body's own deadline,
   once landed, makes them look again (w_scope_land). */
#ifdef W_ASM_SYM
/* Alone on its cache line: every loop reads it, and a neighbour that is
   written now and then would have all threads fetch the line again. The
   backends of Limen's own read it by its name. */
extern int64_t w_stopping_line[8] __asm__(W_ASM_SYM(w_stopping));
#define w_stopping (w_stopping_line[0])
#else
extern int64_t w_stopping;
#endif
__attribute__((noinline, cold)) W_RT void w_checkpoint(void);
#ifndef LIMEN_ONE
#define W_CHECK() do { if (__builtin_expect(__atomic_load_n(&w_stopping, __ATOMIC_RELAXED) != 0, 0)) w_checkpoint(); } while (0)
/* a check in a loop of the runtime's, after about n steps of a loop */
#define W_CHECK_FAR(n) W_CHECK()
#else
/* With one thread, a task that computes for long would hold up the
   deadlines, so now and then the check rings the timers that are due. In
   WebAssembly, which has no guard pages, it also looks at how much of the
   task's stack is left. */
#ifdef LIMEN_WASM
__asm__(".globaltype __stack_pointer, i32\n");
static inline char *w_wasm_sp(void) { char *p; __asm__ volatile("global.get __stack_pointer\nlocal.set %0" : "=r"(p)); return p; }
extern char *w_wasm_sp_min;
__attribute__((noreturn, noinline, cold)) W_RT void w_wasm_stack_over(void);
#define W_CHECK_SP() do { if (__builtin_expect(w_wasm_sp() < w_wasm_sp_min, 0)) w_wasm_stack_over(); } while (0)
#else
#define W_CHECK_SP() do { } while (0)   /* the processor does (limen_board.c) */
#endif
#ifndef LIMEN_NO_TASKS
extern int32_t w_one_ticks;
__attribute__((noinline, cold)) W_RT void w_one_tick(void);
#define W_CHECK() do { \
    if (__builtin_expect(--w_one_ticks < 0, 0)) w_one_tick(); \
    if (__builtin_expect(w_stopping != 0, 0)) w_checkpoint(); \
    W_CHECK_SP(); \
  } while (0)
#define W_CHECK_FAR(n) do { int64_t far_ = (n); w_one_ticks -= far_ < w_one_ticks ? (int32_t)far_ : w_one_ticks; W_CHECK(); } while (0)
#else   /* no groups to cancel and only main's stack, whose end stops the program by itself */
#define W_CHECK() do { } while (0)
#define W_CHECK_FAR(n) do { } while (0)
#endif
#endif
static inline void w_ints_drop(void *p) { L_Int_drop(*(L_Int **)p); }
/* an Int is its own lead */
static inline L_Int *L_Int_sort(L_Int *l) {
  int64_t n = l->len;
  L_Int *c = L_Int_new(n);
  if (n <= W_SORT_SMALL) {
    for (int64_t i = 0; i < n; i++) {
      int64_t x = l->data[i], j = i;
      for (; j > 0 && x < c->data[j - 1]; j--) c->data[j] = c->data[j - 1];
      c->data[j] = x;
    }
    c->len = n;
    return c;
  }
  uint8_t b_o = 1, c_o = 1;
  W_CL(c, w_ints_drop);
  int64_t *b = (int64_t *)w_raw(w_bytes(n, sizeof *b)); W_CL(b, w_raw_drop);
  memcpy(c->data, l->data, (size_t)n * sizeof *b);
  w_sort_ints(c->data, b, n);
  c->len = n;
  c_o = 0;
  return c;
}
LIMEN_LIST_SORT(L_Str, WStr *, Str, 0, L_Str_by, 0)
static inline int w_tok_fired(WSel *tok) { return __atomic_load_n(&tok->fired, __ATOMIC_ACQUIRE); }

extern WTimers w_tm_main;  /* those set outside the workers, and all of them on virtual time and in the builds with one thread */
/* fuzz tests (std's prop module, `limen test --fuzz`) */
W_RT void w_fuzz_start(const char *dir, const char *worker, int64_t ns, int64_t execs, const char *corpus);
W_RT int64_t w_fuzz(int64_t what, WStr *b);
W_RT WStr *w_fuzz_bytes(int64_t what, int64_t i);
W_RT int64_t w_mono_ns(void);
W_RT int64_t w_deadline_ms(int64_t ms);
W_RT void *w_timer_thread(void *arg);
W_RT void w_tm_add(WTimer *t);
W_RT int w_tm_advance(void);
W_RT void w_tm_remove(WTimer *t);
W_RT int w_nap(int64_t ms);
W_RT void Cap_sleep(int64_t ms);

/* ---------- a test in every order of its tasks (limen_orders.h) ----------
   Code built for `limen test` and for quick runs calls w_ord_at before each
   operation that another task can see: what it works on (NULL where the
   runtime tells that itself), which operation, and where it is written. It
   does nothing unless w_orders runs the test. */
enum { W_OP_RECV = 1, W_OP_SEND, W_OP_CLOSE, W_OP_SELECT, W_OP_SPAWN, W_OP_GET, W_OP_SET, W_OP_ADD, W_OP_SWAP, W_OP_CAS,
  W_OP_SHARED_GET, W_OP_SHARED_SET, W_OP_UPDATE, W_OP_FILES, W_OP_NET, W_OP_FAULT, W_OP_JOIN };   /* lower.lmn numbers them too */
W_RT void w_ord_at(const void *obj, int64_t op, const char *where);
W_RT void w_orders(void (*run)(void), int64_t runs, int64_t ns);

/* ---------- group / go ---------- */

typedef struct WGroup WGroup;
typedef struct WTask WTask;
/* The output of a task of an ordered group, held until the tasks started
   before it have finished and the group's body has ended. Under w_out_mu. */
struct WOut {
  WGroup *g;                            /* the group whose task writes here */
  WOut *next, *prev;                    /* g's next and previous tasks not released yet, in start order */
  int inlist;                           /* it is in g's list */
  char *buf; size_t len, cap;           /* what it holds */
  int done;                             /* the task has finished */
};
/* What w_spawn queues is the task alone. The worker that takes it makes its
   fiber (`start`), out of blocks that worker freed itself, so a task that
   runs on another thread than the one that started it has less to move
   between them. */
struct WTask {
  WFiber *next; WFiber *(*start)(WFiber *);   /* as in WFiber */
  WClo *fn; void (*run)(WTask *);
  WGroup *g;
  WFiber *f;                            /* its fiber, from when a worker takes it until it has finished (w_task_let_go) */
  WTask *below;                         /* the one that finished before it, in g->finished */
  int64_t idx;                          /* its place in g->tasks (under g->mu) */
  char *pmsg; char *pwhere;
  int done, cancelled;                  /* finished; ended by cancellation (no result) */
  bool keep;                            /* its result goes in the group's list (not a () task) */
  bool linked;                          /* its output is in the group's start-order list */
  void (*call)(WClo *, void *);         /* of w_spawn_as: what calls fn, and its result's type */
  const WElem *of;
  WOut out;                             /* its output, in an ordered group */
#ifndef LIMEN_ONE
  void *ord;                            /* as in WFiber */
#endif
  max_align_t slot[];
};
/* A waiting task. A `select` puts one on every channel it waits on, all
   pointing to one WSel; the first channel to act claims it (done 0 -> 1) and
   the others then skip those waiters as stale. With g, it is not a task but
   `group g until ch.recv()`: whoever claims it cancels the group
   (w_ch_wake). */
typedef struct WChWait { WFiber *f; void *val; int ok; struct WChWait *next; WSel *sel; int idx; WGroup *g; struct WChWait *prev; int queued; } WChWait;
struct WGroup {
  int64_t rc; pthread_mutex_t mu;
  int64_t pending;                      /* tasks not finished, and `ahead`: it reaches 0 only under mu */
  int64_t ahead;                        /* how many tasks not started yet the body has counted in pending */
  WTask *finished;                      /* those that finished since the body started one, newest first */
  WFiber *waiter; WSel *wtok;           /* the task joining it, and its wait token */
  int64_t n, cap; WTask **tasks;        /* in spawn order; grown under mu. A finished task
                                           nobody needs any more (no result, no panic, no held
                                           output) is freed at once and leaves NULL here, so a
                                           group that runs for ever (a server) stays small */
  int64_t holes;                        /* how many of tasks are NULL */
  int cancelled;                        /* its deadline passed: tasks started now never run */
  int stopping;                         /* 1: counted in w_stopping; 2: counted and uncounted (under mu) */
  WFiber *body;                         /* the fiber running its body under the deadline, if any */
  WTimer deadline;                      /* `group g until clock.after(ms)` (pos -1 when none) */
  struct WChan *until;                  /* `group g until ch.recv()`: the channel, while the group waits on it */
  WChWait uw; WSel utok;                /* its place among the channel's receivers (uw.val: room for a value) */
  int stopped;                          /* whoever claimed uw is done with the group */
  /* output, under w_out_mu: */
  WOut *parent;                         /* where the body's output goes (NULL: stdout) */
  int ordered;                          /* tasks' output in start order: not `interleaved`, not given up */
  int body_done;                        /* the body has ended, so the first task writes through */
  WOut *first, *last;                   /* the tasks not released yet, in start order */
  WGroup *live_next, *live_prev; int live;   /* in w_live_groups */
#ifndef LIMEN_ONE
  uint64_t ord; bool ord_stops;         /* its name in every order, and whether anything may cancel it (limen_orders.h) */
#endif
};

/* ---------- output in start order ----------
   Output that tasks of an ordered group print is held in their WOut until
   the group's body has ended and every task started before them has
   finished; the first unfinished task then writes through to the group's
   parent. So a group's output reads as if its body ran first and then each
   task, one after another, in start order. Held output is limited to
   W_HOLD_LIMIT bytes for the whole program: past it, the group that would
   hold more gives up order, releasing what it holds in start order. Every
   write happens under w_out_mu, so a print is never torn. The interpreter
   does the same (selfhost/eval.lmn). */
#define W_HOLD_LIMIT ((size_t)4 << 20)
extern pthread_mutex_t w_out_mu;
extern __thread int w_out_locked;  /* this thread holds w_out_mu (never across a switch) */
extern size_t w_held;  /* bytes held in every WOut */
extern WGroup *w_live_groups;  /* ordered groups still running, newest (innermost) first */
W_TLS_FN void w_out_lock(void);
W_TLS_FN void w_count_task(int start);
W_TLS_FN void w_out_unlock(void);
W_RT WOut *w_cur_out(void);
W_RT void w_live_remove(WGroup *g);
W_RT int w_out_through(WOut *o);
W_RT void w_out_spill(WGroup *g);
W_RT void w_out_put(WOut *o, const char *p, size_t n);
W_RT void w_out_release(WOut *o);
W_RT void w_out_spill(WGroup *g);
W_RT void w_out_advance(WGroup *g);
W_RT void w_out_unlink(WGroup *g, WOut *o);
W_TLS_FN void w_out_release_all(void);
W_RT void Cap_print(WStr *s, bool nl);
W_RT void Cap_eprint(WStr *s, bool nl);
W_RT void w_out_unhold(void);

W_RT void w_group_cancel(WGroup *g);
W_RT void w_group_deadline(void *p);
W_RT WGroup *w_group_new(int ordered);
W_RT WGroup *w_group_new_until(int64_t ms, int ordered);
W_RT WGroup *w_group_new_until_recv(struct WChan *c, int ordered);
W_RT void w_group_cancel(WGroup *g);
W_RT void w_group_cleanup(WGroup *g);
W_RT void w_group_release_tasks(WGroup *g);
W_RT void w_scope_push(WScope *sc, WGroup *g);
W_RT void w_scope_pop(WScope *sc);
W_RT void w_scope_land(WCatch *c, WScope *sc);
W_RT void w_task_entry(void *p);
W_RT void w_spawn(WGroup *g, WClo *fn, void (*run)(WTask *), size_t slot, bool keep);
W_RT void w_group_wait(WGroup *g, int cancellable);
W_RT void w_group_cleanup(WGroup *g);
W_RT void w_group_release_tasks(WGroup *g);
W_RT void w_group_reraise(WGroup *g);
static inline WGroup *Group_dup(WGroup *g) { g->rc++; return g; }
W_RT void Group_drop(WGroup *g);
static inline void Group_share(WGroup *g) { (void)g; }

/* ---------- channels ----------
   A bounded queue between tasks. send blocks while the channel is full,
   recv blocks while it is empty; after close, recv drains what is left and
   then returns nothing, and send panics. Values are switched to shared
   before they enter, because the receiver may be on another thread.
   With capacity 0 there is no buffer: a sender waits until a receiver takes
   its value from it (or a waiting receiver is handed it), so send and recv
   meet. */

typedef struct WChan {
  int64_t rc; pthread_mutex_t mu;
  int64_t cap, len, head; size_t esz; char *buf; int closed;
  int outside;                                          /* something outside the program closes it: counted in w_io_waiters */
  WChWait *sq, *sq_t, *rq, *rq_t;                       /* waiting senders and receivers */
  void (*edrop)(void *); void (*eshare)(void *);
} WChan;
W_RT WChan *w_chan_new(int64_t cap, size_t esz, void (*edrop)(void *), void (*eshare)(void *), const char *where);
static inline WChan *Chan_dup(WChan *c) { w_rc_inc(&c->rc); return c; }
W_RT void Chan_drop(WChan *c);
static inline void Chan_share(WChan *c) { w_rc_share(&c->rc); }
static inline bool Chan_eq(WChan *a, WChan *b) { return a == b; }
W_RT void Chan_show(WBuf *b, WChan *c, bool top);
W_RT void w_chq_push(WChWait **h, WChWait **t, WChWait *w);
W_RT WChWait *w_chq_pop(WChWait **h, WChWait **t);
W_RT WChWait *w_chq_pop_live(WChWait **h, WChWait **t);
W_RT void w_chq_remove(WChWait **h, WChWait **t, WChWait *w);
W_RT void w_chan_send(WChan *c, void *v, const char *where);
W_RT bool w_chan_recv(WChan *c, void *out);
W_RT void w_chan_close(WChan *c, const char *where);
W_RT int w_chan_shut(WChan *c);
W_RT void w_ch_wake(WChWait *w);
W_RT WChan *w_stop_requested(size_t esz);
W_RT WChan *w_signal_on(WStr *name, size_t esz, const char *where);
W_RT void w_stop_release(void);
W_RT void w_bl_settle(void);

/* ---------- releasing what a panic abandoned ---------- */


#define W_DYING (INT64_MAX / 4)
W_RT void w_catch_release(WCatch *c);

/* ---------- select ----------
   ops[i] is a receive (send 0; val: where to store the value), a send
   (send 1; val: the value) or a timeout (send 2, no channel; ready ms
   milliseconds after the select starts). Returns the index of the
   operation done, with ops[i].ok set (a receive: 1 if a value came, 0 if
   the channel is closed and empty), or -1 when nothing was ready and the
   select has a `_` arm. The first ready operation in order wins. */
enum { W_SEL_RECV = 0, W_SEL_SEND = 1, W_SEL_AFTER = 2 };
typedef struct WSelOp { WChan *c; int send; void *val; int ok; int on; int64_t ms; } WSelOp;
W_RT int w_sel_try(WSelOp *op, WChWait **wake);
W_RT int w_chan_cmp(const void *a, const void *b);
W_RT int w_sel_lock(WSelOp *ops, int n, WChan **cs);
W_RT void w_sel_unlock(WChan **cs, int k);
W_RT void w_sel_drop_sends(WSelOp *ops, int n);
W_RT int w_select(WSelOp *ops, int n, int has_default, const char *where);

/* ---------- sockets ----------
   Sockets are non-blocking. A task that would block parks, and a worker
   with nothing to run asks the poller (kqueue on macOS and the BSDs, epoll
   on Linux) which sockets are ready and runs their tasks (w_poll_net). One task at a time may wait on a given socket
   in a given direction. */

#if defined(LIMEN_ONE)
struct addrinfo;   /* no sockets, so no poller */
#elif defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
#include <sys/event.h>
#define W_KQUEUE 1
#else
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/syscall.h>
#endif


/* Per-descriptor waiters: one reader slot and one writer slot. Each
   descriptor is registered once, edge-triggered, for both directions, with
   the poller of one worker (`home`), which runs the tasks that wait on it
   unless another takes them; an event with nobody waiting sets a ready
   flag, so a task that registers just after the event still sees it. The
   states come in blocks, made as the numbers are first used. */
#define W_FD_BLOCK 65536
#define W_FD_BLOCKS 64
#define W_MAX_FD (W_FD_BLOCK * W_FD_BLOCKS)
struct WFdTimer;
typedef struct {
  WFiber *r, *w; WSel *rt, *wt;
  struct WFdTimer *tm[2];               /* the deadlines of the reader and the writer, once one had any */
  uint8_t rready, wready, registered, ended;
  int16_t home;                         /* the worker's number, and one more; 0 if not chosen yet */
  int16_t queued;                       /* the worker, and one more, whose ring holds an answer for it (w_uring_queue) */
  int32_t room;                         /* what may still be queued for it before its room is looked at again */
  char *rest; int64_t rest_n;           /* what of such an answer the socket had no room for */
  int lock;
} WFdState;
W_RT void w_fd_event(int fd, int readable, int writable);
W_RT int w_wait_fd(int fd, int write);
W_RT int w_wait_fd_until(int fd, int write, int64_t at);
W_RT void w_fd_wake_all(int fd);
W_RT void w_sock_release_fd(int fd);
W_RT int w_sock_enter(WCap *c);
W_RT void w_sock_really_close(WCap *c);
W_RT void w_sock_leave(WCap *c);
W_RT int w_sock_closing(WCap *c);
W_RT void w_tls_close_notify(WCap *c);
W_RT bool w_tls_holds(WCap *c);
W_RT bool w_tls_drained(WCap *c);
W_RT void Cap_sock_close(WCap *c);
W_RT void w_nonblock(int fd);
W_RT int w_parse_addr(WStr *a, char *host, size_t hn, int *port);
W_RT int w_resolve(const char *h, struct in_addr *out);
/* Name lookups for outgoing connections, IPv4 and IPv6. getaddrinfo
   blocks, so a lookup runs on a thread of its own and the task parks on a
   pipe the thread writes to when it is done. A cancelled task leaves at
   once; the thread then frees everything itself when the lookup returns. */
typedef struct {
  char host[256]; struct addrinfo *res; int rc; int fds[2];
  int state;   /* 0 looking up, 1 done, 2 abandoned by its task */
  pthread_mutex_t mu;
} WDns;
W_RT void *w_dns_thread(void *p);
W_RT struct addrinfo *w_lookup(const char *h, int port, char *err, size_t en);
W_RT WIo w_errno_io(void);
W_RT WIo Cap_listen_on(WCap *l, WStr *addr);
W_RT int w_sock_claim(int *slot, int *held);
W_RT void w_sock_unclaim(int *slot, int held);

W_RT int w_tls_accept(WCap *l, WCap *conn, WIo *err);
W_RT WIo Cap_accept(WCap *l);
W_RT int w_connect_one(struct addrinfo *a, char *err, size_t en, int *kind);
W_RT WIo Cap_net_connect(WCap *n, WStr *addr);
/* One read or write on a connection, plain or TLS: the bytes moved (0 at
   the end of a read stream), or -1 if the socket must first be ready in
   direction *dir (0 read, 1 write; TLS may need to write while reading and
   the other way round), or -2 with a message in err. */
W_RT int w_tls_step(WCap *c, int wr, char *buf, size_t n, int *dir, char *err, size_t en);
W_RT ssize_t w_conn_step(WCap *c, int fd, int wr, char *buf, size_t n, int *dir, char *err, size_t en);
W_RT int w_conn_wait_until(int fd, int own, int dir, int64_t at, int *naps);
W_RT WIo Cap_conn_read(WCap *c);
W_RT WIo Cap_conn_write(WCap *c, WStr *s);
W_RT WIo Cap_conn_read_until(WCap *c, int64_t at, int64_t ms);
W_RT WIo Cap_conn_write_until(WCap *c, WStr *s, int64_t at, int64_t ms);
W_RT bool w_conn_idle(WCap *c);  /* for std http's Client */
W_RT WIo Cap_conn_read_within(WCap *c, WCap *clock, int64_t ms);
W_RT WIo Cap_conn_write_within(WCap *c, WCap *clock, int64_t ms, WStr *s);

/* ---------- UDP ----------
   A UdpConn is a connected socket: the kernel drops what others send it. A
   UdpListener hears from anyone, and gives each datagram with a UdpPeer,
   the only capability to answer its sender, through the listener's socket.
   One task at a time may wait to receive; any number may send, each
   datagram whole. */
typedef struct { WStr *data; WCap *peer; } WDatagram;
W_RT WIo Cap_net_udp(WCap *n, WStr *addr);
W_RT WIo Cap_listen_udp(WCap *l, WStr *addr);
W_RT WIo Cap_udp_recv(WCap *c);                        /* UdpConn: r.val is the datagram */
W_RT WIo Cap_udp_recv_within(WCap *c, WCap *clock, int64_t ms);
W_RT WIo Cap_udp_recv_from(WCap *c);                   /* UdpListener: r.ptr is a WDatagram, the caller's to free */
W_RT WIo Cap_udp_recv_from_within(WCap *c, WCap *clock, int64_t ms);
W_RT WIo Cap_udp_send(WCap *c, WStr *s);               /* UdpConn or UdpPeer */
W_RT WStr *Cap_udp_address(WCap *peer);
W_RT void w_udp_to_free(void *to);

/* ---------- TLS ----------
   On the core in limen_tls.h, pasted ahead of this header (with LIMEN_TLS
   defined) when a program can use TLS and OpenSSL was found. A TLS Conn is
   a plain Conn whose reads and writes go through its session; waits park
   the task on the poller exactly as for plain sockets. A server session
   does its handshake inside the first read or write, so accept() never
   waits for a slow client. */
W_RT void w_tls_release(WCap *c);
W_RT void *w_tls_client_dup(void *v);
W_RT void *w_tls_server_dup(void *v);
W_RT void w_tls_client_drop(void *v);
W_RT void w_tls_close_notify(WCap *c);
W_RT bool w_tls_holds(WCap *c);
W_RT bool w_tls_drained(WCap *c);
W_RT int w_tls_step(WCap *c, int wr, char *buf, size_t n, int *dir, char *err, size_t en);
W_RT int w_tls_accept(WCap *l, WCap *conn, WIo *r);
W_RT WIo Cap_net_connect_tls(WCap *n, WStr *addr);
W_RT WIo Cap_net_trusting(WCap *n, WStr *pem);
W_RT WIo Cap_net_presenting(WCap *n, WStr *cert, WStr *key);
W_RT WIo Cap_net_offering(WCap *n, L_Str *protos);
W_RT WIo w_net_connect_tls(WCap *n, WStr *addr, int offer);
W_RT WIo Cap_listen_offering(WCap *l, L_Str *protos);
W_RT WStr *Cap_conn_protocol(WCap *c);
W_RT char *w_alpn_wire(L_Str *protos, int *n, const char **err);
W_RT WIo Cap_conn_start_tls(WCap *c, WStr *host);
W_RT WIo Cap_fs_read_at(WCap *fs, WStr *rel, int64_t off, int64_t n);
W_RT WStr *w_crypto(int64_t op, WStr *a, WStr *b, WStr *c, WStr *d);
W_TLS_FN WStr *w_quic_seal(WStr *keys, int64_t pn, int64_t from, int64_t at, int64_t pl, WStr *buf);
W_TLS_FN WStr *w_quic_open(WStr *keys, WStr *d, int64_t from, int64_t at, int64_t end, int64_t largest, int64_t phase);
W_RT WStr *w_udp_train(WCap *c, WStr *s, int64_t seg);
W_RT int64_t w_udp_same(WCap *a, WCap *b);
W_RT WCap *w_udp_again(WCap *l, int64_t n);
W_RT WCap *w_listen_again(WCap *l, int64_t n);
W_RT WStr *w_net_addresses(WCap *n, WStr *addr);  /* for std grpc's balanced clients */
W_RT WCap *w_net_at(WCap *n, WStr *ip);
W_RT void w_listen_last(WCap *l);
W_RT WStr *w_quic(WCap *s, int64_t op, int64_t id, int64_t level, WStr *a, WStr *b, WStr *c);
/* `--profile`: a sampling CPU profile. Every function counts its calls and
   says it is the thread's current one (W_PROF, at its start, restored as it
   leaves); a timer samples the current function every millisecond of CPU,
   and the report goes to stderr at exit. */
W_TLS_FN int32_t w_prof_get(void);
W_TLS_FN void w_prof_set(int32_t v);
W_TLS_FN int32_t w_prof_enter(int32_t id);
W_TLS_FN void w_prof_leave(int32_t *prev);
W_RT void w_prof_start(const char *const *names, int64_t *calls, int64_t *samples, int32_t n);
#define W_PROF(id) int32_t w_prof_prev_ __attribute__((cleanup(w_prof_leave))) = w_prof_enter(id)
W_RT WIo Cap_listen_on_tls(WCap *l, WStr *addr, WStr *cert, WStr *key);
W_RT WIo Cap_listener_replace(WCap *l, WStr *cert, WStr *key);
W_RT WIo Cap_listener_replace_all(WCap *l, L_Str *all);

/* ---------- stdin ----------
   Read through the poller like a socket: a task waiting for input parks,
   and no worker thread blocks. Stdin keeps its blocking mode (it is shared
   with the parent shell), so a task reads only once poll() says input is
   there. A regular file never makes a reader wait, so it is read directly,
   and so is anything the poller cannot watch. One task reads at a time,
   each getting whole lines: the others queue on w_in_lock, a channel
   holding one token. */
#include <poll.h>
extern WChan *w_in_lock;
extern char *w_in_buf;
extern int64_t w_in_len, w_in_cap;
extern int w_in_eof, w_in_direct;
extern pthread_once_t w_in_once;
W_RT void w_in_init(void);
W_RT void w_in_acquire(void);
W_RT void w_in_release(void);
W_RT int w_in_fill(void);
W_RT void w_in_consume(int64_t n);
W_RT WStr *Cap_stdin_line(bool *ok);
W_RT WStr *Cap_stdin_all(void);
W_RT WStr *Cap_stdin_read(int64_t n);
W_RT bool Cap_stdin_ready(void);

/* ---------- Foreign: calls into C libraries ----------
   The allowlist holds library names as granted (`sqlite3`) or `*`. Every
   call of a foreign function checks that its library is on the list of the
   Foreign value it was given; the call itself goes through the function's
   exact prototype (see cgen), to a symbol the linker resolved from -l<lib>. */
#define W_STR2_(x) #x
#define W_STR_(x) W_STR2_(x)
#define W_CSYM(s) W_STR_(__USER_LABEL_PREFIX__) s
/* The foreign C function sym, which the program calls vf_SYM so that it
   clashes with no header's declaration of it, called as what the foreign
   block says it is. WebAssembly stops at a call whose types are not exactly
   the function's (an Int for a pointer, which has 32 bits there), so there
   it is declared as its header says and C converts. */
#ifndef LIMEN_WASM
#define W_FOREIGN(sym) void vf_##sym(void) __asm__(W_CSYM(#sym))
#define W_FOREIGN_AS(proto, f) ((proto)f)
#else
#ifdef LIMEN_WASM_SQLITE
#include "sqlite3.h"
#endif
#define W_FOREIGN(sym) __typeof__(sym) vf_##sym __asm__(#sym)
#define W_FOREIGN_AS(proto, f) f
#endif
W_RT bool Cap_foreign_allows(WCap *x, WStr *lib_s);
W_RT WCap *Cap_foreign_only(WCap *x, WStr *lib_s);
W_RT void w_foreign_check(WCap *x, const char *lib, const char *where);
W_RT WStr *w_ffi_str(const char *p);
#define W_KEPT 32
W_RT int64_t w_kept_slot(WChan *c, const char *where);
W_RT void w_kept_send(int64_t i, void *v);
W_RT void w_kept_release(void);
/* ---------- blocking C calls ----------
   A foreign function declared `blocking fn` (and each statement of the std
   sql module, w_sql_run) runs on a thread of the blocking-call pool,
   not on the worker thread that runs the task: the task parks until the
   call returns, so a slow C call holds up only its own task. The pool
   starts a thread whenever a call finds none idle, up to
   LIMEN_BLOCKING_THREADS (64 by default); past that, calls queue.

   Generated code (selfhost/cgen.lmn, "blocking calls") makes a job: a WBlock header,
   then the C arguments, the out-parameters and the result; vbj<n>_run makes
   the call with them. A Str or Bytes argument is lent to C by keeping a
   reference to it in the job (w_block_keep), so it stays alive however the
   task ends; a Str result is copied on the pool thread at once, while C's
   string is still valid. The job's variable has a cleanup (w_block_end), so
   it is freed however the task leaves it, a panic in an argument included.
   A cancelled task stops waiting and unwinds at once; the call goes on in
   the background and the pool thread frees the job when it returns,
   dropping what it kept and the result (a Handle the call returned is
   lost, as C memory nobody frees). A stoppable job (an SQL statement) is
   told to stop instead and waited for, so it never outlives the task. Once a cancellation is
   unwinding the task (deferred code), a blocking call is waited for to the
   end, as checkpoints let that code finish. */
typedef struct WBlock {
  void (*run)(struct WBlock *);
  struct WBlock *next;
  WFiber *f; WSel tok;
  int state;                            /* 0 queued or running, 1 done, 2 abandoned by its task (under w_bl_mu) */
  int pooled;                           /* the pool holds it: from submission until the task takes it back */
  int nkeep; WStr *keep[16];            /* the Str and Bytes arguments lent to C */
  WStr *res;                            /* a Str result, copied on the pool thread */
  int stoppable;                        /* the call watches `stop`: a cancelled task sets it and waits for the call to end */
  int stop;
  int heavy;                            /* it takes a core and much memory: only as many run at once as there are cores (w_bl_put) */
} WBlock;
extern pthread_mutex_t w_bl_mu;
extern pthread_cond_t w_bl_cv;
extern WBlock *w_bl_head, *w_bl_tail;
extern int w_bl_threads, w_bl_idle, w_bl_spinning, w_bl_max;
/* A call that returns quickly costs a round trip between threads. So that
   it costs no sleep and wakeup on either side, a pool thread that has
   finished a call watches the queue for W_BL_SPIN_NS before it sleeps, and
   a task that has handed over a call watches for its end as long before it
   parks: a loop of short blocking calls then never waits for a thread to
   wake. */
#define W_BL_SPIN_NS 50000
static inline void w_cpu_relax(void) {
#if defined(__x86_64__)
  __builtin_ia32_pause();
#elif defined(__aarch64__) || defined(__arm64__)
  __asm__ volatile("yield");
#endif
}
/* The runtime's own short locks (run queues, channels, groups, output):
   held for a few instructions, so a thread that finds one held tries again
   for a moment before it sleeps on it. Sleeping and being woken costs
   microseconds on each side, and many threads queueing on one lock (many
   tasks sending to one channel) would otherwise spend most of their time
   there. */
static inline void w_mu_lock(pthread_mutex_t *m) {
  int wait = 4;
  for (int i = 0; i < 100; i++) {
    if (pthread_mutex_trylock(m) == 0) return;
    for (int k = 0; k < wait; k++) w_cpu_relax();
    if (wait < 256) wait *= 2;
  }
  pthread_mutex_lock(m);
}
/* A channel's lock: with one thread it is against interrupts, whose handlers
   send on channels too. */
#ifdef LIMEN_BOARD
extern uint32_t w_ch_depth, w_ch_mask;
static inline void w_ch_lock(WChan *c) { (void)c; uint32_t m = w_mask(); if (w_ch_depth++ == 0) w_ch_mask = m; }
static inline void w_ch_unlock(WChan *c) { (void)c; if (--w_ch_depth == 0) w_unmask(w_ch_mask); }
#else
static inline void w_ch_lock(WChan *c) { w_mu_lock(&c->mu); }
static inline void w_ch_unlock(WChan *c) { pthread_mutex_unlock(&c->mu); }
#endif
W_RT int64_t w_real_ns(void);
W_RT void *w_block_new(size_t n, void (*run)(WBlock *));
W_RT const void *w_block_keep(WBlock *b, WStr *s);
W_RT void w_block_free(WBlock *b);
W_RT void w_block_end(void *p);
W_RT WStr *w_block_str(WBlock *b);
W_RT void *w_bl_thread(void *arg);
W_RT void w_bl_submit(WBlock *b);
W_RT void w_block_wait(WBlock *b);
/* The std sql module's helpers (Ffi.runtime_fns): one SQL statement as one
   blocking call (limen_sql.h), and reading what it returns. */
W_RT WStr *w_sql_run(const void *const *api, int64_t db, WStr *text, WStr *params, int64_t mode);
W_RT WStr *w_sql_open(const void *const *api, WStr *root, WStr *name, int64_t flags);
W_RT int64_t w_bytes_int(WStr *b, int64_t at, const char *where);
W_RT double w_bytes_float(WStr *b, int64_t at, const char *where);
/* Registers of a device (src/std/mmio.lmn): the chip's own on a
   microcontroller; anywhere else, and in tests that run on one
   (LIMEN_BOARD_TEST), a test's virtual device, in memory. */
#if !defined(LIMEN_BOARD) || defined(LIMEN_BOARD_TEST)
#define W_VIRTUAL_DEVICES
W_RT uint32_t w_virtual_load(uint32_t at);
W_RT void w_virtual_store(uint32_t at, uint32_t v);
#endif
#ifdef LIMEN_BOARD
/* where a test's are: addresses Arm leaves to devices outside the chip */
#define W_VIRTUAL_AT 0xA0000000u
#define W_IS_VIRTUAL(at) ((at) - W_VIRTUAL_AT < 0x20000000u)
static inline uint32_t w_mmio_load(uint32_t at, int64_t width) {
#ifdef W_VIRTUAL_DEVICES
  if (W_IS_VIRTUAL(at)) return w_virtual_load(at);
#endif
  switch (width) {
    case 1: return *(volatile uint8_t *)(uintptr_t)at;
    case 2: return *(volatile uint16_t *)(uintptr_t)at;
    default: return *(volatile uint32_t *)(uintptr_t)at;
  }
}
static inline void w_mmio_store(uint32_t at, int64_t width, uint32_t v) {
#ifdef W_VIRTUAL_DEVICES
  if (W_IS_VIRTUAL(at)) { w_virtual_store(at, v); return; }
#endif
  switch (width) {
    case 1: *(volatile uint8_t *)(uintptr_t)at = (uint8_t)v; break;
    case 2: *(volatile uint16_t *)(uintptr_t)at = (uint16_t)v; break;
    default: *(volatile uint32_t *)(uintptr_t)at = v;
  }
}
/* The address of bytes the hardware is to read or write: what the program
   wrote there is in memory before the hardware is told, and what the
   hardware wrote there is read after it is done. */
static inline uint32_t w_mmio_buffer(char *p) {
  __asm__ volatile("dmb" : : "r"(p) : "memory");
  return (uint32_t)(uintptr_t)p;
}
static inline void w_mmio_done(WStr *s) { __asm__ volatile("dmb" : : "r"(s->data) : "memory"); }
#else
#define W_VIRTUAL_AT 0x40000000u
W_RT uint32_t w_mmio_buffer(char *p);
static inline void w_mmio_done(WStr *s) { (void)s; }
static inline uint32_t w_mmio_load(uint32_t at, int64_t width) { (void)width; return w_virtual_load(at); }
static inline void w_mmio_store(uint32_t at, int64_t width, uint32_t v) { (void)width; w_virtual_store(at, v); }
#endif
W_RT uint32_t w_mmio_virtual(void);
W_RT void w_mmio_feed(uint32_t at, uint32_t v, const char *where);
W_RT WStr *w_mmio_writes(uint32_t at, const char *where);
/* Interrupts (src/std/mmio.lmn): the chip's own by number, a test's virtual
   ones by the address of a region of their own. */
W_RT void w_irq_wait(uint32_t at, const char *where);
W_RT void w_irq_handle(uint32_t at, WClo *run, const char *where);
/* src/std/vmnet.lmn's calls to limen_vm.c, by number. */
W_RT void w_vm_start(void (*run)(void));
#ifdef LIMEN_VM
int64_t vm_device(int64_t i), vm_reg_get(int64_t i, int64_t at), vm_dma(void), vm_dma_get(int64_t at, int64_t width), vm_dma_sum(int64_t at, int64_t n, int64_t sum), vm_now(void), vm_random(void), vm_net_look(int64_t at, int64_t seen), vm_net_event(void), vm_sock(int64_t id, int64_t what), vm_born(int64_t addr, int64_t port, int64_t peer, int64_t peer_port), vm_gram(int64_t id, int64_t what), vm_ip_option(int64_t i), vm_gram_in(int64_t addr, int64_t port, int64_t peer, int64_t peer_port, int64_t at, int64_t n);
void vm_reg_put(int64_t i, int64_t at, int64_t v), vm_irq_on(int64_t i), vm_dma_put(int64_t at, int64_t width, int64_t v), vm_net_wait(int64_t until), vm_up(int64_t id), vm_in(int64_t id, int64_t ahead, int64_t at, int64_t n), vm_in_add(int64_t id, int64_t n, int64_t more_ahead), vm_in_over(int64_t id), vm_out(int64_t id, int64_t from, int64_t at, int64_t n), vm_out_done(int64_t id, int64_t n), vm_gone(int64_t id, int64_t error), vm_gram_refused(int64_t port, int64_t peer, int64_t peer_port), vm_gram_out(int64_t id, int64_t at), vm_net_up(int64_t addr, int64_t dns, int64_t dns2), vm_net_ready(void);
__attribute__((always_inline)) static inline int64_t w_vm(int64_t op, int64_t a, int64_t b, int64_t c, int64_t d, int64_t e) {
  switch (op) {
  case 1: return vm_dma_get(a, 1);
  case 2: vm_dma_put(a, 1, b); return 0;
  case 3: return __builtin_bswap16((uint16_t)vm_dma_get(a, 2));
  case 4: vm_dma_put(a, 2, __builtin_bswap16((uint16_t)b)); return 0;
  case 5: return __builtin_bswap32((uint32_t)vm_dma_get(a, 4));
  case 6: vm_dma_put(a, 4, __builtin_bswap32((uint32_t)b)); return 0;
  case 7: return vm_dma_get(a, b);
  case 8: vm_dma_put(a, b, c); return 0;
  case 9: return vm_dma_sum(a, b, c);
  case 10: return vm_dma();
  case 11: return vm_device(a);
  case 12: return vm_reg_get(a, b);
  case 13: vm_reg_put(a, b, c); return 0;
  case 14: vm_irq_on(a); return 0;
  case 15: return vm_now();
  case 16: vm_net_wait(a); return 0;
  case 17: return vm_random();
  case 18: return vm_net_event();
  case 19: return vm_sock(a, b);
  case 20: return vm_born(a, b, c, d);
  case 21: vm_up(a); return 0;
  case 22: vm_in(a, b, c, d); return 0;
  case 23: vm_in_add(a, b, c); return 0;
  case 24: vm_in_over(a); return 0;
  case 25: vm_out(a, b, c, d); return 0;
  case 26: vm_out_done(a, b); return 0;
  case 27: vm_gone(a, b); return 0;
  case 28: return vm_gram_in(a, b, c, d, e >> 16, e & 0xffff);
  case 29: return vm_gram(a, b);
  case 30: vm_gram_out(a, b); return 0;
  case 31: vm_net_up(a, b, c); return 0;
  case 32: return vm_ip_option(a);
  case 34: vm_gram_refused(a, b, c); return 0;
  case 35: return vm_net_look(a, b);
  case 33: __atomic_thread_fence(__ATOMIC_SEQ_CST); return 0;
  }
  return -1;
}
#else
static inline int64_t w_vm(int64_t op, int64_t a, int64_t b, int64_t c, int64_t d, int64_t e) { (void)op; (void)a; (void)b; (void)c; (void)d; (void)e; return -1; }
#endif
W_RT void w_irq_off(uint32_t at, const char *where);
W_RT void w_irq_raise(uint32_t at, const char *where);
W_RT int64_t w_float_bits(double x);
/* JSON's texts and numbers (limen_json.h). A writer leaves W_JSON_ROOM bytes
   after what it wrote. */
#define W_JSON_ROOM 24
W_RT WStr *w_json_grow(WStr **p, int64_t need);
W_RT int64_t w_json_str(WStr **p, int64_t at, WStr *str);
W_RT int64_t w_json_int(WStr **p, int64_t at, int64_t n);
W_RT int64_t w_json_num(WStr **p, int64_t at, double x);
W_RT int64_t w_json_end(WStr *b, int64_t i);
W_RT int64_t w_json_close(WStr *b, int64_t at);
W_RT WStr *w_json_text(WStr *b, int64_t at, int64_t end);
W_RT WStr *w_json_string(int64_t *at, WStr *b);
W_RT int64_t w_json_key(int64_t *head, int64_t *hash, WStr *b, int64_t at);
W_RT int64_t w_json_hash(int64_t *head, WStr *b, int64_t at, int64_t end);
W_RT int64_t w_json_number(int64_t *n, double *x, WStr *b, int64_t at);
W_RT int64_t w_json_skip(WStr *b, int64_t at);
W_RT int64_t w_json_field(int64_t *at, int64_t *want, WStr *b, WStr *keys);
W_RT int64_t w_json_pass(WStr *b, int64_t next);
/* the first byte from `at` on that is no space, and above it where that is;
   0 at the end (texts end in one) */
static inline int64_t w_json_next(WStr *b, int64_t at) {
  if ((uint64_t)at <= (uint64_t)b->len) {
    unsigned char c = (unsigned char)b->data[at];
    if (__builtin_expect(c > 32, 1)) return at << 8 | c;
  }
  return w_json_skip(b, at);
}
W_RT double w_json_float(WStr *b, int64_t at, int64_t end);
/* the first n bytes of w, its lowest first, where `more` follow them */
static inline int64_t w_json_8(WStr **p, int64_t at, int64_t w, int64_t n, int64_t more) {
  WStr *b = *p;
  if (__builtin_expect(at + more + 8 + W_JSON_ROOM > b->len, 0)) b = w_json_grow(p, at + more + 8 + W_JSON_ROOM);
  memcpy(b->data + at, &w, 8);
  return at + n;
}
W_RT int64_t w_float_digits(double x);
W_RT int64_t w_float_exponent(double x);
W_RT WStr *w_hash_blocks(int64_t op, WStr *state, WStr *data, int64_t from, int64_t count);
W_RT int64_t w_crc32(int64_t crc, WStr *data);
W_RT int64_t w_crc32c(int64_t crc, WStr *data);
W_RT WStr *w_big_mul(WStr *a, WStr *b, int64_t signs);
W_RT WStr *w_huff_decode(WStr *raw, int64_t from, int64_t to);
W_RT WStr *w_big_div(WStr *a, WStr *b);
W_RT WStr *w_runtime_stats(void);
W_TLS_FN WStr *w_panic_where(void);
W_RT double w_float_from_bits(int64_t n);
/* ---------- Atomic and Shared ----------
   The shared mutable state tasks may hold besides channels. Both are shared,
   never copied: a task that captures one works on the same one.

   Atomic: an Int read and changed with the processor's atomic operations
   (sequentially consistent), so `hits.add(1)` from many tasks at once loses
   no update.

   Shared[T]: a value behind a lock. get() copies it out (a snapshot: values
   are copy-on-write, so it is a reference count, and a later set or update
   does not change it), set(v) replaces it, update(f) runs f on it and
   stores the result, holding the lock throughout, so updates from many
   tasks apply one at a time. The value inside is always switched to shared
   (its reference counts atomic), since any task may read it.

   The lock (WLock) never blocks a worker thread for long: a task that finds
   it held spins briefly, then parks; the holder hands it straight to the
   first parked task when it lets go. The holder never waits (update's
   function must not, below), so a held lock is always about to be let go,
   and waiting for one is not cancellable and never a deadlock.

   update's function must not wait: anything that would park the task while
   it holds the lock (a channel, a timer, a group, a socket, a blocking C
   call) and any use of a Shared (this one would deadlock, another could)
   panics with "update must not wait" instead, where the update was called.
   The fiber's in_update says it holds one; w_wait_begin refuses to start a
   wait then, and w_cancel_unwind turns that refusal into the panic. A
   cancellation or a panic in the function unwinds through the update's
   cleanup (w_update_end), which lets go of the lock and leaves the value as
   it was. */
typedef struct WAtomic { int64_t rc; int64_t v; } WAtomic;
W_RT WAtomic *w_atomic_new(int64_t v);
static inline WAtomic *Atomic_dup(WAtomic *a) { w_rc_inc(&a->rc); return a; }
static inline void Atomic_drop(WAtomic *a) { if (w_rc_dec(&a->rc)) w_free(a); }
static inline void Atomic_share(WAtomic *a) { w_rc_share(&a->rc); }
static inline bool Atomic_eq(WAtomic *a, WAtomic *b) { return a == b; }
W_RT void Atomic_show(WBuf *b, WAtomic *a, bool top);
static inline int64_t w_atomic_get(WAtomic *a) { return __atomic_load_n(&a->v, __ATOMIC_SEQ_CST); }
static inline void w_atomic_set(WAtomic *a, int64_t v) { __atomic_store_n(&a->v, v, __ATOMIC_SEQ_CST); }
/* the new value; it wraps, as +% does */
static inline int64_t w_atomic_add(WAtomic *a, int64_t n) {
  return (int64_t)__atomic_add_fetch((uint64_t *)&a->v, (uint64_t)n, __ATOMIC_SEQ_CST);
}
/* the old value */
static inline int64_t w_atomic_swap(WAtomic *a, int64_t v) { return __atomic_exchange_n(&a->v, v, __ATOMIC_SEQ_CST); }
static inline bool w_atomic_cas(WAtomic *a, int64_t old, int64_t v) {
  return __atomic_compare_exchange_n(&a->v, &old, v, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
}

/* A task waiting for a WLock, on its own stack. */
typedef struct WLockWait { WFiber *f; struct WLockWait *next; } WLockWait;
/* Tasks, channels, Shared and `catch` for values the own backend describes:
   what cgen writes in place for a type, as functions told its size and how
   to share and drop it. `call` calls a closure of that type and puts its
   result where the last argument says; an Option or Result is written at
   `out`, `at` its payload's offset and `tag` its tag's. */
W_RT bool w_float_below(double a, double b);
W_RT bool w_float_up_to(double a, double b);
W_RT bool w_float_below32(float a, float b);
W_RT bool w_float_up_to32(float a, float b);
W_RT void w_spawn_as(WGroup *g, WClo *fn, const WElem *e, void (*call)(WClo *, void *), bool keep);
W_RT void *w_group_results(WGroup *g, const WElem *e, int64_t size, int64_t at, int64_t tag);
W_RT void *w_group_boxes(WGroup *g, const WElem *e, int64_t size, int64_t at, int64_t box, void (*kids)(void *));
W_RT WChan *w_chan_make(int64_t cap, const WElem *e, const char *where);
W_RT void w_chan_next(void *out, WChan *c, int64_t at, int64_t tag);
W_RT void w_chan_next_box(void *out, WChan *c, int64_t at, int64_t box, void (*kids)(void *));
W_RT void w_catch_call(void *out, WClo *fn, void (*call)(WClo *, void *), int64_t at, int64_t err, int64_t tag);
__attribute__((noreturn)) W_RT void w_stop_call(void *out, void *cell);
W_RT void w_handle_call(void *out, WClo *fn, void (*call)(WClo *, void *), int64_t places, void *cell);
typedef struct {
  int held;                             /* 1 while a task holds it */
  int nwait;                            /* tasks parked or about to park (under mu) */
  pthread_mutex_t mu;                   /* guards the queue */
  WLockWait *head, *tail;
} WLock;
W_RT void w_lock_init(WLock *l);
W_RT void w_lock_acquire(WLock *l);
W_RT void w_lock_release(WLock *l);

typedef struct WShared {
  int64_t rc;
  WLock lk;
  void (*edrop)(void *); void (*eshare)(void *);
  max_align_t v[];                      /* the value */
} WShared;
W_RT void w_shared_kids(void *o);
W_RT WShared *w_shared_new(size_t esz, void (*edrop)(void *), void (*eshare)(void *));
static inline WShared *Shared_dup(WShared *s) { w_rc_inc(&s->rc); return s; }
W_RT void Shared_drop(WShared *s);
static inline void Shared_share(WShared *s) { w_rc_share(&s->rc); }
static inline bool Shared_eq(WShared *a, WShared *b) { return a == b; }
W_RT void Shared_show(WBuf *b, WShared *s, bool top);
W_RT void w_shared_lock(WShared *s, const char *where);
static inline void w_shared_unlock(WShared *s) { w_lock_release(&s->lk); }
W_RT WShared *w_update_begin(WShared *s, const char *where);
W_RT void w_update_end(void *p);
W_RT WShared *w_shared_make(void *v, const WElem *e);
W_RT void w_shared_read(void *out, WShared *s, const WElem *e, const char *where);
W_RT void w_shared_write(WShared *s, void *v, const WElem *e, const char *where);
W_RT void w_shared_change(void *out, WShared *s, WClo *fn, const WElem *e, void (*call)(WClo *, void *, void *), const char *where);
W_RT WFiber *w_cb_fiber(const char *where);
__attribute__((noreturn)) W_RT void w_cb_fatal(WCatch *c, const char *where);
W_RT WStr *w_ffi_copy(int64_t p, int64_t n, const char *where);
/* A C function as the own backend describes it (see w_ffi_call): what each
   parameter is, how it goes, and where in Limen's result what C gives back
   belongs. A kind's low bits are its size in C. */
#define W_FFI_F32 0x24
#define W_FFI_F64 0x28
#define W_FFI_BOOL 0x34
#define W_FFI_STR 0x48
#define W_FFI_BYTES 0x58
#define W_FFI_HANDLE 0x68
#define W_FFI_STRUCT 0x70
enum { W_FFI_IN, W_FFI_OUT, W_FFI_PLACE, W_FFI_CALLBACK, W_FFI_KEPT };
typedef struct { int64_t kind, off; } WFfiField;
/* p: a struct's `n` fields, a callback's function, or a kept one's W_KEPT */
typedef struct { int64_t kind, how, off, n; const void *p; } WFfiArg;
/* fixed: how many parameters come before `...`, or -1 */
typedef struct { void *fn; const char *lib; int64_t blocking, lends, fixed, n; WFfiArg ret; WFfiArg args[]; } WFfi;
/* A callback: its Limen function, or the slot of a kept one (else -1). */
typedef struct { void *fn; const char *where; int64_t slot, foreign, ret, n; WFfiField params[]; } WFfiBack;
W_RT void w_ffi_call(void *out, const WFfi *d, WCap *cap, const char *where, void *a0, void *a1, void *a2, void *a3, void *a4, void *a5, void *a6, void *a7, void *a8, void *a9, void *a10, void *a11, void *a12, void *a13, void *a14, void *a15);
W_RT uint64_t w_ffi_called(const WFfiBack *b, const uint64_t *g, const double *f, const char *stack);
/* The handle table for trusted standard library modules (Ffi.runtime_fns):
   a Limen value holds a random id, never the C pointer, so it cannot be
   forged, and a pointer is handed back for freeing only once no use of it is
   in progress. */
typedef struct { int64_t id, ptr; int64_t uses; bool closed; } WHandleEntry;
extern WHandleEntry *w_handles;
extern int64_t w_nhandles, w_caphandles;
extern pthread_mutex_t w_handles_mu;
W_RT int64_t w_handle_random(void);
W_RT WHandleEntry *w_handle_find(int64_t id);
W_RT void w_handle_remove(WHandleEntry *e);
W_RT int64_t w_handle_new(int64_t ptr);
W_RT int64_t w_handle_acquire(int64_t id);
W_RT int64_t w_handle_release(int64_t id);
W_RT int64_t w_handle_close(int64_t id);
W_RT WStr *Cap_foreign_copy(WCap *x, int64_t p, int64_t n, const char *where);
W_RT bool exec_prog_is(const char *e, const char *prog);
W_RT bool exec_prefix_matches(const char *p, size_t pn, char **args, int64_t nargs);
W_RT bool exec_permits(WCap *x, const char *prog, char **args, int64_t nargs);
W_RT bool exec_covers(WCap *x, const char *prog, const char *q);
W_RT WCap *exec_with(WCap *x, char *entry);
W_RT WCap *Cap_exec_only(WCap *x, WStr *prog_s);
W_RT WCap *Cap_exec_only_args(WCap *x, WStr *prog_s, L_Str *qs);
typedef struct { int64_t code; WStr *out; WStr *err; } WProc;
W_RT WIo Cap_exec_run(WCap *x, WStr *prog_s, L_Str *args);
W_RT WIo Cap_exec_start(WCap *x, WStr *prog_s, L_Str *args);   /* r.ptr is the Process */
W_RT WIo Cap_process_read(WCap *c);
W_RT WIo Cap_process_read_full(WCap *c, int64_t n);
W_RT WIo Cap_process_write(WCap *c, WStr *s);
W_RT void Cap_process_close_input(WCap *c);
W_RT void Cap_process_stop(WCap *c);
W_RT WIo Cap_process_wait(WCap *c);                    /* r.ptr is a WProc, the caller's to free */
W_RT void w_child_drop(struct WChild *p);
W_RT WIo Cap_exec_replace(WCap *x, WStr *prog_s, L_Str *args);

/* ---------- Net.get: plain HTTP/1.1 over a socket ----------
   The same rules as Caps.parse_http in the interpreter: status line
   `HTTP/1.x NNN ...`; header names lowercased, names and values trimmed of
   spaces and tabs, a repeated header's values joined with ", "; the body
   chunked if Transfer-Encoding mentions chunked, else Content-Length bytes
   if given, else everything until the server closes. Redirects are
   returned, not followed. https goes over Net.connect_tls. */
typedef struct { int64_t status; int n; WStr **names; WStr **values; WStr *body; } WHttp;
#define W_MAX_RESPONSE ((int64_t)64 * 1024 * 1024)
W_RT int64_t w_find_bytes(const char *d, int64_t n, const char *pat, int64_t from);
W_RT void w_trim_sp(const char *d, int64_t *a, int64_t *b);
W_RT void w_http_free(WHttp *h);
W_RT WIo w_http_fail(WHttp *h, const char *m);
W_RT WIo w_http_parse(const char *d, int64_t n, const char *cut);
W_RT WIo Cap_net_get(WCap *n, WStr *url_s);
