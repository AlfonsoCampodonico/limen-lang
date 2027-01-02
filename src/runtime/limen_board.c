/* What stands in for an operating system on a microcontroller (an Arm
   Cortex-M0+, M3, M4, M7 or M33, or a RISC-V one): `limen build --target rp2350`, or another
   board, compiles this file next to the program (selfhost/board.lmn, which
   also writes the linker script).

   The program is the same C as everywhere else, with the runtime's one-thread
   mode (LIMEN_BOARD, limen_rt.c), and it is linked with the same C library as
   Limen's static Linux programs, musl. That library asks the kernel for
   everything it cannot do itself with one instruction, `svc 0` (`ecall` on
   RISC-V), and here that instruction comes to w_svc_call below. So this file has:

   - the vector table, and the start: what the chip needs before C can run,
     then the C library's own start with the arguments a kernel would pass;
   - w_svc_call, with the few calls a program without files can make: write, read,
     exit, the clocks, sleep, random bytes;
   - malloc, over the memory the program leaves free;
   - the faults: a stack that ran out ends the program as an unhandled panic
     does, and any other fault says where it was;
   - the board: how to write a byte, read one, and end;
   - the chip's interrupts, which go to the runtime (w_irq_came, limen_rt.c),
     and what a handler that runs in one must not share with the program it
     stopped: a few bytes of memory of its own, and a way to end the program;

   Stacks. Exceptions have a small stack of their own (msp); the program and
   its tasks run on psp. The processor refuses to go below the end of the one
   in use: the M33 has a register for it, psplim, and the others a memory
   protection unit, which keeps the last 256 bytes of a stack from being
   touched (w_board_guard). A chip that was built without one has no such
   check. Priorities: `svc` has the lowest, so everything can interrupt the
   calls, the clock's tick above all.

   RISC-V is simpler: every trap comes to one place (w_trap_entry), which
   goes to the handlers' stack, and mscratch says where that is: 0 while it
   is in use. A call goes on as a function of the task that made it, so
   interrupts come during one. The clock counts by itself, and its interrupt
   only ends a `wfi`. The guards are the first two regions of the physical
   memory protection.

   What is different from board to board, at the end of this file: board_init,
   the console, the random numbers and board_exit; on RISC-V also where the
   clock is and who passes interrupts on. LIMEN_BOARD_HOST: a program
   on a computer has them, an emulator or a debugger. LIMEN_BOARD_RP2350 and
   _RP2040: those chips' own. Neither: a board that limen.toml describes, by
   the numbers in LIMEN_BOARD_SETUP, _SEND, _RECEIVE and _RANDOM. */
#include <errno.h>
#include <elf.h>
#include <fcntl.h>
#include <link.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <time.h>

#define REG(at) (*(volatile uint32_t *)(uintptr_t)(at))
#ifdef __riscv
#define CSR(name) ({ uint32_t v_; __asm__ volatile("csrr %0, " name : "=r"(v_) : : "memory"); v_; })
#define CSRW(name, v) __asm__ volatile("csrw " name ", %0" : : "r"(v) : "memory")
#define CSRS(name, v) __asm__ volatile("csrs " name ", %0" : : "r"(v) : "memory")
#define CSRC(name, v) __asm__ volatile("csrc " name ", %0" : : "r"(v) : "memory")
#define IRQ_OFF() CSRC("mstatus", 8)
#else
#define IRQ_OFF() __asm__ volatile("cpsid i" : : : "memory")
#endif

/* the linker script's */
extern char __data_load[], __data_start[], __data_end[], __bss_start[], __bss_end[];
extern char __flash_start[], __flash_end[], __unwind_start[], __unwind_end[];
extern char __heap_start[], __heap_end[], __stack_limit[], __stack_top[], __handler_limit[], __handler_top[];

static void board_init(void);
static void board_write(int fd, const char *p, size_t n);
static long board_read(char *p, size_t n);        /* waits for the first byte; 0 at the end */
static long board_random(unsigned char *p, size_t n);
static int64_t board_time(void);                  /* seconds since 1970, or since the start where the chip can't know */
__attribute__((noreturn)) static void board_exit(int code);

static void say(const char *s) { board_write(2, s, strlen(s)); }
static void say_hex(uint32_t v) {
  char t[11] = "0x00000000";
  for (int i = 9; i > 1; i--, v >>= 4) t[i] = "0123456789abcdef"[v & 15];
  say(t);
}

/* What is one operation for a task is one for an interrupt too: these
   processors have no instruction for 64 bits at once, the M0+ has none for any
   number of them, and the compiler's own way is a lock, which a handler would
   wait for forever. */
#ifdef __riscv
static inline uint32_t mask(void) { uint32_t m; __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(m) : : "memory"); return m & 8; }
static inline void unmask(uint32_t m) { CSRS("mstatus", m); }
#else
static inline uint32_t mask(void) { uint32_t m; __asm__ volatile("mrs %0, primask\n\tcpsid i" : "=r"(m) : : "memory"); return m; }
static inline void unmask(uint32_t m) { __asm__ volatile("msr primask, %0" : : "r"(m) : "memory"); }
#endif
#define ATOMIC(T, n, name, params, body) __attribute__((used)) T name##_##n params __asm__("__atomic_" #name "_" #n); T name##_##n params { uint32_t m = mask(); T old = *p; body; unmask(m); return old; }
#define ATOMICS(T, n) \
  ATOMIC(T, n, load, (volatile T *p, int o), (void)o) \
  ATOMIC(T, n, exchange, (volatile T *p, T v, int o), (void)o; *p = v) \
  ATOMIC(T, n, fetch_add, (volatile T *p, T v, int o), (void)o; *p = old + v) \
  ATOMIC(T, n, fetch_sub, (volatile T *p, T v, int o), (void)o; *p = old - v) \
  ATOMIC(T, n, fetch_and, (volatile T *p, T v, int o), (void)o; *p = old & v) \
  ATOMIC(T, n, fetch_or, (volatile T *p, T v, int o), (void)o; *p = old | v) \
  ATOMIC(T, n, fetch_xor, (volatile T *p, T v, int o), (void)o; *p = old ^ v) \
  __attribute__((used)) void store_##n(volatile T *p, T v, int o) __asm__("__atomic_store_" #n); \
  void store_##n(volatile T *p, T v, int o) { (void)o; uint32_t m = mask(); *p = v; unmask(m); } \
  __attribute__((used)) _Bool compare_##n(volatile T *p, T *was, T v, int o, int o2) __asm__("__atomic_compare_exchange_" #n); \
  _Bool compare_##n(volatile T *p, T *was, T v, int o, int o2) { \
    (void)o; (void)o2; \
    uint32_t m = mask(); \
    T old = *p; \
    _Bool same = old == *was; \
    if (same) *p = v; \
    unmask(m); \
    if (!same) *was = old; \
    return same; \
  }
ATOMICS(uint64_t, 8)
#if !defined(__riscv) && __ARM_ARCH < 7
ATOMICS(uint32_t, 4)
ATOMICS(uint16_t, 2)
ATOMICS(uint8_t, 1)
#endif
#ifndef __riscv
/* and by the names LLVM has for them where it takes the system to be Linux,
   whose own are in the kernel. It reads 64 bits with a compare and swap of
   what is there for the same, and that may be in flash: nothing is written
   that is there already. */
