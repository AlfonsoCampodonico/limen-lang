# Zig's library directory for an Arm Cortex-M0+ (armv6-M), which the musl and
# the compiler_rt in it are not written for: they use instructions that the
# larger Cortex-M processors have and this one has not. native.lmn runs this as
# `sh -c TEXT sh LIB DIR`: DIR becomes a directory of links to what is in LIB,
# but for the files below, and `zig cc` builds its libraries from there when
# ZIG_LIB_DIR names it.
set -eu
lib=$1 to=$2.$$
trap 'rm -rf "$to"' EXIT

# DIR/$1 is a directory of its own, with a link for each thing in LIB/$1.
# What it is in comes first: seen through a link, $1 is LIB's own directory,
# and what `put` writes there would change Zig itself.
own() {
  case $1 in */*) own "${1%/*}" ;; esac
  [ -L "$to/$1" ] || return 0
  rm -f "$to/$1"
  mkdir "$to/$1"
  for f in "$lib/$1"/*; do
    ln -s "$f" "$to/$1/"
  done
}

# standard input is DIR/$1 from now on; a Zig that keeps the file elsewhere is
# one this was not written for
put() {
  if [ ! -f "$lib/$1" ]; then
    echo "limen: Zig's library directory $lib has no $1, which a Cortex-M0+ needs changed" >&2
    exit 1
  fi
  own "${1%/*}"
  rm -f "$to/$1"
  cat > "$to/$1"
}

mkdir -p "$to"
for f in "$lib"/*; do
  ln -s "$f" "$to/"
done

# the thread pointer again, asked of a processor register that is not there;
# limen_board.c has its own
sed 's/mrc p15, 0, r0, c13, c0, 3/movs r0, #0/' "$lib/compiler_rt/arm.zig" | put compiler_rt/arm.zig

# threads, signals, processes and shared libraries, which a board has none of
for f in \
  src/signal/arm/restore.s \
  src/ldso/arm/tlsdesc.S \
  src/ldso/arm/dlsym_time64.S \
  src/ldso/arm/dlsym.s \
  src/process/arm/vfork.s \
  src/thread/arm/clone.s \
  src/thread/arm/syscall_cp.s \
  src/thread/arm/atomics.s \
  src/thread/arm/__unmapself.s \
  src/thread/arm/__aeabi_read_tp.s
do
  echo .text | put "libc/musl/$f"
done

# The call's number goes in r7, which is the frame pointer in a development
# build: it waits in r12. With six arguments no other of r0 to r7 is left, so
# the number is in a register above them until then.
put libc/musl/arch/arm/syscall_arch.h <<'END'
#define __SYSCALL_LL_E(x) \
((union { long long ll; long l[2]; }){ .ll = x }).l[0], \
((union { long long ll; long l[2]; }){ .ll = x }).l[1]
#define __SYSCALL_LL_O(x) 0, __SYSCALL_LL_E((x))
#define __SYS_ARG(name, value) register long name __asm__(#name) = value
#define __SYS_CALL(...) \
	__asm__ __volatile__ ("mov r12, r7\n\tmov r7, %1\n\tsvc 0\n\tmov r7, r12" \
	: "+r"(r0) : "h"(n) __VA_ARGS__ : "r12", "memory"); \
	return r0;
static inline long __syscall0(long n) { __SYS_ARG(r0, 0); __SYS_CALL() }
static inline long __syscall1(long n, long a) { __SYS_ARG(r0, a); __SYS_CALL() }
static inline long __syscall2(long n, long a, long b) { __SYS_ARG(r0, a); __SYS_ARG(r1, b); __SYS_CALL(, "r"(r1)) }
static inline long __syscall3(long n, long a, long b, long c) { __SYS_ARG(r0, a); __SYS_ARG(r1, b); __SYS_ARG(r2, c); __SYS_CALL(, "r"(r1), "r"(r2)) }
static inline long __syscall4(long n, long a, long b, long c, long d) { __SYS_ARG(r0, a); __SYS_ARG(r1, b); __SYS_ARG(r2, c); __SYS_ARG(r3, d); __SYS_CALL(, "r"(r1), "r"(r2), "r"(r3)) }
static inline long __syscall5(long n, long a, long b, long c, long d, long e) { __SYS_ARG(r0, a); __SYS_ARG(r1, b); __SYS_ARG(r2, c); __SYS_ARG(r3, d); __SYS_ARG(r4, e); __SYS_CALL(, "r"(r1), "r"(r2), "r"(r3), "r"(r4)) }
static inline long __syscall6(long n, long a, long b, long c, long d, long e, long f) { __SYS_ARG(r0, a); __SYS_ARG(r1, b); __SYS_ARG(r2, c); __SYS_ARG(r3, d); __SYS_ARG(r4, e); __SYS_ARG(r5, f); __SYS_CALL(, "r"(r1), "r"(r2), "r"(r3), "r"(r4), "r"(r5)) }
#define SYSCALL_FADVISE_6_ARG
#define SYSCALL_IPC_BROKEN_MODE
END

# What is one operation on a processor with one task at a time and no
# instruction for it: one that no interrupt comes into.
put libc/musl/arch/arm/atomic_arch.h <<'END'
#define a_cas a_cas
static inline int a_cas(volatile int *p, int t, int s)
{
	unsigned m;
	int old;
	__asm__ __volatile__ ("mrs %0, primask\n\tcpsid i" : "=r"(m) : : "memory");
	old = *p;
	if (old == t) *p = s;
	__asm__ __volatile__ ("msr primask, %0" : : "r"(m) : "memory");
	return old;
}
#define a_barrier a_barrier
static inline void a_barrier() { __asm__ __volatile__ ("dmb" : : : "memory"); }
#define a_crash a_crash
static inline void a_crash() { __asm__ __volatile__ (".short 0xdeff" : : : "memory"); }
END

# Where a thread keeps its own: limen_board.c says.
put libc/musl/arch/arm/pthread_arch.h <<'END'
extern hidden uintptr_t __aeabi_read_tp(void);
#define __get_tp __aeabi_read_tp
#define TLS_ABOVE_TP
#define GAP_ABOVE_TP 8
#define MC_PC arm_pc
END

# Not used: a board starts in limen_board.c.
put libc/musl/arch/arm/crt_arch.h <<'END'
__asm__(
".syntax unified \n"
".text \n"
".thumb_func \n"
".global " START " \n"
".type " START ",%function \n"
START ": \n"
"	mov r0, sp \n"
"	movs r1, #0 \n"
"	bl " START "_c \n"
);
END

# The "system call" of limen_board.c that sets it
put libc/musl/src/thread/arm/__set_thread_area.c <<'END'
#include "pthread_impl.h"
int __set_thread_area(void *p) { return __syscall(0xf0005, p); }
END

# These processors store and load only r0 to r7 many at a time.
put libc/musl/src/setjmp/arm/setjmp.S <<'END'
.syntax unified
.text
.global __setjmp
.global _setjmp
.global setjmp
.type __setjmp,%function
.type _setjmp,%function
.type setjmp,%function
.thumb_func
__setjmp:
.thumb_func
_setjmp:
.thumb_func
setjmp:
	stmia r0!, {r4-r7}
	mov r1, r8
	mov r2, r9
	mov r3, r10
	stmia r0!, {r1-r3}
	mov r1, r11
	mov r2, sp
	mov r3, lr
	stmia r0!, {r1-r3}
	movs r0, #0
	bx lr
END

put libc/musl/src/setjmp/arm/longjmp.S <<'END'
.syntax unified
.text
.global _longjmp
.global longjmp
.type _longjmp,%function
.type longjmp,%function
.thumb_func
_longjmp:
.thumb_func
longjmp:
	adds r0, #16
	ldmia r0!, {r2-r4}
	mov r8, r2
	mov r9, r3
	mov r10, r4
	ldmia r0!, {r2-r4}
	mov r11, r2
	mov sp, r3
	mov lr, r4
	subs r0, #40
	ldmia r0!, {r4-r7}
	movs r0, r1
	bne 1f
	movs r0, #1
1:	bx lr
END

# A board has no signals to keep.
put libc/musl/src/signal/arm/sigsetjmp.s <<'END'
.syntax unified
.text
.global sigsetjmp
.global __sigsetjmp
.type sigsetjmp,%function
.type __sigsetjmp,%function
.thumb_func
sigsetjmp:
.thumb_func
__sigsetjmp:
	ldr r3, =setjmp
	bx r3
END

# all at once, so that no build sees half of it
[ -d "$2" ] || mv "$to" "$2"