#define SYNC(T, n, name, v, params) __attribute__((used)) T sync_##name##_##n params __asm__("__sync_" #name "_" #n); T sync_##name##_##n params { uint32_t m = mask(); T old = *p, now = v; if (now != old) *p = now; unmask(m); return old; }
#define SYNCS(T, n) \
  SYNC(T, n, val_compare_and_swap, old == was ? v : old, (volatile T *p, T was, T v)) \
  SYNC(T, n, lock_test_and_set, v, (volatile T *p, T v)) \
  SYNC(T, n, fetch_and_add, old + v, (volatile T *p, T v)) \
  SYNC(T, n, fetch_and_sub, old - v, (volatile T *p, T v)) \
  SYNC(T, n, fetch_and_and, old & v, (volatile T *p, T v)) \
  SYNC(T, n, fetch_and_or, old | v, (volatile T *p, T v)) \
  SYNC(T, n, fetch_and_xor, old ^ v, (volatile T *p, T v))
SYNCS(uint64_t, 8)
#if __ARM_ARCH < 7
SYNCS(uint32_t, 4)
SYNCS(uint16_t, 2)
SYNCS(uint8_t, 1)
#endif
#endif

/* ---- the end of a stack ---- */

#ifdef __riscv
/* region 0 or 1: the first 256 bytes from `at` that begin at a multiple of 256 */
#define GUARD(at) (((uint32_t)(uintptr_t)(at) + 255 & ~255u) >> 2 | 31)
static int in_guard(uint32_t at) {
  return at - ((CSR("pmpaddr0") & ~31u) << 2) < 256 || at - ((CSR("pmpaddr1") & ~31u) << 2) < 256;
}
static void guards(void) {
  CSRW("pmpaddr0", GUARD(__stack_limit));
  CSRW("pmpaddr1", GUARD(__handler_limit));
#ifdef LIMEN_BOARD_RP2350
  /* no access: also for the program, which has all the rights there are */
  CSRW("pmpcfg0", 0x1818);
  CSRW("0xBD0", 3);        /* PMPCFGM0, this processor's own */
#else
  /* The same as the standard has it (Smepmp): locked, and mseccfg.RLB opens
     locks. QEMU 8 takes RLB to turn off what the locks are for too, unless
     MML is there, which wants to know from where a program may run: region 2,
     the 4 MB of flash. */
  CSRW("0x747", 4);
  CSRW("pmpaddr2", (uint32_t)(uintptr_t)__flash_start >> 2 | ((4u << 20) / 8 - 1));
  CSRW("pmpcfg0", 0x9D9898);
  CSRW("0x747", 5);
#endif
}
#elif __ARM_ARCH >= 8
#define SPLIM(name) "msr " name ", r0\n"
#else
#define SPLIM(name) ""
#define MPU 0xE000ED90
/* region n: the first 256 bytes from `at` that begin at a multiple of 256 */
static void guard(uint32_t n, uintptr_t at) {
  REG(MPU + 0xC) = ((uint32_t)at + 255 & ~255u) | 1u << 4 | n;
}
static void guards(void) {
  if (!(REG(MPU) >> 8 & 255)) return;
  for (uint32_t n = 0; n < 2; n++) {
    guard(n, (uintptr_t)(n ? __handler_limit : __stack_limit));
    REG(MPU + 0x10) = 1u << 28 | 7u << 1 | 1;   /* no access, no code, 2^(7+1) bytes, on */
  }
  REG(MPU + 0x4) = 1u << 2 | 1;                 /* on, but not in a hard fault; the rest of memory as without it */
  __asm__ volatile("dsb\n\tisb" : : : "memory");
}
#endif

/* ---- the clock ---- */

#ifdef __riscv
/* a register of 64 bits that counts LIMEN_BOARD_HZ times a second, and one
   whose interrupt is there once the first has reached it */
#ifdef LIMEN_BOARD_RP2350
#define MTIME 0xD00001B0
#define MTIMECMP 0xD00001B8
#else
#define MTIME 0x0200BFF8
#define MTIMECMP 0x02004000
#endif
static uint64_t ticks(void) {
  uint32_t lo, hi;
  do { hi = REG(MTIME + 4); lo = REG(MTIME); } while (hi != REG(MTIME + 4));
  return (uint64_t)hi << 32 | lo;
}
static int64_t start_time;
static int64_t mono_ns(void) {
  uint64_t t = ticks();
  return (int64_t)(t / LIMEN_BOARD_HZ * 1000000000 + t % LIMEN_BOARD_HZ * 1000000000 / LIMEN_BOARD_HZ);
}
/* Until an interrupt, or for a millisecond. With interrupts masked: one that
   is there ends the wfi all the same. */
void w_board_wfi(void) {
  uint64_t t = ticks() + LIMEN_BOARD_HZ / 1000;
  REG(MTIMECMP + 4) = ~0u;
  REG(MTIMECMP) = (uint32_t)t;
  REG(MTIMECMP + 4) = (uint32_t)(t >> 32);
  CSRS("mie", 1u << 7);
  __asm__ volatile("fence\n\twfi" : : : "memory");
  CSRC("mie", 1u << 7);
}
#else
/* SysTick, a thousand times a second */
static volatile uint32_t ticks_lo, ticks_hi;
void SysTick_Handler(void) { if (++ticks_lo == 0) ticks_hi++; }
static int64_t start_time;
static int64_t mono_ns(void) {
  uint32_t lo, hi, left;
  do {
    hi = ticks_hi; lo = ticks_lo;
    left = REG(0xE000E018);
  } while (lo != ticks_lo || hi != ticks_hi);
  uint32_t done = LIMEN_BOARD_HZ / 1000 - 1 - left;
  return (int64_t)((uint64_t)hi << 32 | lo) * 1000000 + (int64_t)((uint64_t)done * 1000000 / (LIMEN_BOARD_HZ / 1000));
}
#endif

/* ---- the calls ---- */

#ifndef __riscv   /* which has a register for it */
__attribute__((used)) static uint32_t thread_pointer;
#endif
#if !defined(__riscv) && __ARM_ARCH < 7
/* how musl asks for it, as src/runtime/armv6m has it; r1 to r3 are as before */
__attribute__((naked)) uint32_t __aeabi_read_tp(void) {
  __asm__ volatile("ldr r0, =thread_pointer\n\tldr r0, [r0]\n\tbx lr\n");
}
#endif
static long now(int clock, int64_t *s, int64_t *ns) {
  int64_t t = mono_ns();
  *s = t / 1000000000 + (clock == CLOCK_REALTIME ? start_time : 0);
  *ns = t % 1000000000;
  return 0;
}
static long nap(int clock, int until, int64_t s, int64_t ns) {
  if (ns < 0 || ns > 999999999 || s < 0) return -EINVAL;
  int64_t t = s > INT64_MAX / 1000000000 - 1 ? INT64_MAX : s * 1000000000 + ns;
  if (!until) t = t > INT64_MAX - mono_ns() ? INT64_MAX : t + mono_ns();
  else if (clock == CLOCK_REALTIME) t -= start_time * 1000000000;
#ifdef __riscv
  while (mono_ns() < t) { uint32_t m = mask(); w_board_wfi(); unmask(m); }
#else
  while (mono_ns() < t) __asm__ volatile("wfi");   /* the next tick, at the latest */
#endif
  return 0;
}
/* The only file there is: the random bytes. */
#define FD_RANDOM 3
static long open_file(const char *path) { return strcmp(path, "/dev/urandom") == 0 ? FD_RANDOM : -ENOENT; }

#ifdef SYS_futex
#define W_FUTEX SYS_futex
#else
#define W_FUTEX SYS_futex_time64
#endif
/* call number nr, whose first arguments are at f */
long w_svc_call(uint32_t *f, uint32_t nr) {
  uint32_t a = f[0], b = f[1], c = f[2], d = f[3];
  switch (nr) {
  case SYS_write:
    if (a != 1 && a != 2) return -EBADF;
    board_write((int)a, (const char *)b, c);
    return (long)c;
  case SYS_writev: {
    if (a != 1 && a != 2) return -EBADF;
    const struct iovec *v = (const struct iovec *)b;
    long n = 0;
    for (uint32_t i = 0; i < c; i++) if (v[i].iov_len) { board_write((int)a, v[i].iov_base, v[i].iov_len); n += (long)v[i].iov_len; }
    return n;
  }
  case SYS_read: return a == 0 ? board_read((char *)b, c) : a == FD_RANDOM ? board_random((unsigned char *)b, c) : -EBADF;
  case SYS_readv: {   /* what fread does */
    if (a != 0 && a != FD_RANDOM) return -EBADF;
    const struct iovec *v = (const struct iovec *)b;
    for (uint32_t i = 0; i < c; i++) if (v[i].iov_len) return a == 0 ? board_read(v[i].iov_base, v[i].iov_len) : board_random(v[i].iov_base, v[i].iov_len);
    return 0;
  }
#ifndef __riscv   /* a newer kernel's, which has only the calls with 64-bit times */
  case SYS_open: return open_file((const char *)a);
#endif
  case SYS_openat: return open_file((const char *)b);
  case SYS_close: return 0;
  case SYS_ioctl: return a <= 2 ? 0 : -ENOTTY;   /* the console is a terminal, so stdout goes out a line at a time */
  case SYS_getrandom: return board_random((unsigned char *)a, b);
  case SYS_exit: case SYS_exit_group: board_exit((int)a);
#ifndef __riscv
  case SYS_clock_gettime32: {
    int64_t s, ns; now((int)a, &s, &ns);
    ((int32_t *)b)[0] = (int32_t)s; ((int32_t *)b)[1] = (int32_t)ns;
    return 0;
  }
  case SYS_gettimeofday_time32: {
    int64_t s, ns; now(CLOCK_REALTIME, &s, &ns);
    if (a) { ((int32_t *)a)[0] = (int32_t)s; ((int32_t *)a)[1] = (int32_t)(ns / 1000); }
    return 0;
  }
  case SYS_nanosleep: return nap(CLOCK_MONOTONIC, 0, ((const int32_t *)a)[0], ((const int32_t *)a)[1]);
  case SYS_clock_nanosleep_time32: return nap((int)a, (int)b, ((const int32_t *)c)[0], ((const int32_t *)c)[1]);
  case 0xf0005: thread_pointer = a; return 0;     /* __ARM_NR_set_tls */
#endif
  case SYS_clock_gettime64: return now((int)a, (int64_t *)b, (int64_t *)b + 1);
  case SYS_clock_nanosleep_time64: return nap((int)a, (int)b, ((const int64_t *)c)[0], (int32_t)((const int64_t *)c)[1]);
  case SYS_set_tid_address: case SYS_getpid: case SYS_gettid: return 1;
  case SYS_rt_sigaction: case SYS_rt_sigprocmask: case W_FUTEX: case SYS_membarrier: return 0;
  case SYS_tkill: case SYS_kill: case SYS_tgkill: say("panic: aborted\n"); board_exit(134);
  }
  (void)d;
  return -ENOSYS;
}
#ifdef __riscv
/* Where a task goes on after an `ecall`: w_trap made room on its stack for 20
   words, the last with where to go back to. All is as it was then but a0,
   the call's result. */
__attribute__((naked)) void w_call_entry(void) {
  __asm__ volatile(
    "sw a0, 0(sp)\n sw a1, 4(sp)\n sw a2, 8(sp)\n sw a3, 12(sp)\n"
    "sw a4, 16(sp)\n sw a5, 20(sp)\n sw a6, 24(sp)\n sw a7, 28(sp)\n"
    "sw t0, 32(sp)\n sw t1, 36(sp)\n sw t2, 40(sp)\n sw t3, 44(sp)\n"
    "sw t4, 48(sp)\n sw t5, 52(sp)\n sw t6, 56(sp)\n sw ra, 60(sp)\n"
    "mv a0, sp\n"
    "mv a1, a7\n"
    "call w_svc_call\n"
    /* back with an mret, which needs no register for the address; what it
       says about interrupts is what was so before them being off for it */
    "csrrci t0, mstatus, 8\n"
    "andi t0, t0, 8\n"
    "slli t0, t0, 4\n"
    "li t1, 0x80\n"
    "csrc mstatus, t1\n"
    "li t1, 0x1800\n"
    "or t0, t0, t1\n"
    "csrs mstatus, t0\n"
    "lw t0, 76(sp)\n"
    "csrw mepc, t0\n"
    "lw a1, 4(sp)\n lw a2, 8(sp)\n lw a3, 12(sp)\n"
    "lw a4, 16(sp)\n lw a5, 20(sp)\n lw a6, 24(sp)\n lw a7, 28(sp)\n"
    "lw t0, 32(sp)\n lw t1, 36(sp)\n lw t2, 40(sp)\n lw t3, 44(sp)\n"
    "lw t4, 48(sp)\n lw t5, 52(sp)\n lw t6, 56(sp)\n lw ra, 60(sp)\n"
    "addi sp, sp, 80\n"
    "mret\n");
}
#else
/* The call's number is in r7 and its first arguments in the frame the
   processor pushed, where the result goes as well. */
__attribute__((naked)) void SVC_Handler(void) {
  __asm__ volatile(
    "mrs r0, psp\n"
    "mov r1, r7\n"
    "push {r0, lr}\n"
    "bl w_svc_call\n"
    "pop {r1, r2}\n"
    "mov lr, r2\n"
    "str r0, [r1]\n"
    "bx lr\n");
}
#endif

/* ---- faults ---- */

#ifdef __riscv
int w_handler_now;   /* the interrupt whose handler runs, and one, or 0 */
/* One in a trap comes here at once, on the handlers' stack from its start. */
__attribute__((noreturn, used)) static void w_fault(uint32_t why, uint32_t pc) {
  uint32_t at = CSR("mtval");
  if ((why == 5 || why == 7) && in_guard(at)) say("panic: stack overflow");
  else {
    say("panic: the processor stopped the program (cause ");
    say_hex(why);
    if (why >= 4 && why <= 7) { say(", address "); say_hex(at); }
    say(", at ");
    say_hex(pc);
    say(")");
  }
  say(w_handler_now ? ", in an interrupt's handler\n" : "\n");
  board_exit(1);
}
#elif __ARM_ARCH < 7
/* There is one fault for everything, and nothing says why. When it was a push
   in the guard, the stack ends in it or within what an exception pushes. */
__attribute__((used)) static void w_fault(uint32_t *f, uint32_t ret) {
  int main = ret & 8;
  uintptr_t limit = (uintptr_t)(main ? __stack_limit : __handler_limit);
  if (main && REG(MPU) >> 8 & 255) { REG(MPU + 0x8) = 0; limit = REG(MPU + 0xC) & ~255u; }
  if ((uintptr_t)f < (limit + 255 & ~255u) + 256) say("panic: stack overflow");
  else {
    say("panic: the processor stopped the program (at ");
    say_hex(f[6]);
    say(")");
  }
  say(main ? "\n" : ", in an interrupt's handler\n");
  board_exit(1);
}
__attribute__((naked)) void Fault_Handler(void) {
  __asm__ volatile(
    "mov r1, lr\n"
    "movs r0, #4\n"
    "tst r0, r1\n"
    "beq 1f\n"
    "mrs r0, psp\n"
    "b 2f\n"
    "1: mrs r0, msp\n"
    "2: ldr r2, =w_fault\n"
    "bx r2\n");
}
#else
#define CFSR 0xE000ED28
#if __ARM_ARCH >= 8
#define STACK_OVER(why) ((why) & 1u << 20)   /* a push below psplim */
#else
/* a push in the guard while an exception began, which says no address, or a
   load or a store there */
static int in_guard(uint32_t at) {
  for (uint32_t n = 0; n < 2; n++) {
    REG(MPU + 0x8) = n;
    if (REG(MPU) >> 8 & 255 && at - (REG(MPU + 0xC) & ~255u) < 256) return 1;
  }
  return 0;
}
#define STACK_OVER(why) ((why) & (1u << 4 | 1u << 5) || ((why) & 1u << 7 && in_guard(REG(0xE000ED34))))
#endif
#define NOCP (1u << 19)
/* musl reads its thread pointer from a register the larger Arm processors
   have and these do not: do that instruction for it. It is rare: the
   runtime's own variables are ordinary ones here (limen_rt.h). */
static int thread_pointer_read(uint32_t *f, uint32_t *high) {
  const uint16_t *pc = (const uint16_t *)f[6];
  if (pc[0] != 0xEE1D || (pc[1] & 0x0FFF) != 0x0F70) return 0;
  uint32_t r = pc[1] >> 12;
  if (r < 4) f[r] = thread_pointer;
  else if (r == 12) f[4] = thread_pointer;
  else if (r == 14) f[5] = thread_pointer;
  else if (r < 12) high[r - 4] = thread_pointer;
  else return 0;
  f[6] += 4;
  return 1;
}
void w_fault(uint32_t *f, uint32_t *high, uint32_t ret) {
  uint32_t why = REG(CFSR);
  REG(CFSR) = why;
  if ((why & NOCP) && thread_pointer_read(f, high)) return;
  if (STACK_OVER(why)) {
    say(ret & 8 ? "panic: stack overflow\n" : "panic: stack overflow, in an interrupt's handler\n");
    board_exit(1);
  }
  say("panic: the processor stopped the program (fault status ");
  say_hex(why);
  if (why & 0x8000) { say(", address "); say_hex(REG(0xE000ED38)); }
  else if (why & 0x80) { say(", address "); say_hex(REG(0xE000ED34)); }
  if (ret & 4) { say(", at "); say_hex(f[6]); }
  say(ret & 8 ? ")\n" : "), in an interrupt's handler\n");
  board_exit(1);
}
__attribute__((naked)) void Fault_Handler(void) {
  __asm__ volatile(
    "movs r0, #0\n"          /* a handler that ran out of stack: there is a little below it, for the message */
    SPLIM("msplim")
    "tst lr, #4\n"
    "ite eq\n"
    "mrseq r0, msp\n"
    "mrsne r0, psp\n"
    "push {r4-r11}\n"
    "mov r1, sp\n"
    "mov r2, lr\n"
    "push {r2, r3}\n"
    "bl w_fault\n"
    "pop {r2, r3}\n"
    "mov lr, r2\n"
    "pop {r4-r11}\n"
    "ldr r0, =__handler_limit\n"
    SPLIM("msplim")
    "bx lr\n");
}
#endif
#ifndef __riscv
void Unexpected_Handler(void) { say("panic: an exception nothing handles\n"); board_exit(1); }
#endif

/* ---- interrupts ---- */

void w_irq_came(uint32_t n);
#ifdef __riscv
static int exception(void) { return w_handler_now; }
#else
static uint32_t exception(void) { uint32_t n; __asm__ volatile("mrs %0, ipsr" : "=r"(n)); return n; }
#endif
/* A panic in one ends the program: there is no task it belongs to. */
__attribute__((noreturn)) void w_handler_panic(const char *msg, const char *where) {
  say("panic: "); say(msg); say(", in an interrupt's handler\n  --> "); say(where); say("\n");
  board_exit(1);
}
/* What a handler takes and gives back while it runs, a closure it passes on
   above all: the heap may be half changed. The last taken goes first. */
static uint64_t spare[64];
static uint32_t spare_used, spare_live;   /* in words of 8 bytes, each block with one before it that has its size; and blocks */
static void *spare_take(size_t n) {
  uint32_t k = (uint32_t)((n + 7) / 8) + 1;
  if (n > sizeof spare || k > 64 - spare_used) w_handler_panic("out of memory", "a handler has 512 bytes");
  spare[spare_used] = k;
  void *p = &spare[spare_used + 1];
  spare_used += k;
  spare_live++;
  return p;
}
static int is_spare(void *p) { return (uint64_t *)p >= spare && (uint64_t *)p < spare + 64; }
static void spare_give(void *p) {
  uint64_t *b = (uint64_t *)p - 1;
  if (--spare_live == 0) spare_used = 0;
  else if (b + *b == spare + spare_used) spare_used -= (uint32_t)*b;
}
/* none runs inside another: they have one priority */
#ifndef __riscv
void Irq_Handler(void) {
  spare_used = spare_live = 0;
  w_irq_came(exception() - 16);
}
#else
static void came(uint32_t n) {
  spare_used = spare_live = 0;
  w_handler_now = (int)n + 1;
  w_irq_came(n);
  w_handler_now = 0;
}
#ifdef LIMEN_BOARD_RP2350
/* Xh3irq, which is this processor's own: arrays of a bit for each interrupt,
   16 at a time (MEIEA, those that are on; MEIFA, those a program has made
   come, until they do), and the next one there is (MEINEXT). */
void w_board_irq(uint32_t what, uint32_t n) {
  uint32_t bit = 1u << (16 + n % 16) | n / 16;
  if (what == 0) CSRS("0xBE0", bit);
  else if (what == 1) CSRC("0xBE0", bit);
  else CSRS("0xBE2", bit);
}
static void irqs_init(void) {}
static void irqs_came(void) {
  for (uint32_t next; !((next = CSR("0xBE4")) >> 31);) came(next >> 2 & 511);
}
#else
/* The PLIC most RISC-V machines have. It has a priority for each interrupt, and
   0 turns one off: its other switch loses one that is off when its handler
   ends. A program cannot make one come, so that is done here, with the
   interrupt processors have to call each other. */
#define PLIC 0x0C000000
#define MSIP 0x02000000
static uint32_t raised[(LIMEN_BOARD_IRQS + 31) / 32];
void w_board_irq(uint32_t what, uint32_t n) {
  if (what == 2) raised[n / 32] |= 1u << n % 32;
  else REG(PLIC + 4 * n) = what == 0;
  if (REG(PLIC + 4 * n) && raised[n / 32] >> n % 32 & 1) REG(MSIP) = 1;
}
static void irqs_init(void) {
  for (uint32_t n = 1; n < LIMEN_BOARD_IRQS; n++) REG(PLIC + 4 * n) = 0;
  for (uint32_t k = 0; k * 32 < LIMEN_BOARD_IRQS; k++) REG(PLIC + 0x2000 + 4 * k) = ~0u;
  REG(PLIC + 0x200000) = 0;
}
static void irqs_came(void) {
  for (uint32_t n; (n = REG(PLIC + 0x200004));) { came(n); REG(PLIC + 0x200004) = n; }
  if (!REG(MSIP)) return;
  REG(MSIP) = 0;
  for (uint32_t n = 0; n < LIMEN_BOARD_IRQS; n++)
    if (raised[n / 32] >> n % 32 & 1 && REG(PLIC + 4 * n)) { raised[n / 32] &= ~(1u << n % 32); came(n); }
}
#endif
/* What w_trap_entry pushed: ra, t0 to t6 and a0 to a7, then the stack pointer
   and the address that the task goes on with. */
void w_trap(uint32_t *f, uint32_t why) {
  if (why >> 31) irqs_came();
  else if (why == 11) {
    f[16] -= 80;
    ((uint32_t *)f[16])[19] = f[17] + 4;
    f[17] = (uint32_t)(uintptr_t)w_call_entry;
  }
  else w_fault(why, f[17]);
}
__attribute__((naked, aligned(4))) void w_trap_entry(void) {
  __asm__ volatile(
    "csrrw sp, mscratch, sp\n"
    "beqz sp, 1f\n"
    "addi sp, sp, -80\n"
    "sw ra, 0(sp)\n sw t0, 4(sp)\n sw t1, 8(sp)\n sw t2, 12(sp)\n"
    "sw t3, 16(sp)\n sw t4, 20(sp)\n sw t5, 24(sp)\n sw t6, 28(sp)\n"
    "sw a0, 32(sp)\n sw a1, 36(sp)\n sw a2, 40(sp)\n sw a3, 44(sp)\n"
    "sw a4, 48(sp)\n sw a5, 52(sp)\n sw a6, 56(sp)\n sw a7, 60(sp)\n"
    "csrrw t0, mscratch, zero\n"
    "sw t0, 64(sp)\n"
    "csrr t0, mepc\n"
    "sw t0, 68(sp)\n"
    "mv a0, sp\n"
    "csrr a1, mcause\n"
    "call w_trap\n"
    "lw t0, 68(sp)\n"
    "csrw mepc, t0\n"
    "addi t0, sp, 80\n"
    "csrw mscratch, t0\n"
    "lw ra, 0(sp)\n lw t0, 4(sp)\n lw t1, 8(sp)\n lw t2, 12(sp)\n"
    "lw t3, 16(sp)\n lw t4, 20(sp)\n lw t5, 24(sp)\n lw t6, 28(sp)\n"
    "lw a0, 32(sp)\n lw a1, 36(sp)\n lw a2, 40(sp)\n lw a3, 44(sp)\n"
    "lw a4, 48(sp)\n lw a5, 52(sp)\n lw a6, 56(sp)\n lw a7, 60(sp)\n"
    "lw sp, 64(sp)\n"
    "mret\n"
    "1: la sp, __handler_top\n"
    "csrr a0, mcause\n"
    "csrr a1, mepc\n"
    "call w_fault\n");
}
#endif

/* ---- memory ----
   Blocks are multiples of 8 bytes, each with one word before it: its size,
   whether it is used, and whether the one before it is. A free block also
   has its size at its end, for the block after it, and its place in the list
   of its size. A size has a list of its own up to 256 bytes, and from there
   each power of two is split in four. The search takes the first block of the
   first list all of whose blocks are large enough, so both malloc and free
   take the same time whatever the heap holds. Freed neighbours become one. */

typedef struct Block { uint32_t head; struct Block *next, *prev; } Block;
#define USED 1u
#define PREV_USED 2u
#define SIZE(b) ((b)->head & ~7u)
#define AFTER(b) ((Block *)((char *)(b) + SIZE(b)))
#define LEAST 16u
#define LISTS (32 + 24 * 4)
static Block *lists[LISTS];
static uint32_t full[LISTS / 32];

/* the list a free block of n bytes is in */
static uint32_t list_of(uint32_t n) {
  if (n < 256) return n >> 3;
  uint32_t top = 31 - (uint32_t)__builtin_clz(n);
  return 32 + (top - 8) * 4 + (n >> (top - 2) & 3);
}
static void put(Block *b, uint32_t n) {
  uint32_t k = list_of(n);
  b->head = n | PREV_USED;   /* two free blocks are never neighbours */
  *(uint32_t *)((char *)b + n - 4) = n;
  AFTER(b)->head &= ~PREV_USED;
  b->prev = NULL; b->next = lists[k];
  if (b->next) b->next->prev = b;
  lists[k] = b;
  full[k / 32] |= 1u << k % 32;
}
static void take(Block *b) {
  uint32_t k = list_of(SIZE(b));
  if (b->next) b->next->prev = b->prev;
  if (b->prev) b->prev->next = b->next;
  else if (!(lists[k] = b->next)) full[k / 32] &= ~(1u << k % 32);
}
/* b, which is used and has all of n bytes, keeps the first `want` */
static void trim(Block *b, uint32_t n, uint32_t want) {
  if (n - want < LEAST) { b->head = n | USED | (b->head & PREV_USED); AFTER(b)->head |= PREV_USED; return; }
  b->head = want | USED | (b->head & PREV_USED);
  put(AFTER(b), n - want);
}
static void heap_init(void) {
  /* a block's word is 4 bytes before a multiple of 8 */
  uintptr_t from = ((uintptr_t)__heap_start + 11 & ~(uintptr_t)7) - 4, to = ((uintptr_t)__heap_end & ~(uintptr_t)7) - 4;
  ((Block *)to)->head = USED;
  put((Block *)from, (uint32_t)(to - from));
}
static uint32_t rounded(size_t n) { return n <= LEAST - 4 ? LEAST : ((uint32_t)n + 4 + 7) & ~7u; }
#define TOO_LARGE(n) ((n) > 0x7FFFFFF0u)

void *malloc(size_t n) {
  if (exception()) return spare_take(n);
  if (TOO_LARGE(n)) { errno = ENOMEM; return NULL; }
  uint32_t want = rounded(n), look = want;
  /* from the next list on, every block is large enough */
  if (look >= 256) look += (1u << (31 - __builtin_clz(look) - 2)) - 1;
  uint32_t k = list_of(look);
  for (uint32_t w = k / 32, bits = k < LISTS ? full[w] & ~0u << k % 32 : 0; w < LISTS / 32; bits = ++w < LISTS / 32 ? full[w] : 0)
    if (bits) {
      Block *b = lists[w * 32 + (uint32_t)__builtin_ctz(bits)];
      take(b);
      trim(b, SIZE(b), want);
      return (char *)b + 4;
    }
  /* nearly out: a block of its own list may still do */
  for (Block *b = lists[list_of(want)]; b; b = b->next)
    if (SIZE(b) >= want) { take(b); trim(b, SIZE(b), want); return (char *)b + 4; }
  errno = ENOMEM;
  return NULL;
}
void free(void *p) {
  if (!p) return;
  if (is_spare(p)) { spare_give(p); return; }
  Block *b = (Block *)((char *)p - 4), *a = AFTER(b);
  uint32_t n = SIZE(b);
  if (!(a->head & USED)) { take(a); n += SIZE(a); }
  if (!(b->head & PREV_USED)) {
    b = (Block *)((char *)b - ((uint32_t *)b)[-1]);
    take(b);
    n += SIZE(b);
  }
  put(b, n);
}
void *calloc(size_t n, size_t m) {
  size_t all;
  if (__builtin_mul_overflow(n, m, &all)) { errno = ENOMEM; return NULL; }
  void *p = malloc(all);
  return p ? memset(p, 0, all) : NULL;
}
size_t malloc_usable_size(void *p) { return p ? SIZE((Block *)((char *)p - 4)) - 4 : 0; }
void *realloc(void *p, size_t n) {
  if (!p) return malloc(n);
  if (is_spare(p)) {
    size_t had = (size_t)((uint64_t *)p)[-1] * 8 - 8;
    void *q = malloc(n);
    memcpy(q, p, had < n ? had : n);
    return q;
  }
  if (TOO_LARGE(n)) { errno = ENOMEM; return NULL; }
  Block *b = (Block *)((char *)p - 4), *a = AFTER(b);
  uint32_t have = SIZE(b), want = rounded(n);
  if (want > have && !(a->head & USED) && have + SIZE(a) >= want) { have += SIZE(a); take(a); }
  else if (want > have) {
    void *q = malloc(n);
    if (q) { memcpy(q, p, have - 4); free(p); }
    return q;
  }
  else if (have - want < LEAST) return p;
  else if (!(a->head & USED)) { have += SIZE(a); take(a); }
  trim(b, have, want);
  return p;
}
int posix_memalign(void **to, size_t align, size_t n) {
  if (align > 8) return EINVAL;
  return (*to = malloc(n)) ? 0 : ENOMEM;
}
void *aligned_alloc(size_t align, size_t n) { return align > 8 ? (errno = EINVAL, NULL) : malloc(n); }
void *memalign(size_t align, size_t n) { return aligned_alloc(align, n); }

/* ---- the start ---- */

extern int main(int, char **);
int __libc_start_main(int (*)(int, char **), int, char **, void (*)(void), void (*)(void), void (*)(void));

/* The program as the kernel would describe it: where its code is, and where
   the table is that says how to unwind each function (.ARM.exidx, and
   .eh_frame_hdr on RISC-V). */
#ifdef __riscv
#define UNWIND PT_GNU_EH_FRAME
#else
#define UNWIND PT_ARM_EXIDX
#endif
static Elf32_Phdr parts[2];
#define WORDS 48
static char *start_words[2 * WORDS + 16], *words[WORDS], *env[WORDS];
static int nwords, nenv;
/* What the program is started with: `limen build` gives it the words of
   LIMEN_BOARD_WORDS, and the board may have more (start_text). A word is
   what stands between spaces, and %20 in it is a character by its number.
   The board's are the environment (NAME=value), the program's name and then
   its arguments. */
static char *start_text(void);
static void split(char *p, int named) {
  int first = named;
  while (p && *p) {
    char *w = p, *to = p;
    for (; *p && *p != ' '; p++) {
      char c = *p;
      if (c == '%' && p[1] && p[2]) {
        int hi = p[1] <= '9' ? p[1] - '0' : (p[1] | 32) - 'a' + 10, lo = p[2] <= '9' ? p[2] - '0' : (p[2] | 32) - 'a' + 10;
        c = (char)(hi * 16 + lo);
        p += 2;
      }
      *to++ = c;
    }
    if (*p) p++;
    *to = 0;
    if (first && strchr(w, '=')) { if (nenv < WORDS) env[nenv++] = w; }
    else if (first) first = 0;
    else if (nwords < WORDS) words[nwords++] = w;
  }
}

__attribute__((noreturn, used)) static void start(void) {
  heap_init();
  parts[0] = (Elf32_Phdr){ .p_type = PT_LOAD, .p_vaddr = (uintptr_t)__flash_start, .p_memsz = (uint32_t)(__flash_end - __flash_start), .p_flags = PF_R | PF_X };
  parts[1] = (Elf32_Phdr){ .p_type = UNWIND, .p_vaddr = (uintptr_t)__unwind_start, .p_memsz = (uint32_t)(__unwind_end - __unwind_start), .p_flags = PF_R };
  /* argv, a NULL, the environment, a NULL, and what else a kernel says */
  static char built_in[] = LIMEN_BOARD_WORDS;
  words[nwords++] = "limen";
  split(built_in, 0);
  split(start_text(), 1);
  int n = 0;
  for (int i = 0; i < nwords; i++) start_words[n++] = words[i];
  start_words[n++] = NULL;
  for (int i = 0; i < nenv; i++) start_words[n++] = env[i];
  start_words[n++] = NULL;
  static uint32_t canary[4];
  board_random((unsigned char *)canary, sizeof canary);
  uint32_t aux[][2] = { { AT_PHDR, (uintptr_t)parts }, { AT_PHENT, sizeof parts[0] }, { AT_PHNUM, 2 }, { AT_PAGESZ, 4096 }, { AT_RANDOM, (uintptr_t)canary }, { AT_NULL, 0 } };
  memcpy(&start_words[n], aux, sizeof aux);
  __libc_start_main(main, nwords, start_words, NULL, NULL, NULL);
  board_exit(0);
}

/* What [board.NAME] in limen.toml has as `setup`: in order, a register gets
   a value (0), or has bits set (1) or cleared (2), or is waited for (3). */
static void setup(void) {
#ifdef LIMEN_BOARD_SETUP
  static const struct { uint32_t what, at, bits, is; } steps[] = { LIMEN_BOARD_SETUP };
  for (size_t i = 0; i < sizeof steps / sizeof *steps; i++) {
    uint32_t at = steps[i].at, bits = steps[i].bits;
    if (steps[i].what == 0) REG(at) = bits;
    else if (steps[i].what == 1) REG(at) |= bits;
    else if (steps[i].what == 2) REG(at) &= ~bits;
    else while ((REG(at) & bits) != steps[i].is) {}
  }
#endif
}

__attribute__((noreturn, used)) static void reset(void) {
  memcpy(__data_start, __data_load, (size_t)(__data_end - __data_start));
  memset(__bss_start, 0, (size_t)(__bss_end - __bss_start));
#ifdef __riscv
  CSRW("mscratch", __handler_top);
  guards();
  setup();
  board_init();
  irqs_init();
  CSRW("mie", 1u << 11 | 1u << 3);
  CSRS("mstatus", 8);
  start_time = board_time();
  start();
}
/* The first instruction in flash, where every RISC-V machine here starts.
   The hart that others wait for has number 0. */
__attribute__((section(".vectors"), used, naked, noreturn)) void Reset_Handler(void) {
  __asm__ volatile(
    "csrci mstatus, 8\n"
    "csrw mie, zero\n"
    "la t0, w_trap_entry\n"
    "csrw mtvec, t0\n"
    "la sp, __stack_top\n"
    "call %0\n"
    : : "i"(reset));
}
#else
  extern void (*const vectors[])(void);
  REG(0xE000ED08) = (uintptr_t)vectors;              /* VTOR */
#if __ARM_ARCH >= 7
  REG(0xE000ED24) |= 7u << 16;                       /* memory, bus and usage faults have handlers of their own */
  REG(0xE000ED14) |= 1u << 4;                        /* dividing by zero is a fault, not 0 */
#endif
  REG(0xE000ED1C) = 0xFFu << 24;                     /* svc: the lowest priority */
#if __ARM_ARCH < 8
  guards();
#endif
  setup();
  board_init();
  REG(0xE000E014) = LIMEN_BOARD_HZ / 1000 - 1;       /* SysTick: reload, value, on with its interrupt and the processor's clock */
  REG(0xE000E018) = 0;
  REG(0xE000E010) = 7;
  start_time = board_time();
  __asm__ volatile(
    "msr psp, %0\n"
    "mov r0, %1\n"
    SPLIM("psplim")
    "movs r0, #2\n"
    "msr control, r0\n"     /* thread code uses psp from here on */
    "isb\n"
    "bl %2\n"
    : : "r"(__stack_top), "r"(__stack_limit), "i"(start) : "r0", "lr");
  __builtin_unreachable();
}
/* No stack frame: msplim comes first, and the FPU before anything that may
   use it. */
__attribute__((naked, noreturn)) void Reset_Handler(void) {
  __asm__ volatile(
    "cpsid i\n"
    "ldr r0, =__handler_limit\n"
    SPLIM("msplim")
    "ldr r0, =__handler_top\n"
    "mov sp, r0\n"
#ifdef __ARM_FP
    "ldr r0, =0xE000ED88\n"       /* CPACR: the FPU, for everyone */
    "ldr r1, [r0]\n"
    "orr r1, r1, #0xF00000\n"
    "str r1, [r0]\n"
#endif
    "dsb\n"
    "isb\n"
    "cpsie i\n"
    "bl %0\n"
    : : "i"(reset));
}

__attribute__((section(".vectors"), used)) void (*const vectors[16 + LIMEN_BOARD_IRQS])(void) = {
  (void (*)(void))__handler_top, Reset_Handler,
  Fault_Handler, Fault_Handler, Fault_Handler, Fault_Handler, Fault_Handler, Fault_Handler,
  0, 0, 0, SVC_Handler, Unexpected_Handler, 0, Unexpected_Handler, SysTick_Handler,
  [16 ... 15 + LIMEN_BOARD_IRQS] = Irq_Handler,
};
#endif

/* ================ the boards ================ */

#if defined(LIMEN_BOARD_HOST)
/* ---- played by QEMU, or run by a debugger ----
   The console, the arguments and the exit status go through semihosting:
   `bkpt 0xab` asks the program that runs this one. */
#ifdef __riscv
/* (three instructions that make no sense together) */
static int semi(int op, const void *block) {
  register int a0 __asm__("a0") = op;
  register const void *a1 __asm__("a1") = block;
  __asm__ volatile(
    ".option push\n\t.option norvc\n\t.balign 16\n\t"
    "slli x0, x0, 0x1f\n\tebreak\n\tsrai x0, x0, 7\n\t"
    ".option pop" : "+r"(a0) : "r"(a1) : "memory");
  return a0;
}
#else
static int semi(int op, const void *block) {
  register int r0 __asm__("r0") = op;
  register const void *r1 __asm__("r1") = block;
  __asm__ volatile("bkpt 0xab" : "+r"(r0) : "r"(r1) : "memory");
  return r0;
}
#endif
static int semi_open(const char *name, uint32_t mode) {
  uint32_t b[3] = { (uintptr_t)name, mode, strlen(name) };
  return semi(0x01, b);
}
static int console[3], randoms;
static void board_init(void) {
  /* QEMU's own console, ":tt", has stdout and stderr in one, so its files first */
  static const struct { const char *name; uint32_t mode, tt; } files[3] = { { "/dev/stdin", 0, 0 }, { "/dev/stdout", 8, 4 }, { "/dev/stderr", 8, 8 } };
  for (int i = 0; i < 3; i++) {
    console[i] = semi_open(files[i].name, files[i].mode);
    if (console[i] < 0) console[i] = semi_open(":tt", files[i].tt);
  }
  randoms = semi_open("/dev/urandom", 1);
}
/* (QEMU opens a file to append to it and writes at its start all the same) */
static void board_write(int fd, const char *p, size_t n) {
  uint32_t b[3] = { (uint32_t)console[fd] }, end = (uint32_t)semi(0x0C, b);
  if ((int32_t)end > 0) { b[1] = end; semi(0x0A, b); }
  b[1] = (uintptr_t)p; b[2] = n;
  semi(0x05, b);
}
static long board_read(char *p, size_t n) {
  uint32_t b[3] = { (uint32_t)console[0], (uintptr_t)p, n };
  return (long)n - semi(0x06, b);
}
static long board_random(unsigned char *p, size_t n) {
  uint32_t b[3] = { (uint32_t)randoms, (uintptr_t)p, n };
  return randoms < 0 || semi(0x06, b) != 0 ? -EIO : (long)n;
}
static int64_t board_time(void) { return (uint32_t)semi(0x11, NULL); }
static char *start_text(void) {
  static char text[2048];
  uint32_t b[2] = { (uintptr_t)text, sizeof text };
  return semi(0x15, b) == 0 ? text : NULL;
}
__attribute__((noreturn)) static void board_exit(int code) {
  uint32_t b[2] = { 0x20026, (uint32_t)code };   /* the program ended */
  for (;;) semi(0x20, b);
}

#elif defined(LIMEN_BOARD_RP2350) || defined(LIMEN_BOARD_RP2040)
/* ---- the RP2350, on a Raspberry Pi Pico 2, and the RP2040, on a Pico ----
   The console is UART0 at 115200 baud: GPIO 0 (pin 1) sends and GPIO 1
   (pin 2) receives. The addresses and bits are those of the chips' SVDs. */
#define SET(at, bits) (REG((at) + 0x2000) = (bits))     /* each register again, to set bits in it... */
#define CLEAR(at, bits) (REG((at) + 0x3000) = (bits))   /* ...and to clear them */
#ifdef LIMEN_BOARD_RP2350
#define RESETS 0x40020000
#define CLOCKS 0x40010000
#define XOSC 0x40048000
#define PLL 0x40050000
#define UART 0x40070000
#define PINS 0x40028000
#define PADS 0x40038000
#define TRNG 0x400F0000
#define RESET_PLL (1u << 14)
#define RESET_USED (1u << 6 | 1u << 9 | 1u << 26 | 1u << 25)   /* IO_BANK0, PADS_BANK0, UART0, TRNG */
#define PLL_DIV (5u << 16 | 2u << 12)               /* 12 MHz x 125 / 5 / 2 = 150 MHz */

/* What the chip's own start-up code looks for in the first 4 KB of flash to
   know that this is a program, for this chip's Arm cores or its RISC-V ones:
   an "image definition" of the smallest kind (RP2350 datasheet, 5.9.5). */
#ifdef __riscv
#define IMAGE_TYPE 0x11010142
#else
#define IMAGE_TYPE 0x10210142
#endif
__attribute__((section(".image_def"), used)) const uint32_t image_def[5] = {
  0xFFFFDED3, IMAGE_TYPE, 0x000001FF, 0x00000000, 0xAB123579,
};
#else
#define RESETS 0x4000C000
#define CLOCKS 0x40008000
#define XOSC 0x40024000
#define PLL 0x40028000
#define UART 0x40034000
#define PINS 0x40014000
#define PADS 0x4001C000
#define ROSC 0x40060000
#define RESET_PLL (1u << 12)
#define RESET_USED (1u << 5 | 1u << 8 | 1u << 22)   /* IO_BANK0, PADS_BANK0, UART0 */
#define PLL_DIV (6u << 16 | 2u << 12)               /* 12 MHz x 125 / 6 / 2 = 125 MHz */

/* The chip's own start-up code copies the first 256 bytes of flash to RAM and
   runs them, if the last 4 are the CRC-32 of the others (RP2040 datasheet,
   2.8.1.3.1). They set up how the flash is read as memory: with the command
   every flash chip has (03h, a serial read), at a quarter of the clock. Then
   they start the program, from its vectors:

     push {lr}                    // 0, but when called to do only this
     ldr r3, =0x18000000          // XIP_SSI
     movs r0, #0
     str r0, [r3, #0x08]          // SSIENR: off, to change it
     movs r1, #4
     str r1, [r3, #0x14]          // BAUDR
     ldr r1, =0x001F0300          // 32 bits at a time, each read a command
     str r1, [r3, #0x00]          // CTRLR0
     str r0, [r3, #0x04]          // CTRLR1: one of them
     ldr r1, =0x03000218          // command 03h of 8 bits, address of 24
     movs r2, #0xF4
     str r1, [r3, r2]             // SPI_CTRLR0
     movs r1, #1
     str r1, [r3, #0x08]
     pop {r0}
     cmp r0, #0
     beq 1f
     bx r0
     1: ldr r0, =0x10000100
     ldr r1, =0xE000ED08          // VTOR
     str r0, [r1]
     ldmia r0, {r0, r1}
     msr msp, r0
     bx r1 */
__attribute__((section(".boot2"), used)) const uint32_t boot2[64] = {
  0x4B0CB500, 0x60982000, 0x61592104, 0x6019490A, 0x490A6058, 0x509922F4, 0x60992101, 0x2800BC01, 0x4700D000,
  0x49074806, 0xC8036008, 0x8808F380, 0x00004708, 0x18000000, 0x001F0300, 0x03000218, 0x10000100, 0xE000ED08,
  [63] = 0x13CE94D9,
};
#endif

static void out_of_reset(uint32_t bits) {
  CLEAR(RESETS, bits);
  while (~REG(RESETS + 0x8) & bits) {}
}
static void board_init(void) {
  /* the crystal, 12 MHz, instead of the oscillator the chip starts on */
  REG(XOSC + 0x0C) = 47 * 64;                       /* how long it gets to settle: about 64 ms */
  REG(XOSC) = 0xAA0;
  SET(XOSC, 0xFABu << 12);
  while (!(REG(XOSC + 0x4) & 1u << 31)) {}
  REG(CLOCKS + 0x30) = 2;                           /* clk_ref: the crystal */
  while (!(REG(CLOCKS + 0x38) & 1u << 2)) {}
  CLEAR(CLOCKS + 0x3C, 1);                          /* clk_sys: clk_ref, while the PLL changes */
  while (!(REG(CLOCKS + 0x44) & 1)) {}
  SET(RESETS, RESET_PLL);
  out_of_reset(RESET_PLL);
  REG(PLL) = 1;
  REG(PLL + 0x8) = 125;
  CLEAR(PLL + 0x4, 1u << 0 | 1u << 5);
  while (!(REG(PLL) & 1u << 31)) {}
  REG(PLL + 0xC) = PLL_DIV;
  CLEAR(PLL + 0x4, 1u << 3);
  REG(CLOCKS + 0x3C) = 0;                           /* clk_sys: the PLL */
  SET(CLOCKS + 0x3C, 1);
  while (!(REG(CLOCKS + 0x44) & 2)) {}
  REG(CLOCKS + 0x48) = 1u << 11;                    /* clk_peri: clk_sys */
  out_of_reset(RESET_USED);
  REG(UART + 0x24) = LIMEN_BOARD_HZ / (16 * 115200);
  REG(UART + 0x28) = (LIMEN_BOARD_HZ % (16 * 115200) * 64 + 8 * 115200) / (16 * 115200);
  REG(UART + 0x2C) = 3u << 5 | 1u << 4;             /* 8 bits, with the FIFOs */
  REG(UART + 0x30) = 1u << 9 | 1u << 8 | 1u;
  for (int pin = 0; pin < 2; pin++) {
    REG(PINS + 4 + 8 * pin) = 2;                  /* the pin's function: UART0 */
    REG(PADS + 4 + 4 * pin) = 1u << 6 | 1u << 4 | (pin ? 1u << 3 : 0) | 1u << 1;   /* connected, input on, and a pull-up for what is received */
  }
#ifdef __riscv
  REG(0xD00001A4) = 0;                              /* the clock: from 0, with every cycle of clk_sys */
  REG(MTIME) = 0; REG(MTIME + 4) = 0;
  REG(0xD00001A4) = 3;
#endif
}
static void uart_put(char c) {
  while (REG(UART + 0x18) & 1u << 5) {}
  REG(UART) = (uint8_t)c;
}
static void board_write(int fd, const char *p, size_t n) {
  (void)fd;
  for (size_t i = 0; i < n; i++) { if (p[i] == '\n') uart_put('\r'); uart_put(p[i]); }
}
static long board_read(char *p, size_t n) {
  size_t k = 0;
  while (k < n) {
    if (REG(UART + 0x18) & 1u << 4) { if (k) break; continue; }
    char c = (char)REG(UART);
    if (c == '\r') c = '\n';   /* what a terminal's Enter key sends */
    p[k++] = c;
    if (c == '\n') break;
  }
  return (long)k;
}
#ifdef LIMEN_BOARD_RP2350
/* the chip's random number generator: 192 bits at a time */
static long board_random(unsigned char *p, size_t n) {
  size_t k = 0;
  while (k < n) {
    REG(TRNG + 0x140) = 1;             /* reset it, or an error would stop it for good */
    (void)REG(TRNG + 0x140);
    do REG(TRNG + 0x130) = 1000; while (REG(TRNG + 0x130) != 1000);   /* cycles between samples: written until it is out of reset */
    REG(TRNG + 0x12C) = 1;
    while (!(REG(TRNG + 0x104) & 15)) {}
    if (!(REG(TRNG + 0x110) & 1)) continue;   /* its own tests refused the sample */
    for (int i = 0; i < 6 && k < n; i++) {
      uint32_t v = REG(TRNG + 0x114 + 4 * i);
      for (int j = 0; j < 4 && k < n; j++, v >>= 8) p[k++] = (unsigned char)v;
    }
  }
  REG(TRNG + 0x12C) = 0;
  return (long)n;
}
#else
/* The chip has no generator, but a bit that follows the ring oscillator, which
   no other clock is in step with. Two in a row that differ give one, the
   first, so that it is as often 0 as 1; and each byte is made of 32. */
static long board_random(unsigned char *p, size_t n) {
  for (size_t k = 0; k < n; k++) {
    uint32_t v = 0;
    for (int got = 0; got < 32;) {
      uint32_t a = REG(ROSC + 0x1C) & 1;
      for (volatile int i = 0; i < 5; i++) {}
      uint32_t b = REG(ROSC + 0x1C) & 1;
      for (volatile int i = 0; i < 5; i++) {}
      if (a != b) { v = (v << 1 | v >> 31) ^ a; got++; }
    }
    p[k] = (unsigned char)(v ^ v >> 8 ^ v >> 16 ^ v >> 24);
  }
  return (long)n;
}
#endif
static int64_t board_time(void) { return 0; }
static char *start_text(void) { return NULL; }
/* Nothing is left to run: wait for the reset button, after the last byte. */
__attribute__((noreturn)) static void board_exit(int code) {
  (void)code;
  while (REG(UART + 0x18) & 1u << 3) {}
  IRQ_OFF();
  for (;;) __asm__ volatile("wfi");
}
#else
/* ---- a board that limen.toml describes ---- */
/* a register at a multiple of 4 is a word, and any other a byte */
static inline uint32_t in(uint32_t at) { return at % 4 ? *(volatile uint8_t *)(uintptr_t)at : REG(at); }
static inline void out(uint32_t at, uint8_t v) { if (at % 4) *(volatile uint8_t *)(uintptr_t)at = v; else REG(at) = v; }
#define READY(port) ((in(port##_STATUS) & port##_MASK) == port##_IS)
static void board_init(void) {}
#ifdef LIMEN_BOARD_SEND
static void send(char c) {
  while (!READY(LIMEN_BOARD_SEND)) {}
  out(LIMEN_BOARD_SEND, (uint8_t)c);
}
static void board_write(int fd, const char *p, size_t n) {
  (void)fd;
  for (size_t i = 0; i < n; i++) { if (p[i] == '\n') send('\r'); send(p[i]); }
}
static long board_read(char *p, size_t n) {
  size_t k = 0;
  while (k < n) {
    if (!READY(LIMEN_BOARD_RECEIVE)) { if (k) break; continue; }
    char c = (char)in(LIMEN_BOARD_RECEIVE);
    if (c == '\r') c = '\n';   /* what a terminal's Enter key sends */
    p[k++] = c;
    if (c == '\n') break;
  }
  return (long)k;
}
#else
static void board_write(int fd, const char *p, size_t n) { (void)fd; (void)p; (void)n; }
static long board_read(char *p, size_t n) { (void)p; (void)n; return 0; }
#endif
#ifdef LIMEN_BOARD_RANDOM
static long board_random(unsigned char *p, size_t n) {
  for (size_t k = 0; k < n;) {
    while (!READY(LIMEN_BOARD_RANDOM)) {}
    uint32_t v = in(LIMEN_BOARD_RANDOM);
    for (int j = 0; j < (LIMEN_BOARD_RANDOM % 4 ? 1 : 4) && k < n; j++, v >>= 8) p[k++] = (unsigned char)v;
  }
  return (long)n;
}
#else
static long board_random(unsigned char *p, size_t n) { (void)p; (void)n; return -ENOSYS; }   /* what needs some makes do with the clock (w_seed_hash) */
#endif
static int64_t board_time(void) { return 0; }
static char *start_text(void) { return NULL; }
/* Nothing is left to run. What was written last is on its way out: a tenth
   of a second is enough at any speed a console has. */
__attribute__((noreturn)) static void board_exit(int code) {
  (void)code;
  for (volatile uint32_t i = 0; i < LIMEN_BOARD_HZ / 80; i++) {}
  IRQ_OFF();
  for (;;) __asm__ volatile("wfi");
}
#endif
