/* What stands in for an operating system in a virtual machine: `limen build
   --target vm-x86_64` links this file with a program, and the result is a
   kernel that a virtual machine starts directly. It has run in QEMU
   and in Firecracker 1.11, with KVM; Cloud Hypervisor starts such files too, but
   is untried.

   The program is the one a static Linux build makes: the same runtime with
   its threads, the same C library (Zig's musl), allocator and OpenSSL. All of
   those ask for what they cannot do themselves with one instruction,
   `syscall`, and here it comes to vm_call below, with the numbers and the
   answers Linux has. There is one program, so there are no processes, and no
   border between it and this file: a call is a jump.

   What is here:
   - the start: from 32 bits (PVH, what QEMU does with an ELF kernel) or 64
     (Linux's own protocol, which Firecracker has too), to the C library's
     _start with arguments and an environment from the kernel command line;
   - memory: every page is given when it is first touched, as Linux does it;
   - threads, on all the machine's processors, and the timers that share
     those out;
   - descriptors: the console, eventfd, epoll and sockets. A socket here is
     two rings of bytes and a state. Ethernet, IP, TCP and the driver of the
     network card are Limen (src/std/vmnet.lmn), in a thread of their own, which
     uses the functions at the end of this file.

   The rules. Code here runs with interrupts off, and has the one lock there is
   (lock, unlock): the program runs on every processor at once, and this file
   on one. A lock taken by a thread is let go by the next one on the same
   processor, when that thread waits. It uses no floating point or vector register (it is
   compiled with -mgeneral-regs-only), so a call need not save them. Each
   thread has a stack of its own for it, the kernel stack, where calls and
   interrupts both begin at the top: at most one of them is under way. */
#define _GNU_SOURCE
#include <elf.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/futex.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysinfo.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <sys/utsname.h>
#include <time.h>

typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint64_t u64;
typedef int64_t i64;
#define PAGE 4096ul
#define NORETURN __attribute__((noreturn))
#define LEN(a) (sizeof(a) / sizeof *(a))
#define ROUND(n, to) (((u64)(n) + (to) - 1) & ~((u64)(to) - 1))

/* The C library's own may use vector registers. The compiler calls these by
   name for what it copies itself. */
__attribute__((used)) static void *vm_memcpy(void *to, const void *from, size_t n) {
  void *d = to;
  __asm__ volatile("rep movsb" : "+D"(d), "+S"(from), "+c"(n) : : "memory");
  return to;
}
__attribute__((used)) static void *vm_memset(void *to, int c, size_t n) {
  void *d = to;
  __asm__ volatile("rep stosb" : "+D"(d), "+c"(n) : "a"(c) : "memory");
  return to;
}
__attribute__((used)) static void *vm_memmove(void *to, const void *from, size_t n) {
  if ((uintptr_t)to - (uintptr_t)from >= n) return memcpy(to, from, n);
  u8 *d = (u8 *)to; const u8 *s = (const u8 *)from;
  while (n--) d[n] = s[n];
  return to;
}
__asm__(".set memcpy, vm_memcpy\n.set memset, vm_memset\n.set memmove, vm_memmove");
static size_t len_of(const char *s) { size_t n = 0; while (s[n]) n++; return n; }
static int same(const char *a, const char *b) { while (*a && *a == *b) a++, b++; return *a == *b; }
static const char *after(const char *s, const char *start) { while (*start) if (*s++ != *start++) return NULL; return s; }

static inline void outb(u16 p, u8 v) { __asm__ volatile("outb %0, %1" : : "a"(v), "Nd"(p)); }
static inline u8 inb(u16 p) { u8 v; __asm__ volatile("inb %1, %0" : "=a"(v) : "Nd"(p)); return v; }
static inline u64 rdmsr(u32 m) { u32 a, d; __asm__ volatile("rdmsr" : "=a"(a), "=d"(d) : "c"(m)); return (u64)d << 32 | a; }
static inline void wrmsr(u32 m, u64 v) { __asm__ volatile("wrmsr" : : "c"(m), "a"((u32)v), "d"((u32)(v >> 32)) : "memory"); }
static inline u64 rdtsc(void) { u32 a, d; __asm__ volatile("lfence\n\trdtsc" : "=a"(a), "=d"(d)); return (u64)d << 32 | a; }
static inline void cpuid(u32 leaf, u32 sub, u32 *r) { __asm__ volatile("cpuid" : "=a"(r[0]), "=b"(r[1]), "=c"(r[2]), "=d"(r[3]) : "a"(leaf), "c"(sub)); }
#define CR(n) ({ u64 v_; __asm__ volatile("mov %%cr" #n ", %0" : "=r"(v_)); v_; })
#define SET_CR(n, v) __asm__ volatile("mov %0, %%cr" #n : : "r"((u64)(v)) : "memory")
static inline void outw(u16 p, u16 v) { __asm__ volatile("outw %0, %1" : : "a"(v), "Nd"(p)); }
static inline void pause_(void) { __asm__ volatile("pause"); }
static inline u64 irq_off(void) { u64 f; __asm__ volatile("pushfq\n\tpopq %0\n\tcli" : "=r"(f) : : "memory"); return f; }
static inline void irq_back(u64 f) { if (f & 512) __asm__ volatile("sti" : : : "memory"); }

/* ---------- the console: the first serial port ---------- */

#define COM 0x3f8
static int stderr_port = COM;     /* `limen run` gives stderr the second one */
static void say_at(u16 com, const char *p, size_t n) {
  while (n) {
    /* its queue takes 16 once it is empty; without one there (no serial port
       at all reads as 255) nothing is waited for */
    for (int i = 0; i < 100000 && !(inb(com + 5) & 0x20); i++) {}
    for (int i = 0; i < 16 && n; i++, n--) outb(com, (u8)*p++);
  }
}
static void say_n(const char *p, size_t n) { say_at((u16)stderr_port, p, n); }
static void say(const char *s) { say_n(s, len_of(s)); }
static void say_hex(u64 v) {
  char t[18]; int i = 18;
  do { t[--i] = "0123456789abcdef"[v & 15]; v >>= 4; } while (v);
  t[--i] = 'x'; t[--i] = '0';
  say_n(t + i, (size_t)(18 - i));
}

static int exit_port;     /* QEMU's isa-debug-exit, which `limen run` adds and says where: it takes the exit status */
NORETURN static void vm_exit(int code) {
  __asm__ volatile("cli");
  for (int i = 0; i < 100000 && !(inb(COM + 5) & inb((u16)stderr_port + 5) & 0x40); i++) {}
  if (exit_port) outb((u16)exit_port, (u8)code);
  outb(0x64, 0xfe);       /* the keyboard controller's reset line, which ends a Firecracker VM, and QEMU with -no-reboot */
  struct { u16 n; u64 at; } __attribute__((packed)) none = { 0, 0 };
  __asm__ volatile("lidt %0\n\tint3" : : "m"(none));   /* and a fault nothing can take ends any other */
  for (;;) __asm__ volatile("hlt");
}
NORETURN static void die(const char *why) { say("panic: "); say(why); say("\n"); vm_exit(1); }

/* ---------- the start ---------- */

extern const Elf64_Ehdr __ehdr_start;
extern char _end[];
#define IMAGE_START ((u64)&__ehdr_start & ~(PAGE - 1))
#define IMAGE_END ROUND((u64)_end, PAGE)

__asm__(
  ".pushsection .note.Xen, \"a\", @note\n"      /* where a VMM that starts kernels the PVH way jumps to */
  ".balign 4\n .long 4, 4, 18\n .asciz \"Xen\"\n .long vm_start32\n"
  ".popsection\n"
  ".pushsection .text\n"
  ".code32\n"
  /* 32 bits, no paging, what to know at ebx: the first 4 GB where they are,
     in pages of 2 MB, and on with 64 bits */
  ".globl vm_start32\nvm_start32:\n"
  "  cli\n cld\n"
  "  movl $vm_boot_stack + 32768, %esp\n"
  "  movl %ebx, %esi\n"
  "  movl $vm_boot_tables + 4096 + 3, vm_boot_tables\n"
  "  movl $vm_boot_tables + 8192 + 3, %eax\n"
  "  movl $vm_boot_tables + 4096, %edi\n"
  "  movl $4, %ecx\n"
  "1: movl %eax, (%edi)\n addl $4096, %eax\n addl $8, %edi\n loop 1b\n"
  "  movl $0x83, %eax\n"
  "  movl $vm_boot_tables + 8192, %edi\n"
  "  movl $2048, %ecx\n"
  "1: movl %eax, (%edi)\n addl $0x200000, %eax\n addl $8, %edi\n loop 1b\n"
  "  movl $vm_boot_tables, %eax\n movl %eax, %cr3\n"
  "  movl $0x20, %eax\n movl %eax, %cr4\n"
  "  movl $0xC0000080, %ecx\n rdmsr\n orl $0x100, %eax\n wrmsr\n"
  "  movl $0x80010011, %eax\n movl %eax, %cr0\n"
  "  lgdt vm_boot_gdt_at\n"
  "  ljmp $8, $1f\n"
  ".code64\n"
  "1: movl $1, %edi\n jmp 2f\n"
  /* 64 bits, paging on, Linux's boot parameters at rsi */
  ".globl vm_start64\nvm_start64:\n"
  "  cli\n cld\n xorl %edi, %edi\n"
  "2: leaq vm_boot_stack + 32768(%rip), %rsp\n"
  "  xorl %ebp, %ebp\n"
  "  call vm_main\n"
  "  hlt\n"
  /* where the other processors begin, copied to AP_START: 16 bits, then 32,
     then on with the memory map the first one made */
  ".code16\n"
  "vm_others:\n"
  "  cli\n cld\n xorw %ax, %ax\n movw %ax, %ds\n"
  "  lgdtl 0x8000 + (vm_others_gdt - vm_others)\n"
  "  movl %cr0, %eax\n orl $1, %eax\n movl %eax, %cr0\n"
  "  ljmpl $24, $vm_others32\n"
  "vm_others_gdt: .word 31\n .long vm_boot_gdt\n"
  "vm_others_end:\n"
  ".code32\n"
  "vm_others32:\n"
  "  movw $16, %ax\n movw %ax, %ds\n movw %ax, %es\n movw %ax, %ss\n"
  "  movl $0x20, %eax\n movl %eax, %cr4\n"
  "  movl vm_others_map, %eax\n movl %eax, %cr3\n"
  "  movl $0xC0000080, %ecx\n rdmsr\n orl $0x900, %eax\n wrmsr\n"
  "  movl $0x80010011, %eax\n movl %eax, %cr0\n"
  "  ljmp $8, $1f\n"
  ".code64\n"
  "1: movl $1, %edi\n"
  "  lock xaddl %edi, vm_others_came(%rip)\n"
  "2: cmpl vm_others_most(%rip), %edi\n"
  "  jb 3f\n cli\n hlt\n jmp 2b\n"
  "3: movq vm_others_stacks(%rip), %rax\n"
  "  movl %edi, %ecx\n"
  "  movq (%rax, %rcx, 8), %rsp\n"
  "  xorl %ebp, %ebp\n"
  "  call vm_other\n"
  "  hlt\n"
  ".popsection\n"
  ".pushsection .data\n .balign 16\n"
  "vm_boot_gdt: .quad 0, 0x00AF9A000000FFFF, 0x00CF92000000FFFF, 0x00CF9A000000FFFF\n"
  "vm_boot_gdt_at: .word 31\n .long vm_boot_gdt\n"
  ".popsection\n");
__attribute__((used, aligned(4096))) char vm_boot_tables[6 * 4096];
__attribute__((used, aligned(16))) char vm_boot_stack[32768];

static char cmdline[4096];

/* ---------- the processors, and the lock ---------- */

typedef struct Thread Thread;
/* KVM's clock, as it says it to each */
typedef struct { u32 version, pad; u64 tsc, ns; u32 mul; int8_t shift; u8 flags, pad2[2]; } PvClock;
typedef struct Cpu Cpu;
struct Cpu {                 /* gs is where a processor's own is; the first three are the assembly's too */
  Cpu *self;
  u64 user_sp, kernel_sp;
  Thread *now_on, *idler;    /* whose turn it is, and what runs when there is nothing to do */
  Thread *ended;             /* ended, its stack still in use for the last switch */
  u64 slice_end;
  u64 timer_at;              /* when its timer rings, by now() */
  u32 apic;
  int held;                  /* it has the lock */
  int kicked;                /* it idles, and was told of a thread that can run */
  volatile int polling;      /* it idles, and looks for one by itself */
  volatile int outside;      /* it runs the program, with what it remembers of the memory map */
  volatile u64 flushed;      /* the last change of the map it knows */
  volatile PvClock pv __attribute__((aligned(64)));
  u64 gdt[5];
  struct { u32 pad; u64 rsp[3], pad2, ist[7]; u64 pad3; u16 pad4, io; } __attribute__((packed)) tss;
  u8 fault_stack[8192] __attribute__((aligned(16)));
  u8 idle_stack[4096] __attribute__((aligned(16)));
};
#define MAX_CPUS 64
static Cpu first_cpu;
static Cpu *cpus[MAX_CPUS] = { &first_cpu };
static int ncpus = 1;
static inline Cpu *me(void) { Cpu *c; __asm__ volatile("mov %%gs:0, %0" : "=r"(c)); return c; }
/* (what runs may go on on another processor after any switch, so these are looked up each time) */
#define cur (me()->now_on)
#define idle (me()->idler)
#define dead (me()->ended)

static volatile int the_lock;
static volatile u64 map_changes;
static void lock(void) {
  Cpu *c = me();
  c->outside = 0;
  while (__atomic_exchange_n(&the_lock, 1, __ATOMIC_SEQ_CST)) while (the_lock) pause_();
  c->held = 1;
  if (c->flushed != map_changes) { c->flushed = map_changes; SET_CR(3, CR(3)); }
}
static void unlock(void) {
  Cpu *c = me();
  c->held = 0;
  c->outside = c->now_on != c->idler;
  __atomic_store_n(&the_lock, 0, __ATOMIC_SEQ_CST);
}
/* What the network's thread calls, as the program, begins and ends with these. */
static u64 begin(void) { u64 f = irq_off(); lock(); return f; }
static void end(u64 f) { unlock(); irq_back(f); }

enum { V_TIMER = 32, V_DEVICE = 33, V_KICK = 34, V_FLUSH = 35, V_SPURIOUS = 63 };
static void ring(Cpu *c, u32 what);
/* Pages are no longer where they were, or may not be used as before: every
   other processor that runs the program forgets what it knows before this one
   goes on. One that waits for the lock does so when it has it. */
static void others_forget(void) {
  if (ncpus < 2) return;
  Cpu *m = me();
  u64 k = map_changes + 1;
  __atomic_store_n(&map_changes, k, __ATOMIC_SEQ_CST);
  m->flushed = k;
  for (int i = 0; i < ncpus; i++) if (cpus[i] != m && cpus[i]->outside) ring(cpus[i], V_FLUSH);
  for (int i = 0; i < ncpus; i++) while (cpus[i] != m && cpus[i]->outside && cpus[i]->flushed < k) pause_();
}
typedef struct { u64 at, end; } Range;
static Range ram[16];
static int nram;

/* ---------- pages of memory ---------- */

static u64 free_page;        /* the free ones, each with the next one's address in it */
static u64 pages_free, pages_all;
static int fresh;            /* and those of ram[fresh] on, which nobody has had yet */
static u64 page_none(void) { die("out of memory"); }
/* One, with what was in it before. Memory is mapped where it is. */
static u64 page_take(void) {
  u64 p = free_page;
  if (p) free_page = *(u64 *)p;
  else {
    while (fresh < nram && ram[fresh].at >= ram[fresh].end) fresh++;
    if (fresh == nram) return page_none();
    p = ram[fresh].at;
    ram[fresh].at += PAGE;
  }
  pages_free--;
  return p;
}
static void page_give(u64 p) { *(u64 *)p = free_page; free_page = p; pages_free++; }
static void page_clear(u64 p) {
  void *d = (void *)p; u64 n = PAGE / 8;
  __asm__ volatile("rep stosq" : "+D"(d), "+c"(n) : "a"(0ul) : "memory");
}
static u64 page_zeros(void) { u64 p = page_take(); page_clear(p); return p; }
/* n pages side by side, at a multiple of `align`: from the start only, for what stays */
static u64 pages_take(u64 n, u64 align) {
  for (int i = 0; i < nram; i++) {
    u64 end = ram[i].end - n * PAGE & ~(align - 1);
    if (ram[i].end < n * PAGE || end < ram[i].at) continue;
    for (u64 p = end + n * PAGE; p < ram[i].end; p += PAGE) { page_give(p); pages_free--; }
    ram[i].end = end;
    pages_free -= n;
    memset((void *)end, 0, n * PAGE);
    return end;
  }
  return page_none();
}

/* The map from addresses to pages. */
#define P_HERE 1ul
#define P_WRITE 2ul
#define P_UNCACHED 0x18ul
#define P_BIG 0x80ul
#define P_ZEROS 0x200ul      /* the page of zeros, there for reading; writing gets a page */
#define P_GUARD 0x400ul      /* not there: touching it is an error (MADV_GUARD_INSTALL) */
#define P_KEPT 0x800ul       /* not there, but the page is: PROT_NONE */
#define P_NX (1ul << 63)
#define P_AT(e) ((e) & 0xffffffffff000ul)
static u64 *top_table;
static u64 zeros;
static inline void flush(u64 va) { __asm__ volatile("invlpg (%0)" : : "r"(va) : "memory"); }
static u64 *entry(u64 va, int level, int make) {     /* level 0: of a page, 1: of 2 MB */
  u64 *t = top_table;
  for (int l = 3; l > level; l--) {
    u64 *e = &t[va >> (12 + 9 * l) & 511];
    if (!(*e & P_HERE)) { if (!make) return NULL; *e = page_zeros() | P_HERE | P_WRITE; }
    t = (u64 *)P_AT(*e);
  }
  return &t[va >> (12 + 9 * level) & 511];
}

static void map_all(u64 top) {
  top_table = (u64 *)page_zeros();
  if (top < 4ul << 30) top = 4ul << 30;
  u64 ram_end = 0;
  for (int i = 0; i < nram; i++) if (ram[i].end <= 4ul << 30 && ram[i].end > ram_end) ram_end = ram[i].end;
  for (u64 a = 0; a < top; a += 2ul << 20) {
    if (a && !(a + (2ul << 20) > IMAGE_START && a < IMAGE_END)) {
      *entry(a, 1, 1) = a | P_HERE | P_WRITE | P_BIG | P_NX | (a >= ROUND(ram_end, 2ul << 20) && a < 4ul << 30 ? P_UNCACHED : 0);
      continue;
    }
    /* what is read, run and written of the program, each as its file says, and nothing at 0 */
    for (u64 p = a; p < a + (2ul << 20); p += PAGE) {
      u64 flags = P_HERE | P_WRITE | P_NX;
      const Elf64_Phdr *h = (const Elf64_Phdr *)((u64)&__ehdr_start + __ehdr_start.e_phoff);
      for (int i = 0; i < __ehdr_start.e_phnum; i++)
        if (h[i].p_type == PT_LOAD && p + PAGE > h[i].p_vaddr && p < h[i].p_vaddr + h[i].p_memsz)
          flags = P_HERE | (h[i].p_flags & PF_W ? P_WRITE : 0) | (h[i].p_flags & PF_X ? 0 : P_NX);
      if (p) *entry(p, 0, 1) = p | flags;
    }
  }
  SET_CR(3, (u64)top_table);
}

/* What the program has mapped: ranges in order, neighbours of a kind joined.
   A page is there once it was touched. */
#define USER_START 0x10000000000ul
#define USER_END 0x7ffffffff000ul
typedef struct { u64 at, end; int prot; } Area;
static Area *areas;
static int nareas, careas;
static int area_from(u64 va) {   /* the first that ends after va */
  int lo = 0, hi = nareas;
  while (lo < hi) { int m = (lo + hi) / 2; if (areas[m].end <= va) lo = m + 1; else hi = m; }
  return lo;
}
static void area_room(int i, int n) {
  if (nareas + n > careas) {
    /* moves to twice the room, in the map it describes, far from the rest */
    static u64 next = 0x8000000000ul;
    int c = careas ? careas * 2 : 128;
    Area *to = (Area *)next;
    u64 size = ROUND((u64)c * sizeof(Area), PAGE);
    for (u64 a = next; a < next + size; a += PAGE) *entry(a, 0, 1) = page_take() | P_HERE | P_WRITE | P_NX;
    next += size;
    memcpy(to, areas, (size_t)nareas * sizeof(Area));
    for (u64 a = (u64)areas; a < (u64)areas + (u64)careas * sizeof(Area); a += PAGE) { u64 *e = entry(a, 0, 0); page_give(P_AT(*e)); *e = 0; flush(a); }
    areas = to; careas = c;
  }
  memmove(areas + i + n, areas + i, (size_t)(nareas - i) * sizeof(Area));
  nareas += n;
}
static void area_drop(int i, int n) { memmove(areas + i, areas + i + n, (size_t)(nareas - i - n) * sizeof(Area)); nareas -= n; }
/* so that some area begins at `at`, if one is there */
static void area_split(u64 at) {
  int i = area_from(at);
  if (i == nareas || areas[i].at >= at) return;
  area_room(i, 1);
  areas[i].end = at;
  areas[i + 1].at = at;
}
static void area_join(int i) {
  if (i > 0 && i < nareas && areas[i - 1].end == areas[i].at && areas[i - 1].prot == areas[i].prot) { areas[i - 1].end = areas[i].end; area_drop(i, 1); }
}
static void area_add(u64 at, u64 end, int prot) {
  int i = area_from(at);
  area_room(i, 1);
  areas[i] = (Area){ at, end, prot };
  area_join(i + 1);
  area_join(i);
}

/* Each page there is from `at` to `end`: `how` 0 gives it back, 1 has it
   follow `prot`, 2 gives it back and leaves a guard, 3 takes a guard away. */
static void pages_do(u64 at, u64 end, int how, int prot) {
  static u64 gone[256];      /* given back once no processor can write to them any more */
  u64 done = 0, ngone = 0;
  for (u64 a = at; a < end;) {
    u64 *e = entry(a, 0, how == 2);
    if (!e) {
      /* no table: on to the next 2 MB, or 1 GB */
      u64 *d = entry(a, 1, 0);
      a = d ? (a | (2ul << 20) - 1) + 1 : (a | (1ul << 30) - 1) + 1;
      continue;
    }
    u64 old = *e;
    if (how == 1) {
      if (old & (P_HERE | P_KEPT)) {
        u64 v = P_AT(old) | (old & P_ZEROS);
        if (!prot) v |= P_KEPT;
        else v |= P_HERE | (prot & PROT_WRITE && !(old & P_ZEROS) ? P_WRITE : 0) | (prot & PROT_EXEC ? 0 : P_NX);
        *e = v;
      }
    } else if (how == 3) { if (old & P_GUARD) *e = 0; }
    else {
      if (old & (P_HERE | P_KEPT) && !(old & P_ZEROS)) gone[ngone++] = P_AT(old);
      if (how == 2 || !(old & P_GUARD) || (how == 0 && prot)) *e = how == 2 ? P_GUARD : 0;
    }
    if (old & P_HERE && done++ < 64) flush(a);
    a += PAGE;
    if (ngone == LEN(gone)) {
      SET_CR(3, CR(3)); others_forget();
      while (ngone) page_give(gone[--ngone]);
      done = 0;
    }
  }
  if (done > 64) SET_CR(3, CR(3));
  if (done) others_forget();
  while (ngone) page_give(gone[--ngone]);
}
static void unmap(u64 at, u64 end) {
  area_split(at); area_split(end);
  int i = area_from(at), n = 0;
  while (i + n < nareas && areas[i + n].at < end) { pages_do(areas[i + n].at, areas[i + n].end, 0, 1); n++; }
  if (n) area_drop(i, n);
}
static int area_free(u64 at, u64 end) { int i = area_from(at); return at >= USER_START && end <= USER_END && end > at && (i == nareas || areas[i].at >= end); }
static long map(u64 at, u64 len, int prot, int flags) {
  len = ROUND(len, PAGE);
  if (!len || len > USER_END - USER_START) return !len ? -EINVAL : -ENOMEM;
  if (flags & (MAP_FIXED | MAP_FIXED_NOREPLACE)) {
    if (at & (PAGE - 1) || at < USER_START || at + len > USER_END || at + len < at) return -EINVAL;
    if (flags & MAP_FIXED_NOREPLACE && !area_free(at, at + len)) return -EEXIST;
    unmap(at, at + len);
  } else if (!(at & (PAGE - 1)) && area_free(at, at + len)) {}
  else {
    at = USER_START;
    for (int i = 0; i < nareas && areas[i].at - at < len; i++) at = areas[i].end;
    if (at + len > USER_END) return -ENOMEM;
  }
  area_add(at, at + len, prot & 7);
  return (long)at;
}
static long protect(u64 at, u64 len, int prot) {
  u64 end = at + ROUND(len, PAGE);
  if (at & (PAGE - 1)) return -EINVAL;
  if (at < USER_START) return 0;       /* the program's own file */
  area_split(at); area_split(end);
  u64 next = at;
  int i = area_from(at);
  for (; i < nareas && areas[i].at == next && next < end; i++) { next = areas[i].end; areas[i].prot = prot & 7; }
  pages_do(at, next, 1, prot & 7);
  for (int k = i; k > 0 && areas[k - 1].end >= at; k--) { area_join(k); if (k == 1) break; }
  return next < end ? -ENOMEM : 0;
}
static long advise(u64 at, u64 len, int what) {
  u64 end = at + ROUND(len, PAGE);
  if (at & (PAGE - 1)) return -EINVAL;
  if (at < USER_START) return 0;
  if (what == MADV_DONTNEED || what == 8 /* FREE */) pages_do(at, end, 0, 0);
  else if (what == 102) pages_do(at, end, 2, 0);
  else if (what == 103) pages_do(at, end, 3, 0);
  else if (what == 22) { for (u64 a = at; a < end; a += PAGE) { u64 *e = entry(a, 0, 0); if (e && *e & P_GUARD) return -EFAULT; } }
  return 0;
}

/* A page the processor did not find, or could not write to. 0: the program
   should not have touched it. */
static int page_missing(u64 va, u64 why) {
  if (va < USER_START || va >= USER_END) return 0;
  int i = area_from(va);
  if (i == nareas || areas[i].at > va) return 0;
  int prot = areas[i].prot, write = why & 2;
  if (!prot || (write && !(prot & PROT_WRITE)) || (why & 16 && !(prot & PROT_EXEC))) return 0;
  va &= ~(PAGE - 1);
  u64 *e = entry(va, 0, 1), old = *e;
  if (old & P_GUARD) return 0;
  if (old & P_HERE && (!write || old & P_WRITE) && !(why & 16 && old & P_NX)) { flush(va); return 1; }   /* another processor was first */
  if (old & P_HERE && !(old & P_ZEROS && write)) return 0;
  u64 x = prot & PROT_EXEC ? 0 : P_NX;
  if (write) *e = page_zeros() | P_HERE | P_WRITE | x;
  else *e = zeros | P_HERE | P_ZEROS | x;
  /* (another processor would go on reading the page of zeros) */
  if (old & P_HERE) { flush(va); others_forget(); }
  return 1;
}

/* Memory for this file: blocks of a power of two, each after 16 bytes that
   say which. Larger ones are mapped, as the program's are. */
static void *spare[12];
static void *take(u64 n) {
  n += 16;
  int k = 5;
  while (k < 12 && 1ul << k < n) k++;
  u64 *b;
  if (k == 12) {
    long at = map(0, n, PROT_READ | PROT_WRITE, 0);
    if (at < 0) page_none();
    b = (u64 *)at;
    b[1] = n;
  } else {
    if (!spare[k]) {
      u64 p = page_take();
      for (u64 o = 0; o < PAGE; o += 1ul << k) { *(void **)(p + o) = spare[k]; spare[k] = (void *)(p + o); }
    }
    b = (u64 *)spare[k];
    spare[k] = *(void **)b;
    memset(b, 0, 1ul << k);
  }
  b[0] = (u64)k;
  return b + 2;
}
static void give(void *p) {
  if (!p) return;
  u64 *b = (u64 *)p - 2;
  int k = (int)b[0];
  if (k == 12) unmap((u64)b, (u64)b + ROUND(b[1], PAGE));
  else { *(void **)b = spare[k]; spare[k] = b; }
}

/* ---------- time ---------- */

/* KVM says how its clock follows from the processor's counter; elsewhere the
   counter's speed is measured once against the timer all PCs have. */
static volatile struct { u32 version, s, ns; } pv_wall __attribute__((aligned(16)));
static int has_pv;
static u64 khz;                       /* the counter's */
static u64 tsc0, tsc_mul;             /* ns = (counter - tsc0) * tsc_mul / 2^32 */
static i64 wall0;                     /* seconds since 1970 at the start */
static i64 wall0_ns;
static u64 now(void) {
  if (!has_pv) return (u64)((unsigned __int128)(rdtsc() - tsc0) * tsc_mul >> 32);
  for (;;) {
    volatile PvClock *pv = &me()->pv;
    u32 v = pv->version;
    __asm__ volatile("" : : : "memory");
    u64 d = rdtsc() - pv->tsc;
    d = pv->shift < 0 ? d >> -pv->shift : d << pv->shift;
    u64 t = pv->ns + (u64)((unsigned __int128)d * pv->mul >> 32);
    int same_for_all = pv->flags & 1;
    __asm__ volatile("" : : : "memory");
    if (v & 1 || v != pv->version) continue;
    if (!same_for_all && ncpus > 1) {      /* never earlier than another processor has said */
      static u64 last;
      u64 l = __atomic_load_n(&last, __ATOMIC_SEQ_CST);
      while (l < t && !__atomic_compare_exchange_n(&last, &l, t, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) {}
      if (l > t) t = l;
    }
    return t;
  }
}
static u8 cmos(u8 r) { outb(0x70, r); return inb(0x71); }
static i64 cmos_time(void) {
  u8 t[6], u[6]; const u8 at[6] = { 0, 2, 4, 7, 8, 9 };
  do {
    for (int i = 0; i < 1000000 && cmos(10) & 0x80; i++) {}
    for (int i = 0; i < 6; i++) t[i] = cmos(at[i]);
    for (int i = 0; i < 6; i++) u[i] = cmos(at[i]);
  } while (u[0] != t[0]);
  if (t[4] == 0xff) return 0;
  if (!(cmos(11) & 4)) for (int i = 0; i < 6; i++) t[i] = (u8)((t[i] >> 4) * 10 + (t[i] & 15));
  i64 y = 2000 + t[5], m = t[4];
  if (m <= 2) { y--; m += 12; }
  i64 days = 365 * y + y / 4 - y / 100 + y / 400 + (153 * (m - 3) + 2) / 5 + t[3] - 1 - 719468;
  return days * 86400 + t[2] * 3600 + t[1] * 60 + t[0];
}
static int x2apic, has_deadline;
static u64 apic_khz;
#define APIC 0xfee00000ul
#define IOAPIC 0xfec00000ul
static void apic_w(u32 r, u32 v) { if (x2apic) wrmsr(0x800 + r / 16, v); else *(volatile u32 *)(APIC + r) = v; }
static u32 apic_r(u32 r) { return x2apic ? (u32)rdmsr(0x800 + r / 16) : *(volatile u32 *)(APIC + r); }
static void ioapic_w(u32 r, u32 v) { *(volatile u32 *)IOAPIC = r; *(volatile u32 *)(IOAPIC + 16) = v; }
static void ring(Cpu *c, u32 what) {
  if (x2apic) { __asm__ volatile("mfence\n\tlfence"); wrmsr(0x830, (u64)c->apic << 32 | what); return; }
  while (apic_r(0x300) & 1 << 12) pause_();
  apic_w(0x310, c->apic << 24);
  apic_w(0x300, what);
}
static void clock_init(void) {
  u32 r[4];
  cpuid(0x40000000, 0, r);
  if (r[1] == 0x4b4d564b && r[2] == 0x564b4d56) {        /* "KVMKVMKVM" */
    cpuid(0x40000001, 0, r);
    if (r[0] & 8) {
      volatile PvClock *pv = &me()->pv;
      wrmsr(0x4b564d01, (u64)pv | 1);
      wrmsr(0x4b564d00, (u64)&pv_wall);
      if (pv->mul) {
        has_pv = 1;
        khz = (1000000ul << 32) / pv->mul;
        khz = pv->shift < 0 ? khz << -pv->shift : khz >> pv->shift;
        wall0 = pv_wall.s; wall0_ns = pv_wall.ns;
        return;
      }
    }
  }
  /* 10 ms of the old timer's second channel, or without one, of the
     processor's own, which QEMU and KVM count at 1 GHz: here a sixteenth */
  outb(0x61, (u8)((inb(0x61) & ~2) | 1));
  outb(0x43, 0xb0);
  outb(0x42, 11932 & 255);
  apic_w(0x3e0, 3);
  apic_w(0x320, 1u << 16 | V_TIMER);
  apic_w(0x380, ~0u);
  outb(0x42, 11932 >> 8);
  u64 a = rdtsc();
  int old = !(inb(0x61) & 0x20);
  for (int i = 0; i < 10000000 && !(old ? inb(0x61) & 0x20 : ~0u - apic_r(0x390) >= 625000); i++) {}
  tsc0 = rdtsc();
  apic_khz = (~0u - apic_r(0x390)) / 10;
  khz = (tsc0 - a) / 10;
  if (!khz) khz = 1000000;
  tsc_mul = (1000000ul << 32) / khz;
  wall0 = cmos_time();
}

/* ---------- the processor: interrupts, faults, the timer ---------- */

/* What a thread was doing when it came here, by a call, an interrupt or a
   fault, as the entries below push it. */
typedef struct { u64 r15, r14, r13, r12, rbp, rbx, r11, r10, r9, r8, rax, rcx, rdx, rsi, rdi, nr, why, rip, cs, flags, rsp, ss; } Frame;

#define PUSH_ALL "push %rdi\n push %rsi\n push %rdx\n push %rcx\n push %rax\n push %r8\n push %r9\n push %r10\n push %r11\n push %rbx\n push %rbp\n push %r12\n push %r13\n push %r14\n push %r15\n"
#define POP_KEPT "pop %r15\n pop %r14\n pop %r13\n pop %r12\n pop %rbp\n pop %rbx\n"
__asm__(
  ".pushsection .text\n"
  /* A call. Interrupts are off from here (SFMASK), and rcx has where to go
     back to, r11 the flags. The program may keep things below its stack
     pointer, so nothing is put there. */
  ".balign 16\nvm_syscall:\n"
  "  mov %rsp, %gs:8\n"
  "  mov %gs:16, %rsp\n"
  "  push $16\n"
  "  push %gs:8\n"
  "  push %r11\n push $8\n push %rcx\n push $0\n push %rax\n"
  PUSH_ALL
  "  mov %rsp, %rdi\n"
  "  cld\n"
  "  call vm_call\n"
  POP_KEPT
  "  add $8, %rsp\n"
  "  pop %r10\n pop %r9\n pop %r8\n pop %rax\n pop %rcx\n pop %rdx\n pop %rsi\n pop %rdi\n"
  "  mov 16(%rsp), %rcx\n"
  "  mov 40(%rsp), %r11\n"
  "  add $32, %rsp\n"
  "  popfq\n"
  /* an interrupt from here on begins at the top of this stack again, and
     goes back to these two, which take nothing from it */
  "  mov %r11, %rsp\n"
  "  jmp *%rcx\n"
  ".balign 16\nvm_begins:\n"        /* a thread's first turn */
  "  call vm_unlock\n"
  "vm_back:\n"
  POP_KEPT
  "  pop %r11\n pop %r10\n pop %r9\n pop %r8\n pop %rax\n pop %rcx\n pop %rdx\n pop %rsi\n pop %rdi\n"
  "  add $16, %rsp\n"
  "  iretq\n"
  "vm_trap_all:\n"
  PUSH_ALL
  "  mov %rsp, %rdi\n"
  "  cld\n"
  "  call vm_trap\n"
  "  jmp vm_back\n"
  /* one entry for each number: those with a word that says why have it already */
  ".balign 16\nvm_traps:\n"
  ".irp n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63\n"
  "  .balign 16\n"
  "  .if (\\n == 8) || (\\n >= 10 && \\n <= 14) || (\\n == 17) || (\\n == 21)\n  .else\n push $0\n  .endif\n"
  "  push $\\n\n"
  "  jmp vm_trap_all\n"
  ".endr\n"
  /* from one thread's kernel stack to another's */
  "vm_switch:\n"
  "  push %rbx\n push %rbp\n push %r12\n push %r13\n push %r14\n push %r15\n"
  "  mov %rsp, (%rdi)\n"
  "  mov %rsi, %rsp\n"
  "  pop %r15\n pop %r14\n pop %r13\n pop %r12\n pop %rbp\n pop %rbx\n"
  "  ret\n"
  ".popsection\n");
extern char vm_syscall[], vm_back[], vm_begins[], vm_traps[], vm_others[], vm_others_end[];
void vm_switch(u64 *from, u64 to);
__attribute__((used)) void vm_unlock(void) { unlock(); }

static struct { u16 lo, seg; u8 ist, kind; u16 mid; u32 high, pad; } idt[64];

static u32 xsave_size;
static void cpu_init(Cpu *c) {      /* by each, for itself; the first one also finds out what they all share */
  int first = c == &first_cpu;
  u32 r[4];
  u64 tss = (u64)&c->tss;
  c->self = c;
  c->timer_at = ~0ul;
  c->gdt[1] = 0x00AF9A000000FFFF; c->gdt[2] = 0x00CF92000000FFFF;
  c->gdt[3] = 0x67 | (tss & 0xffffff) << 16 | 0x89ul << 40 | (tss >> 24 & 255) << 56;
  c->gdt[4] = tss >> 32;
  c->tss.io = sizeof c->tss;
  c->tss.ist[1] = (u64)(c->fault_stack + sizeof c->fault_stack);
  struct { u16 n; u64 at; } __attribute__((packed)) g = { sizeof c->gdt - 1, (u64)c->gdt }, i = { sizeof idt - 1, (u64)idt };
  for (int n = 0; first && n < 64; n++) {
    u64 at = (u64)vm_traps + 16 * (u64)n;
    idt[n].lo = (u16)at; idt[n].seg = 8; idt[n].kind = 0x8e; idt[n].mid = (u16)(at >> 16); idt[n].high = (u32)(at >> 32);
    idt[n].ist = n < 32 ? 2 : 1;
  }
  __asm__ volatile("lgdt %0\n\tlidt %1\n\tltr %w2\n\tmov %w3, %%ss\n\tmov %w3, %%ds\n\tmov %w3, %%es\n\tmov %w4, %%fs\n\tmov %w4, %%gs\n\t"
                   "pushq $8\n\tleaq 1f(%%rip), %%rax\n\tpushq %%rax\n\tlretq\n1:" : : "m"(g), "m"(i), "r"(24), "r"(16), "r"(0) : "rax", "memory");
  wrmsr(0xC0000101, (u64)c);                                               /* gs, from here on */
  wrmsr(0xC0000080, rdmsr(0xC0000080) | 1 | 1 << 11);                    /* syscall, no-execute */
  wrmsr(0xC0000081, 8ul << 32); wrmsr(0xC0000082, (u64)vm_syscall); wrmsr(0xC0000084, 0x40700);
  /* the vector registers, all this processor has */
  SET_CR(0, (CR(0) & ~4ul & ~8ul) | 0x10022);                                /* and read-only pages are for this file too */
  u64 cr4 = CR(4) | 0x680;
  cpuid(1, 0, r);
  u32 c1 = r[2];
  if (!(c1 >> 26 & 1)) die("this processor has no xsave, which every one since 2011 has: with QEMU, say -cpu max");
  SET_CR(4, cr4 | 1ul << 18);
  cpuid(13, 0, r);
  u64 want = ((u64)r[3] << 32 | r[0]) & 0xe7;
  if ((want & 0xe0) != 0xe0) want &= 7;
  __asm__ volatile("xsetbv" : : "c"(0), "a"((u32)want), "d"(0));
  cpuid(13, 0, r);
  xsave_size = r[1];
  /* the old interrupt controller stays quiet, and each processor's own takes over */
  if (first) { outb(0x21, 255); outb(0xa1, 255); }
  x2apic = c1 >> 21 & 1;
  has_deadline = c1 >> 24 & 1;
  wrmsr(0x1b, rdmsr(0x1b) | 0x800 | (x2apic ? 0x400 : 0));
  apic_w(0xf0, 0x100 | V_SPURIOUS);
  apic_w(0x80, 0);
  c->apic = x2apic ? apic_r(0x20) : apic_r(0x20) >> 24;
  if (first) clock_init();
  else if (has_pv) wrmsr(0x4b564d01, (u64)&c->pv | 1);
  if (has_deadline) { apic_w(0x320, 2u << 17 | V_TIMER); __asm__ volatile("mfence"); }
  else {
    if (!apic_khz) {            /* (the clock was KVM's) 1 ms, a sixteenth of its speed */
      apic_w(0x3e0, 3);
      apic_w(0x320, 1u << 16 | V_TIMER);
      apic_w(0x380, ~0u);
      u64 until = rdtsc() + khz;
      while (rdtsc() < until) {}
      apic_khz = ~0u - apic_r(0x390);
    }
    if (!apic_khz) apic_khz = 1;
    apic_w(0x320, V_TIMER);
    apic_w(0x380, 0);
  }
}
static void timer_set(u64 at, u64 t) {      /* this processor's */
  Cpu *c = me();
  if (at >= c->timer_at) return;   /* one that rings early does no harm */
  c->timer_at = at;
  u64 in = at > t ? at - t : 0;
  if (in > 1000000000) { in = 1000000000; c->timer_at = t + in; }
  if (has_deadline) wrmsr(0x6e0, rdtsc() + in * khz / 1000000 + 1);
  else apic_w(0x380, (u32)(in * apic_khz / 1000000) + 1);
}
/* Some processor's rings by then: it looks at every thread, whoever's it was. */
static void timer_by(u64 at, u64 t) {
  for (int i = 0; i < ncpus; i++) if (cpus[i]->timer_at <= at) return;
  timer_set(at, t);
}

/* ---------- threads ---------- */

struct Thread {
  u64 sp;                    /* its kernel stack's, while another one runs */
  u64 top, low;              /* where that begins, and the end of its pages */
  u64 fs;
  u8 *vectors;               /* its vector registers, while another one runs */
  Thread *next;              /* in the line of those that can run */
  Thread *all;
  int id, waits, late;       /* waits: for `until` at the latest, or a wake; late: it was the time */
  u64 until;
  u32 *futex; u32 bits;
  int polls;                 /* it waits for any descriptor to change */
  u32 *clear;                /* zeroed, and woken, when it ends */
  u64 alt, alt_size;
  int idles;                 /* it is what a processor does with nothing to do */
};
static Thread *old_threads;  /* ended, kept for the next ones */
static Thread *all_threads, *line, *line_end, *net;
static int threads_made;
static u64 net_since;        /* since when the network's thread could run, 0 when it can't or does */
#define SLICE 2000000ul      /* the turn a thread has while others wait for theirs */
#define IDLE_LOOKS 30        /* microseconds */
#define NET_LOOKS 50

#define KSTACK (5 * PAGE)
static Thread *thread_new(void) {
  static u64 next = 0x9000000000ul;
  Thread *t = old_threads;
  u64 low;
  if (t) { old_threads = t->all; low = t->low; }
  else {
    t = (Thread *)take(sizeof(Thread));
    low = next + PAGE;                               /* the page below it is not there */
    next = low + KSTACK;
    for (u64 a = low; a < low + KSTACK; a += PAGE) *entry(a, 0, 1) = page_zeros() | P_HERE | P_WRITE | P_NX;
  }
  memset(t, 0, sizeof *t);
  t->low = low;
  t->vectors = (u8 *)((low + KSTACK - xsave_size) & ~63ul);
  t->top = (u64)t->vectors;
  memset(t->vectors, 0, xsave_size);                 /* all as at a start, but for two that are not 0 then */
  *(u16 *)t->vectors = 0x37f;
  *(u32 *)(t->vectors + 24) = 0x1f80;
  t->id = ++threads_made;
  t->until = ~0ul;
  t->all = all_threads;
  all_threads = t;
  return t;
}
static Frame *thread_frame(Thread *t) { return (Frame *)t->top - 1; }
/* Has t, which is new, go on as its frame says. */
static void thread_ready(Thread *t) {
  u64 *s = (u64 *)thread_frame(t);
  *--s = (u64)vm_begins;
  s -= 6;
  memset(s, 0, 48);
  t->sp = (u64)s;
}
static void thread_free(Thread *t) {
  for (Thread **p = &all_threads; *p; p = &(*p)->all) if (*p == t) { *p = t->all; break; }
  t->all = old_threads;
  old_threads = t;
}
/* A processor that idles takes the thread that was just put in line, or the
   network's. Whether there is one. */
static int kick(void) {
  Cpu *m = me();
  if (m->now_on == m->idler && !m->kicked) { m->kicked = 1; return 1; }     /* (this one, when what it is at now is over) */
  for (int i = 0; i < ncpus; i++) {
    Cpu *c = cpus[i];
    if (c == m || c->now_on != c->idler || c->kicked) continue;
    __atomic_store_n(&c->kicked, 1, __ATOMIC_SEQ_CST);
    if (!c->polling) ring(c, V_KICK);
    return 1;
  }
  return 0;
}
static int runs(Thread *t) {       /* it can. Whether one that idles takes it */
  if (!t->waits) return 1;
  t->waits = 0; t->until = ~0ul; t->futex = NULL; t->polls = 0;
  if (t == net) {
    net_since = now() | 1;
    if (kick()) return 1;
    if (cur != idle && !cur->waits) timer_set(net_since + SLICE, net_since);      /* a program that computes does not keep it waiting */
    return 0;
  }
  t->next = NULL;
  int first = !line;
  if (line) line_end->next = t; else line = t;
  line_end = t;
  if (kick()) return 1;
  /* whoever runs had nobody waiting behind it, so its turn had no end */
  if (first && cur != idle && !cur->waits) { u64 n = now(); me()->slice_end = n + SLICE; timer_set(n + SLICE, n); }
  return 0;
}
/* Another thread's turn: the one now has said what it waits for, or stands in line. */
static void turn(void) {
  Thread *t;
  Cpu *c = me();
  c->kicked = 0;
  if (net_since) { t = net; net_since = 0; }
  else if (line) { t = line; line = t->next; }
  else t = c->idler;
  if (line) { u64 n = now(); c->slice_end = n + SLICE; timer_set(c->slice_end, n); }
  Thread *was = c->now_on;
  if (t == was) return;
  c->now_on = t;
  if (was != c->idler && was != c->ended) {
    __asm__ volatile("xsave64 (%0)" : : "r"(was->vectors), "a"(~0u), "d"(~0u) : "memory");
    was->fs = rdmsr(0xC0000100);
  }
  if (t != c->idler) {
    __asm__ volatile("xrstor64 (%0)" : : "r"(t->vectors), "a"(~0u), "d"(~0u) : "memory");
    wrmsr(0xC0000100, t->fs);
  }
  c->kernel_sp = c->tss.ist[0] = t->top;
  vm_switch(&was->sp, t->sp);
  c = me();
  if (c->ended && c->ended != c->now_on) { thread_free(c->ended); c->ended = NULL; }
}
/* Waits for a wake, or until `until`. Whether it was the time. */
static int wait_until(u64 until) {
  Thread *t = cur;
  t->waits = 1; t->late = 0; t->until = until;
  if (until != ~0ul) { u64 n = now(); if (n >= until) { t->waits = 0; t->until = ~0ul; return 1; } timer_by(until, n); }
  turn();
  return t->late;
}
static void step_aside(void) {
  Thread *t = cur;
  if (t == net || (!line && !net_since)) return;
  t->next = NULL;
  if (line) line_end->next = t; else line = t;
  line_end = t;
  turn();
}
static void timer_rang(void) {
  Cpu *c = me();
  c->timer_at = ~0ul;
  u64 n = now(), next = ~0ul;
  int alone = !line, taken = 1;
  for (Thread *t = all_threads; t; t = t->all) {
    if (!t->waits || t->until == ~0ul) continue;
    if (t->until <= n) { t->late = 1; taken &= runs(t); }
    else if (t->until < next) next = t->until;
  }
  if (line && c->now_on != c->idler) {
    if ((alone && !taken) || c->slice_end <= n) c->slice_end = 0;
    else timer_set(c->slice_end, n);
  }
  if (next != ~0ul) timer_by(next, n);
}
/* What a processor does with nothing to do. For a moment it looks for a
   thread by itself, which is far quicker than an interrupt; then it sleeps. */
static int work(void) { return *(Thread *volatile *)&line || *(volatile u64 *)&net_since; }
NORETURN static void idles(void) {
  Cpu *c = me();
  for (;;) {
    if (ncpus > 1) {
      __atomic_store_n(&c->polling, 1, __ATOMIC_SEQ_CST);
      for (u64 t = rdtsc() + khz / 1000 * IDLE_LOOKS; !work() && rdtsc() < t;) pause_();
      __atomic_store_n(&c->polling, 0, __ATOMIC_SEQ_CST);
    }
    __asm__ volatile("cli");
    if (work()) { lock(); turn(); unlock(); __asm__ volatile("sti"); }
    else __asm__ volatile("sti\n\thlt");
  }
}

/* ---------- signals: only the one for memory that is not there ---------- */

typedef struct { void (*handler)(int, siginfo_t *, void *); u64 flags; void (*back)(void); u64 mask; } Action;
static Action actions[65];
__attribute__((naked, used)) static void signal_back(void) { __asm__("mov $15, %eax\n\tsyscall\n"); }
/* The handler runs on the thread's stack for it, and rt_sigreturn, when it
   returns, goes on with what was: the fault again, unless it was mended. */
static int signal_send(Frame *f, int sig, u64 at) {
  Action *a = &actions[sig];
  if ((u64)a->handler < 2 || !cur->alt) return 0;
  u64 sp = (cur->alt + cur->alt_size - sizeof(Frame) - sizeof(siginfo_t)) & ~63ul;
  siginfo_t *si = (siginfo_t *)(sp + sizeof(Frame));
  /* (here a page that is not there would be one fault inside another) */
  for (u64 p = (sp - 8) & ~(PAGE - 1); p < cur->alt + cur->alt_size; p += PAGE) { u64 *e = entry(p, 0, 0); if ((!e || !(*e & P_WRITE)) && !page_missing(p, 2)) return 0; }
  memset(si, 0, sizeof *si);
  si->si_signo = sig; si->si_addr = (void *)at;
  *(Frame *)sp = *f;
  ((u64 *)sp)[-1] = (u64)signal_back;
  f->rip = (u64)a->handler; f->rsp = sp - 8;
  f->rdi = (u64)sig; f->rsi = (u64)si; f->rdx = sp;
  return 1;
}

static void device_irq(void);
NORETURN static void fault(Frame *f, u64 at) {
  say("panic: the processor stopped the program (exception "); say_hex(f->nr);
  say(", code "); say_hex(f->why);
  if (f->nr == 14) { say(", address "); say_hex(at); }
  say(", at "); say_hex(f->rip); say(")\n");
  vm_exit(139);
}
__attribute__((used)) void vm_trap(Frame *f) {
  if (f->nr >= 32) {
    if (f->nr == V_SPURIOUS) return;
    apic_w(0xb0, 0);
    if (f->nr == V_FLUSH) { Cpu *c = me(); u64 k = map_changes; SET_CR(3, CR(3)); c->flushed = k; return; }
    lock();
    if (f->nr == V_TIMER) timer_rang(); else if (f->nr == V_DEVICE) device_irq();
    if (cur == idle) { if (line || net_since) turn(); else me()->kicked = 0; }
    else if (net_since && cur != net) step_aside();
    else if (line && !me()->slice_end) step_aside();
    unlock();
    return;
  }
  u64 at = CR(2);
  int nested = me()->held;           /* a call of the program's, that touched its memory */
  if (!nested) lock();
  if (f->nr == 14 && page_missing(at, f->why)) { if (!nested) unlock(); return; }
  /* in this file it can only be a bad address the program gave a call */
  int here = f->rsp > 0x9000000000ul && f->rsp < 0xa000000000ul;
  int sig = f->nr == 14 || f->nr == 13 ? SIGSEGV : f->nr == 6 ? SIGILL : f->nr == 0 || f->nr == 16 || f->nr == 19 ? SIGFPE : SIGBUS;
  if (here || !signal_send(f, sig, at)) fault(f, at);
  if (!nested) unlock();
}

/* ---------- waiting for a number in memory to change ---------- */

static long futex_wake(u32 *at, int n, u32 bits) {
  int k = 0;
  /* the one that has waited longest first: threads are kept newest first */
  while (k < n) {
    Thread *t = NULL;
    for (Thread *x = all_threads; x; x = x->all) if (x->waits && x->futex == at && x->bits & bits) t = x;
    if (!t) break;
    runs(t);
    k++;
  }
  return k;
}
static u64 time_of(const struct timespec *ts) { return ts->tv_sec > 9000000000l ? ~0ul - 1 : (u64)ts->tv_sec * 1000000000 + (u64)ts->tv_nsec; }
static u64 since_1970(void) { return (u64)wall0 * 1000000000 + (u64)wall0_ns; }
static u64 later(u64 a, u64 b) { return a + b < a ? ~0ul - 1 : a + b; }
static long futex(u32 *at, int op, u32 v, const struct timespec *ts, u32 *at2, u32 v3) {
  int what = op & 127;
  switch (what) {
  case FUTEX_WAIT: case FUTEX_WAIT_BITSET: {
    if (__atomic_load_n(at, __ATOMIC_SEQ_CST) != v) return -EAGAIN;
    u64 until = ~0ul;
    if (ts) {
      until = time_of(ts);
      if (what == FUTEX_WAIT) until = later(now(), until);
      else if (op & FUTEX_CLOCK_REALTIME) until = until > since_1970() ? until - since_1970() : 0;
    }
    cur->futex = at; cur->bits = what == FUTEX_WAIT ? ~0u : v3;
    int was_late = wait_until(until);
    cur->futex = NULL;
    return was_late ? -ETIMEDOUT : 0;
  }
  case FUTEX_WAKE: return futex_wake(at, (int)v, ~0u);
  case FUTEX_WAKE_BITSET: return futex_wake(at, (int)v, v3);
  case FUTEX_REQUEUE: case FUTEX_CMP_REQUEUE: {
    if (what == FUTEX_CMP_REQUEUE && *at != v3) return -EAGAIN;
    long k = futex_wake(at, (int)v, ~0u);
    int more = (int)(u64)ts;
    for (Thread *t = all_threads; t && more > 0; t = t->all) if (t->waits && t->futex == at) { t->futex = at2; more--; k++; }
    return k;
  }
  }
  return -ENOSYS;
}

/* ---------- descriptors ---------- */

typedef struct File File;
typedef struct Watch Watch;
enum { F_CONSOLE = 1, F_NULL, F_RANDOM, F_TEXT, F_EVENT, F_EPOLL, F_PIPE, F_TCP, F_UDP };
struct Watch {               /* one descriptor in one epoll */
  Watch *next;               /* of the same file */
  Watch *ready; int is_ready;
  File *file, *epoll;
  int fd; u32 events; u64 data;
};
struct File {
  int kind, refs;
  Watch *watches;
  u64 count;                 /* an eventfd's, or how far a text has been read */
  const char *text;
  Watch *ready, *ready_end;  /* an epoll's: what may have something to say, oldest first */
};
typedef struct Datagram { struct Datagram *next; u32 addr; u16 port; u32 n; u8 data[]; } Datagram;
enum { S_NEW, S_LISTENS, S_CONNECTS, S_UP, S_OVER };
typedef struct Sock Sock;
struct Sock {
  File f;
  int id, state;
  u32 addr, peer; u16 port, peer_port;     /* as numbers, not in network order */
  /* the bytes that came and were not read, and those not yet acknowledged by the other side */
  u8 *in, *out;
  u32 in_at, in_n, out_at, out_n;
  int owned;                               /* the program has a descriptor for it */
  int known;                               /* the network's thread does */
  int ahead;                               /* bytes past in_n are there already, with a gap before them */
  int in_over, out_over, error, full, reuse;
  Sock *listener, *line, *line_end; int nline, most;   /* a listener's connections that wait to be accepted */
  Datagram *grams, *grams_end; int ngrams;             /* what came for a UDP socket, */
  Datagram *going, *going_end; int ngoing;             /* and what it sends */
  int tells; Sock *tell;                   /* what the network's thread has to hear of */
};
#define RING 65536u                        /* a power of two */
#define MAX_FDS 65536
static File **fds; static int nfds;        /* the table has room for so many */
static u8 *fd_flags;                       /* 1: it does not wait (O_NONBLOCK) */
static int fd_low;
typedef struct { File f; u8 data[4096]; } Pipe;   /* both ends are the one file; `count` bytes are in it, from the start */
static File console = { .kind = F_CONSOLE, .refs = 1 << 30 }, console_errors = { .kind = F_CONSOLE, .refs = 1 << 30 };

static u32 poll_file(File *f);
/* f may have changed: tell whoever watches it. */
static void changed(File *f, u32 what) {
  for (Watch *w = f->watches; w; w = w->next) {
    if (!(w->events & (what | EPOLLERR | EPOLLHUP)) || w->is_ready) continue;
    File *e = w->epoll;
    w->is_ready = 1; w->ready = NULL;
    if (e->ready) e->ready_end->ready = w; else e->ready = w;
    e->ready_end = w;
    changed(e, EPOLLIN);
  }
  for (Thread *t = all_threads; t; t = t->all) if (t->waits && t->polls) runs(t);
}
static File *file_at(int fd) { return fd >= 0 && fd < nfds ? fds[fd] : NULL; }
static int fd_new(File *f, int flags) {
  int i = fd_low;
  while (i < nfds && fds[i]) i++;
  if (i >= MAX_FDS) return -EMFILE;
  if (i == nfds) {
    int n = nfds ? nfds * 2 : 64;
    File **to = (File **)take((u64)n * sizeof(File *));
    u8 *more = (u8 *)take((u64)n);
    if (nfds) { memcpy(to, fds, (u64)nfds * sizeof(File *)); memcpy(more, fd_flags, (u64)nfds); give(fds); give(fd_flags); }
    fds = to; fd_flags = more; nfds = n;
  }
  fds[i] = f; fd_flags[i] = flags & O_NONBLOCK ? 1 : 0;
  f->refs++;
  fd_low = i + 1;
  return i;
}
static void watch_drop(Watch *w) {
  File *e = w->epoll;
  for (Watch **p = &w->file->watches; *p; p = &(*p)->next) if (*p == w) { *p = w->next; break; }
  if (w->is_ready) {
    Watch *prev = NULL;
    for (Watch *x = e->ready; x != w; x = x->ready) prev = x;
    if (prev) prev->ready = w->ready; else e->ready = w->ready;
    if (e->ready_end == w) e->ready_end = prev;
  }
  give(w);
}
static void sock_close(Sock *s);
static void file_drop(File *f) {
  if (--f->refs > 0) return;
  while (f->watches) watch_drop(f->watches);
  if (f->kind == F_EPOLL) {
    for (int i = 0; i < nfds; i++) if (fds[i]) for (Watch *w = fds[i]->watches, *n; w; w = n) { n = w->next; if (w->epoll == f) watch_drop(w); }
  }
  if (f->kind == F_TCP || f->kind == F_UDP) sock_close((Sock *)f);
  else if (f->kind != F_CONSOLE) give(f);
}
static long fd_close(int fd) {
  File *f = file_at(fd);
  if (!f) return -EBADF;
  for (Watch *w = f->watches, *n; w; w = n) { n = w->next; if (w->fd == fd) watch_drop(w); }
  fds[fd] = NULL;
  if (fd < fd_low) fd_low = fd;
  file_drop(f);
  return 0;
}
static File *file_new(int kind, u64 size) { File *f = (File *)take(size); f->kind = kind; return f; }

/* ---- random numbers: the processor's ---- */
static int has_rdrand = -1;
static void random_bytes(u8 *p, u64 n) {
  if (has_rdrand < 0) { u32 r[4]; cpuid(1, 0, r); has_rdrand = r[2] >> 30 & 1; }
  if (!has_rdrand) die("this processor has no rdrand, and there is no other source of random numbers: with QEMU, say -cpu max");
  while (n) {
    u64 v; u8 ok; int tries = 0;
    do __asm__ volatile("rdrand %0\n\tsetc %1" : "=r"(v), "=q"(ok)); while (!ok && ++tries < 1000);
    if (!ok) die("the processor's random numbers have run out");
    u64 k = n < 8 ? n : 8;
    memcpy(p, &v, k);
    p += k; n -= k;
  }
}

/* ---- sockets, the program's side ---- */

static Sock **socks; static int nsocks, sock_low;
static Sock *telling, *telling_end;
enum { T_CONNECT = 1, T_SEND = 2, T_ROOM = 4, T_CLOSE = 8, T_RESET = 16, T_GRAMS = 32 };
static u32 own_addr;                       /* the machine's, once the network is up */
static int net_up, nets;                   /* nets: there is a network card */
static u16 port_next = 32768;

static Sock *sock_new(int kind) {
  int i = sock_low;
  while (i < nsocks && socks[i]) i++;
  if (i == nsocks) {
    int n = nsocks ? nsocks * 2 : 64;
    Sock **to = (Sock **)take((u64)n * sizeof(Sock *));
    if (nsocks) { memcpy(to, socks, (u64)nsocks * sizeof(Sock *)); give(socks); }
    socks = to; nsocks = n;
  }
  Sock *s = (Sock *)file_new(kind, sizeof(Sock));
  s->id = i;
  socks[i] = s;
  sock_low = i + 1;
  return s;
}
static Sock *sock_at(i64 id) { return id >= 0 && id < nsocks ? socks[id] : NULL; }
/* The network's thread has to look at s. */
static void tell(Sock *s, int what) {
  if (!s->tells) { s->tell = NULL; if (telling) telling_end->tell = s; else telling = s; telling_end = s; }
  s->tells |= what;
  if (net && net->waits) runs(net);
}
static u8 *rings[64]; static int nrings;   /* those of connections that are over */
static u8 *ring_new(void) {
  if (nrings) return rings[--nrings];
  long at = map(0, 2 * RING, PROT_READ | PROT_WRITE, 0);
  if (at < 0) page_none();
  return (u8 *)at;
}
static void rings_give(Sock *s) {
  if (!s->in) return;
  if (nrings < 64) {
    advise((u64)s->in + PAGE * 4, RING - PAGE * 4, MADV_DONTNEED);
    advise((u64)s->out + PAGE * 4, RING - PAGE * 4, MADV_DONTNEED);
    rings[nrings++] = s->in;
  } else unmap((u64)s->in, (u64)s->in + 2 * RING);
  s->in = s->out = NULL;
}
static void rings_need(Sock *s) { if (!s->in) { s->in = ring_new(); s->out = s->in + RING; } }
static void ring_put(u8 *r, u32 at, const u8 *p, u32 n) {
  at &= RING - 1;
  u32 k = n < RING - at ? n : RING - at;
  memcpy(r + at, p, k);
  if (k < n) memcpy(r, p + k, n - k);
}
static void ring_get(const u8 *r, u32 at, u8 *p, u32 n) {
  at &= RING - 1;
  u32 k = n < RING - at ? n : RING - at;
  memcpy(p, r + at, k);
  if (k < n) memcpy(p + k, r, n - k);
}
static void sock_free(Sock *s) {
  if (s->owned || s->known || s->tells) return;
  rings_give(s);
  for (Datagram *d = s->grams, *n; d; d = n) { n = d->next; give(d); }
  for (Datagram *d = s->going, *n; d; d = n) { n = d->next; give(d); }
  socks[s->id] = NULL;
  if (s->id < sock_low) sock_low = s->id;
  give(s);
}
static void sock_close(Sock *s) {
  s->owned = 0;
  while (s->line) {              /* nobody will accept them */
    Sock *c = s->line;
    s->line = c->line; c->line = NULL;
    c->listener = NULL; c->owned = 0;
    tell(c, T_RESET);
  }
  for (int i = 0; s->state == S_LISTENS && i < nsocks; i++) if (socks[i] && socks[i]->listener == s) { socks[i]->listener = NULL; socks[i]->owned = 0; tell(socks[i], T_RESET); }
  s->state = s->state == S_LISTENS ? S_OVER : s->state;
  /* what came and was not read is lost, and the other side is told, as Linux does */
  if (s->known) tell(s, s->in_n && s->f.kind == F_TCP ? T_RESET : T_CLOSE);
  else if (s->ngoing) tell(s, T_GRAMS);
  else sock_free(s);
}
static u32 sock_poll(Sock *s) {
  u32 e = 0;
  if (s->f.kind == F_UDP) return (s->grams ? EPOLLIN | EPOLLRDNORM : 0) | (s->error ? EPOLLERR : 0) | EPOLLOUT | EPOLLWRNORM;
  if (s->state == S_LISTENS) return s->line ? EPOLLIN | EPOLLRDNORM : 0;
  if (s->error) e |= EPOLLERR;
  if (s->state == S_CONNECTS) return e;
  if (s->state == S_NEW) return EPOLLOUT | EPOLLHUP;
  if (s->in_n || s->in_over) e |= EPOLLIN | EPOLLRDNORM;
  if (s->in_over) e |= EPOLLRDHUP;
  if (s->state == S_OVER || (s->in_over && s->out_over)) e |= EPOLLHUP;
  if (s->out_n < RING || s->state == S_OVER) e |= EPOLLOUT | EPOLLWRNORM;
  return e;
}
/* An address as the program gives one: IPv4, or IPv6 that stands for it
   (::, and ::ffff:1.2.3.4). */
static int addr_in(const void *p, u32 n, u32 *addr, u16 *port) {
  const struct sockaddr_in *a = (const struct sockaddr_in *)p;
  if (n >= sizeof *a && a->sin_family == AF_INET) { *addr = __builtin_bswap32(a->sin_addr.s_addr); *port = __builtin_bswap16(a->sin_port); return 0; }
  const struct sockaddr_in6 *b = (const struct sockaddr_in6 *)p;
  if (n < 28 || b->sin6_family != AF_INET6) return -EAFNOSUPPORT;
  const u8 *q = (const u8 *)&b->sin6_addr;
  int zero = 1;
  for (int i = 0; i < 10; i++) zero &= !q[i];
  u32 v4; memcpy(&v4, q + 12, 4); v4 = __builtin_bswap32(v4);
  *port = __builtin_bswap16(b->sin6_port);
  if (zero && q[10] == 255 && q[11] == 255) { *addr = v4; return 0; }
  if (zero && !q[10] && !q[11] && v4 <= 1) { *addr = v4 ? 0x7f000001 : 0; return 0; }
  return -ENETUNREACH;
}
static void addr_out(void *p, u32 *n, u32 addr, u16 port) {
  if (!p) return;
  struct sockaddr_in a;
  memset(&a, 0, sizeof a);
  a.sin_family = AF_INET; a.sin_addr.s_addr = __builtin_bswap32(addr); a.sin_port = __builtin_bswap16(port);
  memcpy(p, &a, *n < sizeof a ? *n : sizeof a);
  *n = sizeof a;
}
static int port_taken(int kind, u16 port, u32 addr, int reuse) {
  for (int i = 0; i < nsocks; i++) {
    Sock *s = socks[i];
    if (s && s->owned && s->f.kind == kind && s->port == port && !s->peer_port && (!addr || !s->addr || addr == s->addr) && !(reuse && s->reuse)) return 1;
  }
  return 0;
}
static u16 port_free(int kind) {
  for (int i = 0; i < 28000; i++) {
    u16 p = port_next;
    port_next = p >= 60999 ? 32768 : (u16)(p + 1);
    if (!port_taken(kind, p, 0, 0)) return p;
  }
  return 0;
}
static Sock *sock_of(int fd) { File *f = file_at(fd); return f && (f->kind == F_TCP || f->kind == F_UDP) ? (Sock *)f : NULL; }
/* The call waits for the descriptor, unless it is one that does not. */
static int must_wait(int fd, int flags) { return !(fd_flags[fd] & 1) && !(flags & MSG_DONTWAIT); }
static void wait_change(u64 until) { cur->polls = 1; wait_until(until); cur->polls = 0; }

static long tcp_read(int fd, Sock *s, u8 *p, u64 n, int flags) {
  for (;;) {
    if (s->in_n) break;
    if (s->error) { int e = s->error; s->error = 0; return -e; }
    if (s->in_over || s->state == S_OVER) return 0;
    if (s->state != S_UP && s->state != S_CONNECTS) return -ENOTCONN;
    if (!n) return 0;
    if (!must_wait(fd, flags)) return -EAGAIN;
    wait_change(~0ul);
    if (file_at(fd) != &s->f) return -EBADF;
  }
  u32 k = n < s->in_n ? (u32)n : s->in_n;
  ring_get(s->in, s->in_at, p, k);
  if (flags & MSG_PEEK) return k;
  u32 was = s->in_n;
  s->in_at += k; s->in_n -= k;
  if (!s->in_n && !s->ahead) s->in_at = 0;  /* so that a short exchange stays in one page */
  if (was >= RING / 2 && s->in_n < RING / 2) tell(s, T_ROOM);
  return k;
}
static long tcp_write(int fd, Sock *s, const u8 *p, u64 n, int flags) {
  u64 done = 0;
  while (done < n || !n) {
    if (s->error) { int e = s->error; s->error = 0; return done ? (long)done : -e; }
    if (s->out_over || s->state == S_OVER) return done ? (long)done : -EPIPE;
    if (s->state != S_UP) return done ? (long)done : s->state == S_CONNECTS ? -EAGAIN : -ENOTCONN;
    if (!n) return 0;
    u32 room = RING - s->out_n;
    if (room) {
      u32 k = n - done < room ? (u32)(n - done) : room;
      ring_put(s->out, s->out_at + s->out_n, p + done, k);
      s->out_n += k; done += k;
      tell(s, T_SEND);
      continue;
    }
    s->full = 1;
    if (!must_wait(fd, flags)) return done ? (long)done : -EAGAIN;
    wait_change(~0ul);
    if (file_at(fd) != &s->f) return done ? (long)done : -EBADF;
  }
  return (long)done;
}
static long udp_write(Sock *s, const struct iovec *v, u64 nv, const void *to, u32 tn) {
  u32 addr = s->peer; u16 port = s->peer_port;
  if (to) { int e = addr_in(to, tn, &addr, &port); if (e) return e; }
  if (!port) return -EDESTADDRREQ;
  if (s->error) { int e = s->error; s->error = 0; return -e; }
  u64 n = 0;
  for (u64 i = 0; i < nv; i++) n += v[i].iov_len;
  if (n > 1472) return -EMSGSIZE;
  if (s->ngoing >= 256) return -EAGAIN;
  if (!s->port) s->port = port_free(F_UDP);
  Datagram *d = (Datagram *)take(sizeof(Datagram) + n);
  d->addr = addr ? addr : 0x7f000001; d->port = port;
  for (u64 i = 0; i < nv; i++) { memcpy(d->data + d->n, v[i].iov_base, v[i].iov_len); d->n += (u32)v[i].iov_len; }
  if (s->going) s->going_end->next = d; else s->going = d;
  s->going_end = d; s->ngoing++;
  tell(s, T_GRAMS);
  return (long)n;
}
static long udp_read(int fd, Sock *s, const struct iovec *v, u64 nv, int flags, void *from, u32 *fn, int *cut) {
  while (!s->grams) {
    if (s->error) { int e = s->error; s->error = 0; return -e; }
    if (!must_wait(fd, flags)) return -EAGAIN;
    wait_change(~0ul);
    if (file_at(fd) != &s->f) return -EBADF;
  }
  Datagram *d = s->grams;
  if (from) addr_out(from, fn, d->addr, d->port);
  u32 k = 0;
  for (u64 i = 0; i < nv && k < d->n; i++) {
    u32 m = d->n - k < v[i].iov_len ? d->n - k : (u32)v[i].iov_len;
    memcpy(v[i].iov_base, d->data + k, m);
    k += m;
  }
  if (cut) *cut = k < d->n;
  long r = flags & MSG_TRUNC ? (long)d->n : (long)k;
  if (!(flags & MSG_PEEK)) { s->grams = d->next; s->ngrams--; give(d); }
  return r;
}

static long do_socket(int family, int type, int proto) {
  (void)proto;
  if (family != AF_INET && family != AF_INET6) return -EAFNOSUPPORT;
  int t = type & 15;
  if (t != SOCK_STREAM && t != SOCK_DGRAM) return -ESOCKTNOSUPPORT;
  Sock *s = sock_new(t == SOCK_STREAM ? F_TCP : F_UDP);
  s->owned = 1;
  if (t == SOCK_DGRAM) s->state = S_UP;
  int fd = fd_new(&s->f, type & SOCK_NONBLOCK ? O_NONBLOCK : 0);
  if (fd < 0) { s->owned = 0; sock_free(s); }
  return fd;
}
static long do_bind(Sock *s, const void *a, u32 n) {
  u32 addr; u16 port;
  int e = addr_in(a, n, &addr, &port);
  if (e) return e;
  if (s->port) return -EINVAL;
  if (addr && addr >> 24 != 127 && addr != own_addr) return -EADDRNOTAVAIL;
  if (!port) port = port_free(s->f.kind);
  else if (port_taken(s->f.kind, port, addr, s->reuse)) return -EADDRINUSE;
  s->addr = addr; s->port = port;
  return 0;
}
static long do_connect(int fd, Sock *s, const void *a, u32 n) {
  u32 addr; u16 port;
  int e = addr_in(a, n, &addr, &port);
  if (e) return e;
  if (!addr) addr = 0x7f000001;
  if (!own_addr && addr >> 24 != 127) return -ENETUNREACH;
  if (s->f.kind == F_UDP) { s->peer = addr; s->peer_port = port; if (!s->port) s->port = port_free(F_UDP); return 0; }
  if (s->state == S_CONNECTS) return -EALREADY;
  if (s->state != S_NEW) return -EISCONN;
  if (!s->port) s->port = port_free(F_TCP);
  if (!s->port) return -EADDRNOTAVAIL;
  s->peer = addr; s->peer_port = port;
  s->state = S_CONNECTS;
  rings_need(s);
  s->known = 1;
  tell(s, T_CONNECT);
  if (!must_wait(fd, 0)) return -EINPROGRESS;
  while (s->state == S_CONNECTS) { wait_change(~0ul); if (file_at(fd) != &s->f) return -EBADF; }
  if (s->error) { e = s->error; s->error = 0; return -e; }
  return 0;
}
static long do_accept(int fd, Sock *s, void *a, u32 *n, int flags) {
  if (s->f.kind != F_TCP || s->state != S_LISTENS) return -EINVAL;
  while (!s->line) {
    if (!must_wait(fd, 0)) return -EAGAIN;
    wait_change(~0ul);
    if (file_at(fd) != &s->f) return -EBADF;
    if (s->state != S_LISTENS) return -EINVAL;
  }
  Sock *c = s->line;
  int k = fd_new(&c->f, flags & SOCK_NONBLOCK ? O_NONBLOCK : 0);
  if (k < 0) return k;
  s->line = c->line; s->nline--;
  c->line = NULL; c->listener = NULL; c->owned = 1;
  addr_out(a, n, c->peer, c->peer_port);
  return k;
}
static long do_message(int fd, Sock *s, struct msghdr *m, int flags, int sends) {
  long r = 0;
  if (s->f.kind == F_UDP) {
    if (sends) return udp_write(s, m->msg_iov, m->msg_iovlen, m->msg_name, m->msg_namelen);
    int cut = 0;
    r = udp_read(fd, s, m->msg_iov, m->msg_iovlen, flags, m->msg_name, &m->msg_namelen, &cut);
    if (r >= 0) { m->msg_flags = cut ? MSG_TRUNC : 0; m->msg_controllen = 0; }
    return r;
  }
  for (u64 i = 0; i < (u64)m->msg_iovlen; i++) {
    struct iovec *v = &m->msg_iov[i];
    if (!v->iov_len) continue;
    long k = sends ? tcp_write(fd, s, v->iov_base, v->iov_len, flags) : tcp_read(fd, s, v->iov_base, v->iov_len, r ? flags | MSG_DONTWAIT : flags);
    if (k < 0) return r ? r : k;
    r += k;
    if ((u64)k < v->iov_len) break;
  }
  if (!sends) { m->msg_flags = 0; m->msg_controllen = 0; }
  return r;
}

/* ---- reading, writing and watching any of them ---- */

/* A serial port has no end. A person types control-D for it; and what
   `limen run` sends is counted (`limen.stdin=ttyS1`): how many bytes there
   were comes as a line of the second port, once there are no more. The
   first bytes sent to a port can be lost: QEMU resets it as it starts, and
   turning its queue of 16 on empties it. So a few come that say nothing, on
   both, and on this one a 1 after them. */
static int stdin_counted;
static u64 stdin_here, stdin_all = ~0ul;
static int stdin_over(void) {
  static u64 v; static int digits;
  while (stdin_counted && stdin_all == ~0ul && inb(0x2f8 + 5) & 1) {
    u8 c = inb(0x2f8);
    if (c >= '0' && c <= '9') { v = v * 10 + (u64)(c - '0'); digits++; }
    else if (digits) stdin_all = v;
  }
  return stdin_here >= stdin_all;
}
static int stdin_ready(void) {
  static int queue;
  u8 s = inb(COM + 5);
  if (s == 255) return 0;
  if (stdin_counted && queue < 2) {
    if (!queue) { outb(COM + 2, 0xc1); queue = 1; }
    u8 c;
    while ((c = inb(COM)) > 1) {}   /* 0: there is none. Reading is also what has QEMU send more */
    if (!c) return 0;
    queue = 2;
    s = inb(COM + 5);
  }
  return s & 1;
}
/* (nothing rings when a byte comes to the console: it is asked again) */
static int console_waits = 1;       /* it had nothing when last asked */
static u64 console_again(void) { return now() + (stdin_counted ? 200000 : 5000000); }
static long console_read(int fd, u8 *p, u64 n) {
  if (!n) return 0;
  for (;;) {
    u64 k = 0;
    for (int quiet = 0; k < n && quiet < 200; ) {
      if (!stdin_ready()) { if (!k) break; quiet++; continue; }
      quiet = 0;
      u8 c = inb(COM);
      if (stdin_counted) { p[k++] = c; stdin_here++; continue; }
      if (c == 4 && !k) return 0;                       /* control-D */
      p[k++] = c == '\r' ? '\n' : c;
      if (c == '\r' || c == '\n') break;
    }
    if (k) return (long)k;
    if (stdin_over()) return 0;
    if (fd_flags[fd] & 1) { console_waits = 1; return -EAGAIN; }
    wait_until(console_again());
  }
}
static long do_read(int fd, u8 *p, u64 n) {
  File *f = file_at(fd);
  if (!f) return -EBADF;
  switch (f->kind) {
  case F_CONSOLE: return console_read(fd, p, n);
  case F_NULL: return 0;
  case F_RANDOM: random_bytes(p, n); return (long)n;
  case F_TEXT: {
    u64 all = len_of(f->text), k = f->count < all ? all - f->count : 0;
    if (k > n) k = n;
    memcpy(p, f->text + f->count, k);
    f->count += k;
    return (long)k;
  }
  case F_PIPE: {
    Pipe *q = (Pipe *)f;
    if (!n) return 0;
    while (!f->count) { if (!must_wait(fd, 0)) return -EAGAIN; wait_change(~0ul); if (file_at(fd) != f) return -EBADF; }
    if (n > f->count) n = f->count;
    memcpy(p, q->data, n);
    f->count -= n;
    for (u64 i = 0; i < f->count; i++) q->data[i] = q->data[i + n];
    changed(f, EPOLLOUT);
    return (long)n;
  }
  case F_EVENT:
    if (n < 8) return -EINVAL;
    while (!f->count) { if (!must_wait(fd, 0)) return -EAGAIN; wait_change(~0ul); if (file_at(fd) != f) return -EBADF; }
    memcpy(p, &f->count, 8);
    f->count = 0;
    changed(f, EPOLLOUT);
    return 8;
  case F_TCP: return tcp_read(fd, (Sock *)f, p, n, 0);
  case F_UDP: { struct iovec v = { p, n }; return udp_read(fd, (Sock *)f, &v, 1, 0, NULL, NULL, NULL); }
  }
  return -EINVAL;
}
static long do_write(int fd, const u8 *p, u64 n) {
  File *f = file_at(fd);
  if (!f) return -EBADF;
  switch (f->kind) {
  case F_CONSOLE:
    if (n > 256) n = 256;          /* a byte can take 16 us; the other processors have their turn between two calls */
    say_at(f == &console ? COM : (u16)stderr_port, (const char *)p, n);
    return (long)n;
  case F_NULL: return (long)n;
  case F_PIPE: {
    Pipe *q = (Pipe *)f;
    if (!n) return 0;
    while (f->count == sizeof q->data) { if (!must_wait(fd, 0)) return -EAGAIN; wait_change(~0ul); if (file_at(fd) != f) return -EBADF; }
    if (n > sizeof q->data - f->count) n = sizeof q->data - f->count;
    memcpy(q->data + f->count, p, n);
    f->count += n;
    changed(f, EPOLLIN);
    return (long)n;
  }
  case F_EVENT: { u64 v; if (n < 8) return -EINVAL; memcpy(&v, p, 8); f->count += v; changed(f, EPOLLIN); return 8; }
  case F_TCP: return tcp_write(fd, (Sock *)f, p, n, 0);
  case F_UDP: { struct iovec v = { (void *)p, n }; return udp_write((Sock *)f, &v, 1, NULL, 0); }
  }
  return -EBADF;
}
static long do_vector(int fd, const struct iovec *v, u64 n, int writes) {
  long r = 0;
  for (u64 i = 0; i < n; i++) {
    if (!v[i].iov_len) continue;
    long k = writes ? do_write(fd, v[i].iov_base, v[i].iov_len) : do_read(fd, v[i].iov_base, v[i].iov_len);
    if (k < 0) return r ? r : k;
    r += k;
    if ((u64)k < v[i].iov_len || !writes) break;
  }
  return r;
}
static u32 poll_file(File *f) {
  switch (f->kind) {
  case F_CONSOLE:
    if (stdin_ready() || stdin_over()) return EPOLLOUT | EPOLLIN;
    console_waits = 1;
    return EPOLLOUT;
  case F_EVENT: return EPOLLOUT | (f->count ? EPOLLIN : 0);
  case F_PIPE: return (f->count < sizeof ((Pipe *)f)->data ? EPOLLOUT : 0) | (f->count ? EPOLLIN : 0);
  case F_EPOLL: for (Watch *w = f->ready; w; w = w->ready) if (poll_file(w->file) & (w->events | EPOLLERR | EPOLLHUP)) return EPOLLIN; return 0;
  case F_TCP: case F_UDP: return sock_poll((Sock *)f);
  }
  return EPOLLIN | EPOLLOUT;
}
static void watch_ready(Watch *w) {
  File *e = w->epoll;
  if (w->is_ready) return;
  w->is_ready = 1; w->ready = NULL;
  if (e->ready) e->ready_end->ready = w; else e->ready = w;
  e->ready_end = w;
}
static long epoll_change(int ep, int op, int fd, const struct epoll_event *ev) {
  File *e = file_at(ep), *f = file_at(fd);
  if (!e || !f) return -EBADF;
  if (e->kind != F_EPOLL || e == f) return -EINVAL;
  if (f->kind == F_TEXT || f->kind == F_NULL || f->kind == F_RANDOM) return -EPERM;
  Watch *w = f->watches;
  while (w && !(w->epoll == e && w->fd == fd)) w = w->next;
  if (op == EPOLL_CTL_DEL) { if (!w) return -ENOENT; watch_drop(w); return 0; }
  if (op == EPOLL_CTL_ADD) {
    if (w) return -EEXIST;
    w = (Watch *)take(sizeof(Watch));
    w->file = f; w->epoll = e; w->fd = fd;
    w->next = f->watches; f->watches = w;
  } else if (!w) return -ENOENT;
  w->events = ev->events; w->data = ev->data.u64;
  if (poll_file(f) & (w->events | EPOLLERR | EPOLLHUP)) { watch_ready(w); changed(e, EPOLLIN); }
  return 0;
}
static long epoll_take(int ep, struct epoll_event *evs, int most, u64 until) {
  for (;;) {
    File *e = file_at(ep);
    if (!e) return -EBADF;
    if (e->kind != F_EPOLL || most <= 0) return -EINVAL;
    int n = 0, typed = 0;
    for (Watch *w = console.watches; w; w = w->next) if (w->epoll == e && w->events & EPOLLIN) {
      typed = 1;
      if (console_waits && poll_file(&console) & EPOLLIN) { console_waits = 0; watch_ready(w); }
    }
    Watch *last = e->ready_end;
    for (Watch *w = e->ready; w && n < most;) {
      int end = w == last;
      e->ready = w->ready;
      if (!e->ready) e->ready_end = NULL;
      w->is_ready = 0;
      u32 have = poll_file(w->file) & (w->events | EPOLLERR | EPOLLHUP);
      if (have) {
        evs[n].events = have; evs[n].data.u64 = w->data;
        n++;
        if (w->events & EPOLLONESHOT) w->events = 0;
        else if (!(w->events & EPOLLET)) watch_ready(w);
      }
      if (end) break;
      w = e->ready;
    }
    if (n || !until) return n;
    if (until != ~0ul && now() >= until) return 0;
    u64 again = typed ? console_again() : ~0ul;
    wait_change(again < until ? again : until);
  }
}
static long do_poll(struct pollfd *p, u64 n, u64 until) {
  for (;;) {
    int k = 0, typed = 0;
    for (u64 i = 0; i < n; i++) {
      p[i].revents = 0;
      if (p[i].fd < 0) continue;
      File *f = file_at(p[i].fd);
      u32 have = f ? poll_file(f) & ((u32)(u16)p[i].events | POLLERR | POLLHUP) : POLLNVAL;
      p[i].revents = (short)have;
      if (have) k++;
      if (f && f->kind == F_CONSOLE && p[i].events & POLLIN) typed = 1;
    }
    if (k || !until || (until != ~0ul && now() >= until)) return k;
    u64 again = typed ? console_again() : ~0ul;
    wait_change(again < until ? again : until);
  }
}

/* The few files there are. */
static char resolv[256];
static File *text_file(const char *t) { File *f = file_new(F_TEXT, sizeof(File)); f->text = t; return f; }
static long do_open(const char *path, int flags) {
  File *f = NULL;
  if (same(path, "/dev/null")) f = file_new(F_NULL, sizeof(File));
  else if (same(path, "/dev/urandom") || same(path, "/dev/random")) f = file_new(F_RANDOM, sizeof(File));
  else if (same(path, "/etc/resolv.conf") && resolv[0]) f = text_file(resolv);
  else if (same(path, "/proc/self/statm")) {      /* what the metrics module says the program takes */
    static char t[64]; u64 n = pages_all - pages_free; int i = 63;
    do t[--i] = (char)('0' + n % 10); while (n /= 10);
    t[i - 1] = ' '; t[i - 2] = '0';
    f = text_file(t + i - 2);
  }
  else if (same(path, "/etc/hosts")) f = text_file("127.0.0.1 localhost\n");
  if (!f) return flags & O_CREAT ? -EROFS : -ENOENT;
  int fd = fd_new(f, flags);
  if (fd < 0) give(f);
  return fd;
}
static long do_stat(int fd, struct stat *st) {
  File *f = file_at(fd);
  if (!f) return -EBADF;
  memset(st, 0, sizeof *st);
  st->st_blksize = PAGE; st->st_nlink = 1; st->st_ino = (u64)fd + 1;
  st->st_mode = f->kind == F_TEXT ? S_IFREG | 0444 : f->kind == F_TCP || f->kind == F_UDP ? S_IFSOCK | 0777 : f->kind == F_EVENT || f->kind == F_EPOLL ? 0600 : S_IFCHR | 0666;
  if (f->kind == F_TEXT) st->st_size = (i64)len_of(f->text);
  return 0;
}
static long do_option(Sock *s, int level, int name, void *p, u32 *n, int sets) {
  int v = 0;
  if (sets) {
    if (level == IPPROTO_UDP) return -ENOPROTOOPT;      /* no batches of datagrams */
    if (*n >= 4) memcpy(&v, p, 4);
    if (level == SOL_SOCKET && name == SO_REUSEPORT) return -ENOPROTOOPT;
    if (level == SOL_SOCKET && name == SO_REUSEADDR) s->reuse = v != 0;
    return 0;
  }
  if (level != SOL_SOCKET && !(level == IPPROTO_TCP && name == TCP_NODELAY)) return -ENOPROTOOPT;
  switch (name) {
  case SO_ERROR: v = s->error; s->error = 0; break;
  case SO_TYPE: v = s->f.kind == F_TCP ? SOCK_STREAM : SOCK_DGRAM; break;
  case SO_ACCEPTCONN: v = s->state == S_LISTENS; break;
  case SO_SNDBUF: case SO_RCVBUF: v = RING; break;
  case SO_REUSEADDR: v = s->reuse; break;
  case SO_DOMAIN: v = AF_INET; break;
  case TCP_NODELAY: v = 1; break;
  default: return -ENOPROTOOPT;
  }
  if (*n > 4) *n = 4;
  memcpy(p, &v, *n);
  return 0;
}

/* ---------- the calls ---------- */

#define NET_WAIT 1000     /* this file's own (vm_net_wait) */
static u64 until_ms(int ms) { return ms < 0 ? ~0ul : !ms ? 0 : now() + (u64)ms * 1000000; }
static long nap(int clock, int flags, const struct timespec *ts) {
  if (ts->tv_nsec < 0 || ts->tv_nsec > 999999999 || ts->tv_sec < 0) return -EINVAL;
  u64 t = time_of(ts);
  if (!(flags & TIMER_ABSTIME)) t = later(now(), t);
  else if (clock == CLOCK_REALTIME) t = t > since_1970() ? t - since_1970() : 0;
  wait_until(t);
  return 0;
}
static int nic_rang;
static long start_thread(Frame *f) {
  if (!(f->rdi & CLONE_VM) || !(f->rdi & CLONE_THREAD)) return -ENOSYS;       /* no other processes */
  Thread *t = thread_new();
  *thread_frame(t) = *f;
  thread_frame(t)->rax = 0;
  thread_frame(t)->rsp = f->rsi;
  t->fs = f->rdi & CLONE_SETTLS ? f->r8 : rdmsr(0xC0000100);
  if (f->rdi & CLONE_PARENT_SETTID) *(int *)f->rdx = t->id;
  if (f->rdi & CLONE_CHILD_SETTID) *(int *)f->r10 = t->id;
  if (f->rdi & CLONE_CHILD_CLEARTID) t->clear = (u32 *)f->r10;
  thread_ready(t);
  t->waits = 1;
  runs(t);
  return t->id;
}
/* The program ends, and with it the machine. What it wrote to its connections
   may still be on the way: a system would see to that afterwards, so this
   closes them and waits, for a while, until the other side has it all. */
#define LAST_WORDS 3000000000ul
static Thread *leaving;
static int unsent(void) {
  if (telling || !net->waits) return 1;
  for (int i = 0; i < nsocks; i++) if (socks[i] && socks[i]->known && (socks[i]->out_n || socks[i]->ngoing)) return 1;
  return 0;
}
NORETURN static void leave(int code) {
  if (net && nets && cur != net) {
    leaving = cur;
    for (int i = 0; i < nfds; i++) if (fds[i] && (fds[i]->kind == F_TCP || fds[i]->kind == F_UDP)) fd_close(i);
    u64 end = now() + LAST_WORDS;
    while (unsent() && now() < end) wait_until(now() + 1000000);
  }
  vm_exit(code);
}
NORETURN static void end_thread(int code) {
  if (cur->clear) { *cur->clear = 0; futex_wake(cur->clear, 1, ~0u); }
  int others = 0;
  for (Thread *t = all_threads; t; t = t->all) others += t != cur && !t->idles && t != net;
  if (!others) leave(code);
  if (dead) thread_free(dead);
  me()->ended = cur;
  cur->waits = 1;
  turn();
  __builtin_unreachable();
}

static long call(Frame *f, u64 a, u64 b, u64 c, u64 d, u64 e, u64 g) {
  while (leaving && cur != leaving && cur != net) { cur->waits = 1; turn(); }     /* the program is over */
  switch (f->nr) {
  case SYS_read: return do_read((int)a, (u8 *)b, c);
  case SYS_write: return do_write((int)a, (const u8 *)b, c);
  case SYS_readv: return do_vector((int)a, (const struct iovec *)b, c, 0);
  case SYS_writev: return do_vector((int)a, (const struct iovec *)b, c, 1);
  case SYS_open: return do_open((const char *)a, (int)b);
  case SYS_openat: return do_open((const char *)b, (int)c);
  case SYS_close: return fd_close((int)a);
  case SYS_fstat: return do_stat((int)a, (struct stat *)b);
  case SYS_lseek: {
    File *x = file_at((int)a);
    if (!x) return -EBADF;
    if (x->kind != F_TEXT) return -ESPIPE;
    i64 to = (i64)b + (c == SEEK_CUR ? (i64)x->count : c == SEEK_END ? (i64)len_of(x->text) : 0);
    if (to < 0) return -EINVAL;
    x->count = (u64)to;
    return to;
  }
  case SYS_stat: case SYS_lstat: case SYS_access: case SYS_newfstatat: case SYS_faccessat: case SYS_faccessat2: case SYS_statx: case SYS_readlink: case SYS_readlinkat: return -ENOENT;
  case SYS_unlink: case SYS_unlinkat: case SYS_rename: case SYS_renameat: case SYS_renameat2: case SYS_mkdir: case SYS_mkdirat: case SYS_rmdir: return -EROFS;
  case SYS_fcntl: {
    File *x = file_at((int)a);
    if (!x) return -EBADF;
    if (b == F_GETFL) return O_RDWR | (fd_flags[a] & 1 ? O_NONBLOCK : 0);
    if (b == F_SETFL) { fd_flags[a] = c & O_NONBLOCK ? 1 : 0; return 0; }
    if (b == F_GETFD) return FD_CLOEXEC;
    if (b == F_SETFD) return 0;
    if (b == F_DUPFD || b == F_DUPFD_CLOEXEC) return fd_new(x, fd_flags[a] & 1 ? O_NONBLOCK : 0);
    return -EINVAL;
  }
  case SYS_ioctl: return a < 3 && b == 0x5413 /* TIOCGWINSZ */ && file_at((int)a) && file_at((int)a)->kind == F_CONSOLE ? 0 : -ENOTTY;
  case SYS_mmap: return d & MAP_ANONYMOUS ? map(a, b, (int)c, (int)d) : -ENODEV;
  case SYS_munmap: if (a & (PAGE - 1) || !b) return -EINVAL; unmap(a, a + ROUND(b, PAGE)); return 0;
  case SYS_mprotect: return protect(a, b, (int)c);
  case SYS_madvise: return advise(a, b, (int)c);
  case SYS_brk: return 0;
  case SYS_futex: return futex((u32 *)a, (int)b, (u32)c, (const struct timespec *)d, (u32 *)e, (u32)g);
  case SYS_sched_yield: step_aside(); return 0;
  case SYS_clone: return start_thread(f);
  case SYS_exit: end_thread((int)a);
  case SYS_exit_group: leave((int)a);
  case SYS_kill: case SYS_tkill: case SYS_tgkill: vm_exit(128 + (int)(f->nr == SYS_tgkill ? c : b));
  case SYS_set_tid_address: cur->clear = (u32 *)a; return cur->id;
  case SYS_getpid: return 1;
  case SYS_gettid: return cur->id;
  case SYS_getppid: case SYS_getuid: case SYS_geteuid: case SYS_getgid: case SYS_getegid: case SYS_umask: return 0;
  case SYS_arch_prctl: if (a != 0x1002) return -EINVAL; wrmsr(0xC0000100, b); return 0;
  case SYS_prctl: case SYS_setrlimit: return 0;
  case SYS_membarrier: others_forget(); return 0;
  case SYS_rt_sigprocmask: if (c) memset((void *)c, 0, 8); return 0;
  case SYS_rt_sigaction:
    if (a < 1 || a > 64) return -EINVAL;
    { Action was = actions[a]; if (b) actions[a] = *(const Action *)b; if (c) *(Action *)c = was; }
    return 0;
  case SYS_sigaltstack:
    if (b) { stack_t *was = (stack_t *)b; was->ss_sp = (void *)cur->alt; was->ss_size = cur->alt_size; was->ss_flags = cur->alt ? 0 : SS_DISABLE; }
    if (a) { const stack_t *s = (const stack_t *)a; int off = s->ss_flags & SS_DISABLE; cur->alt = off ? 0 : (u64)s->ss_sp; cur->alt_size = off ? 0 : s->ss_size; }
    return 0;
  case SYS_rt_sigreturn:
    *f = *(Frame *)f->rsp;             /* (the handler's return took the word below it) */
    unlock();
    __asm__ volatile("mov %0, %%rsp\n\tjmp vm_back" : : "r"(f));
    __builtin_unreachable();
  case SYS_clock_gettime: case SYS_clock_getres: {
    struct timespec *ts = (struct timespec *)b;
    if (!ts) return 0;
    if (f->nr == SYS_clock_getres) { ts->tv_sec = 0; ts->tv_nsec = 1; return 0; }
    u64 t = now();
    if (a == CLOCK_REALTIME || a == CLOCK_REALTIME_COARSE) t += since_1970();
    ts->tv_sec = (time_t)(t / 1000000000); ts->tv_nsec = (long)(t % 1000000000);
    return 0;
  }
  case SYS_gettimeofday: { struct timeval *tv = (struct timeval *)a; u64 t = now() + since_1970(); if (tv) { tv->tv_sec = (time_t)(t / 1000000000); tv->tv_usec = (long)(t % 1000000000 / 1000); } return 0; }
  case SYS_time: { long t = (long)((now() + since_1970()) / 1000000000); if (a) *(long *)a = t; return t; }
  case SYS_nanosleep: return nap(CLOCK_MONOTONIC, 0, (const struct timespec *)a);
  case SYS_clock_nanosleep: return nap((int)a, (int)b, (const struct timespec *)c);
  case SYS_getrandom: random_bytes((u8 *)a, b); return (long)b;
  case SYS_sched_getaffinity: { u64 n = b < 128 ? b : 128; memset((void *)c, 0, n); for (int i = 0; i < ncpus && (u64)i < 8 * n; i++) ((u8 *)c)[i / 8] |= (u8)(1 << i % 8); return (long)n; }
  case SYS_getrlimit: b = a; d = b ? (u64)f->rsi : 0; a = 0; /* fall through */
  case SYS_prlimit64: {
    struct rlimit *r = (struct rlimit *)d;
    if (r) r->rlim_cur = r->rlim_max = b == RLIMIT_NOFILE ? MAX_FDS : RLIM_INFINITY;
    return 0;
  }
  case SYS_getrusage: { memset((void *)b, 0, sizeof(struct rusage)); struct rusage *r = (struct rusage *)b; r->ru_maxrss = (long)((pages_all - pages_free) * 4); u64 t = now(); r->ru_utime.tv_sec = (time_t)(t / 1000000000); r->ru_utime.tv_usec = (long)(t % 1000000000 / 1000); return 0; }
  case SYS_sysinfo: { struct sysinfo *i = (struct sysinfo *)a; memset(i, 0, sizeof *i); i->uptime = (long)(now() / 1000000000); i->totalram = pages_all * PAGE; i->freeram = pages_free * PAGE; i->mem_unit = 1; i->procs = 1; return 0; }
  case SYS_uname: { struct utsname *u = (struct utsname *)a; memset(u, 0, sizeof *u); memcpy(u->sysname, "Linux", 6); memcpy(u->nodename, "limen", 6); memcpy(u->release, "6.0.0-limen", 12); memcpy(u->machine, "x86_64", 7); return 0; }
  case SYS_eventfd2: case SYS_epoll_create1: {
    File *x = file_new(f->nr == SYS_eventfd2 ? F_EVENT : F_EPOLL, sizeof(File));
    if (x->kind == F_EVENT) x->count = (u32)a;
    int fd = fd_new(x, x->kind == F_EVENT ? (int)b : 0);
    if (fd < 0) give(x);
    return fd;
  }
  case SYS_pipe: case SYS_pipe2: {
    File *x = file_new(F_PIPE, sizeof(Pipe));
    int flags = f->nr == SYS_pipe ? 0 : (int)b, *to = (int *)a;
    if ((to[0] = fd_new(x, flags)) < 0) { give(x); return -EMFILE; }
    if ((to[1] = fd_new(x, flags)) < 0) { fd_close(to[0]); return -EMFILE; }
    return 0;
  }
  case SYS_epoll_ctl: return epoll_change((int)a, (int)b, (int)c, (const struct epoll_event *)d);
  case SYS_epoll_wait: case SYS_epoll_pwait: return epoll_take((int)a, (struct epoll_event *)b, (int)c, until_ms((int)d));
  case SYS_epoll_pwait2: { const struct timespec *ts = (const struct timespec *)d; return epoll_take((int)a, (struct epoll_event *)b, (int)c, ts ? later(now(), time_of(ts)) : ~0ul); }
  case SYS_poll: return do_poll((struct pollfd *)a, b, until_ms((int)c));
  case SYS_ppoll: { const struct timespec *ts = (const struct timespec *)c; return do_poll((struct pollfd *)a, b, ts ? later(now(), time_of(ts)) : ~0ul); }
  case SYS_socket: return do_socket((int)a, (int)b, (int)c);
  case NET_WAIT:
    net = cur;
    if (telling || nic_rang) { nic_rang = 0; return 0; }
    wait_until(a);
    nic_rang = 0;
    return 0;
  }
  if ((f->nr >= SYS_connect && f->nr <= SYS_getsockopt && f->nr != SYS_socketpair) || f->nr == SYS_accept4) {
    Sock *s = sock_of((int)a);
    if (!s) return file_at((int)a) ? -ENOTSOCK : -EBADF;
    switch (f->nr) {
    case SYS_connect: return do_connect((int)a, s, (const void *)b, (u32)c);
    case SYS_accept: return do_accept((int)a, s, (void *)b, (u32 *)c, 0);
    case SYS_accept4: return do_accept((int)a, s, (void *)b, (u32 *)c, (int)d);
    case SYS_bind: return do_bind(s, (const void *)b, (u32)c);
    case SYS_listen:
      if (s->f.kind != F_TCP) return -EOPNOTSUPP;
      if (s->state != S_NEW && s->state != S_LISTENS) return -EINVAL;
      if (!s->port) s->port = port_free(F_TCP);
      s->state = S_LISTENS; s->most = (int)b < 16 ? 16 : (int)b;
      return 0;
    case SYS_shutdown:
      if (s->state != S_UP) return -ENOTCONN;
      if (b != SHUT_WR) { s->in_over = 1; changed(&s->f, EPOLLIN | EPOLLRDHUP); }
      if (b != SHUT_RD && !s->out_over) { s->out_over = 1; tell(s, T_SEND); changed(&s->f, EPOLLOUT); }
      return 0;
    case SYS_sendto:
      if (s->f.kind == F_UDP) { struct iovec v = { (void *)b, c }; return udp_write(s, &v, 1, (const void *)e, (u32)g); }
      return tcp_write((int)a, s, (const u8 *)b, c, (int)d);
    case SYS_recvfrom:
      if (s->f.kind == F_UDP) { struct iovec v = { (void *)b, c }; return udp_read((int)a, s, &v, 1, (int)d, (void *)e, (u32 *)g, NULL); }
      return tcp_read((int)a, s, (u8 *)b, c, (int)d);
    case SYS_sendmsg: return do_message((int)a, s, (struct msghdr *)b, (int)c, 1);
    case SYS_recvmsg: return do_message((int)a, s, (struct msghdr *)b, (int)c, 0);
    case SYS_getsockname: addr_out((void *)b, (u32 *)c, s->addr ? s->addr : s->peer ? (s->peer >> 24 == 127 ? s->peer : own_addr) : 0, s->port); return 0;
    case SYS_getpeername: if (!s->peer_port || s->state == S_CONNECTS) return -ENOTCONN; addr_out((void *)b, (u32 *)c, s->peer, s->peer_port); return 0;
    case SYS_setsockopt: { u32 n = (u32)e; return do_option(s, (int)b, (int)c, (void *)d, &n, 1); }
    case SYS_getsockopt: return do_option(s, (int)b, (int)c, (void *)d, (u32 *)e, 0);
    }
  }
  return -ENOSYS;
}
__attribute__((used)) void vm_call(Frame *f) {
  lock();
  f->rax = (u64)call(f, f->rdi, f->rsi, f->rdx, f->r10, f->r8, f->r9);
  /* the network has waited for a while: what was sent now goes out */
  if (net_since && cur != net && now() - net_since > 20000) step_aside();
  unlock();
}

/* ---------- for src/std/vmnet.lmn ----------
   The functions the network's thread calls, as the program and not as this
   file: they take the lock. What a virtio device reads and writes is in
   one piece of memory (`dma`); addresses in it are counted from its start,
   and every access is checked to be inside. */

static struct { u64 at, size; int irq; } devices[8];
static int ndevices;
static u64 dma;
#define DMA_SIZE (268 * PAGE)
#define DMA_CHECK(at, n) if ((u64)(at) > DMA_SIZE || (u64)(n) > DMA_SIZE - (u64)(at)) die("the network driver reached outside its memory")
static int nic;
static void device_irq(void) {
  volatile u32 *why = (volatile u32 *)(devices[nic].at + 0x60);
  why[1] = *why;             /* heard */
  nic_rang = 1;
  if (net) runs(net);
}

i64 vm_device(i64 i) { return i >= ndevices || i < 0 ? -1 : 0; }
i64 vm_reg_get(i64 i, i64 at) {
  if (i < 0 || i >= ndevices || at < 0 || (u64)at + 4 > devices[i].size) die("the network driver reached outside its device");
  return *(volatile u32 *)(devices[i].at + (u64)at);
}
void vm_reg_put(i64 i, i64 at, i64 v) {
  if (i < 0 || i >= ndevices || at < 0 || (u64)at + 4 > devices[i].size) die("the network driver reached outside its device");
  __asm__ volatile("mfence" : : : "memory");
  *(volatile u32 *)(devices[i].at + (u64)at) = (u32)v;
}
void vm_irq_on(i64 i) {
  if (i < 0 || i >= ndevices) return;
  nic = (int)i;
  ioapic_w(0x10 + 2 * (u32)devices[i].irq + 1, 0);
  ioapic_w(0x10 + 2 * (u32)devices[i].irq, V_DEVICE);
}
i64 vm_dma(void) {
  u64 f = begin();
  if (!dma) dma = pages_take(DMA_SIZE / PAGE, PAGE);
  end(f);
  return (i64)dma;
}
i64 vm_dma_get(i64 at, i64 width) {
  DMA_CHECK(at, width);
  u64 p = dma + (u64)at;
  return width == 1 ? *(volatile u8 *)p : width == 2 ? *(volatile u16 *)p : width == 4 ? *(volatile u32 *)p : (i64)*(volatile u64 *)p;
}
void vm_dma_put(i64 at, i64 width, i64 v) {
  DMA_CHECK(at, width);
  u64 p = dma + (u64)at;
  if (width == 1) *(volatile u8 *)p = (u8)v; else if (width == 2) *(volatile u16 *)p = (u16)v; else if (width == 4) *(volatile u32 *)p = (u32)v; else *(volatile u64 *)p = (u64)v;
}
/* The Internet checksum's sum of n bytes, on top of `sum`, in 16 bits. */
i64 vm_dma_sum(i64 at, i64 n, i64 sum) {
  DMA_CHECK(at, n);
  const u8 *p = (const u8 *)(dma + (u64)at);
  u64 s = 0, c = 0;
  for (; n >= 8; n -= 8, p += 8) { u64 v; __builtin_memcpy(&v, p, 8); s += v; c += s < v; }
  u64 last = 0;
  for (int i = 0; i < n; i++) last |= (u64)p[i] << 8 * i;
  s += last; c += s < last;
  s += c; if (s < c) s++;
  s = (s >> 32) + (s & 0xffffffff);
  s = (s >> 16) + (s & 0xffff); s = (s >> 16) + (s & 0xffff); s = (s >> 16) + (s & 0xffff);
  s = (s >> 8 | s << 8) & 0xffff;
  s += (u64)sum;
  s = (s >> 16) + (s & 0xffff); s = (s >> 16) + (s & 0xffff);
  return (i64)s;
}
void vm_net_wait(i64 until) {
  long r;
  __asm__ volatile("syscall" : "=a"(r) : "a"((long)NET_WAIT), "D"(until) : "rcx", "r11", "memory");
}
i64 vm_now(void) { return (i64)now(); }
i64 vm_net_look(i64 at, i64 seen) {
  if (ncpus < 2) return 0;
  DMA_CHECK(at, 2);
  for (u64 t = rdtsc() + khz / 1000 * NET_LOOKS; rdtsc() < t; pause_()) {
    if (*(volatile u16 *)(dma + (u64)at) != (u16)seen || *(Sock *volatile *)&telling) return 1;
    if (*(Thread *volatile *)&line) return 0;       /* a thread needs the processor */
  }
  return 0;
}
i64 vm_random(void) { u64 v; random_bytes((u8 *)&v, 8); return (i64)(v >> 1); }

/* The next socket the program did something with: its number, and in the low
   8 bits what (T_). -1: none. */
i64 vm_net_event(void) {
  u64 f = begin();
  Sock *s = telling;
  i64 r = -1;
  if (s) {
    telling = s->tell;
    int what = s->tells;
    s->tells = 0;
    r = (i64)s->id << 8 | what;
    if (!s->known && !(s->f.kind == F_UDP && s->ngoing)) { sock_free(s); r = 0; }
  }
  end(f);
  return r;
}
static i64 sock_says(i64 id, i64 what) {
  Sock *s = sock_at(id);
  if (!s) return -1;
  switch (what) {
  case 0: return s->addr;
  case 1: return s->port;
  case 2: return s->peer;
  case 3: return s->peer_port;
  case 4: return RING - s->in_n;
  case 5: return s->out_n;
  case 6: return s->out_over || !s->owned;
  case 7: return s->owned;
  }
  return -1;
}
i64 vm_sock(i64 id, i64 what) { u64 f = begin(); i64 r = sock_says(id, what); end(f); return r; }
/* A connection begins, to a port the program listens on: its number, -1 when
   nobody listens there, or -2 when too many wait already. */
i64 vm_born(i64 addr, i64 port, i64 peer, i64 peer_port) {
  u64 f = begin();
  i64 r = -1;
  for (int i = 0; i < nsocks; i++) {
    Sock *l = socks[i];
    if (!l || l->f.kind != F_TCP || l->state != S_LISTENS || !l->owned || l->port != port || (l->addr && l->addr != (u32)addr)) continue;
    if (l->nline >= l->most) { r = -2; break; }
    Sock *s = sock_new(F_TCP);
    s->state = S_CONNECTS; s->known = 1; s->owned = 1;
    s->addr = (u32)addr; s->port = (u16)port; s->peer = (u32)peer; s->peer_port = (u16)peer_port;
    s->listener = l;
    l->nline++;
    r = s->id;
    break;
  }
  end(f);
  return r;
}
void vm_up(i64 id) {
  u64 f = begin();
  Sock *s = sock_at(id);
  if (s) {
    s->state = S_UP;
    rings_need(s);
    Sock *l = s->listener;
    if (l) {
      s->line = NULL;
      if (l->line) l->line_end->line = s; else l->line = s;
      l->line_end = s;
      changed(&l->f, EPOLLIN | EPOLLRDNORM);
    } else changed(&s->f, EPOLLOUT | EPOLLWRNORM);
  }
  end(f);
}
/* n bytes that came, `ahead` past those that are in order; and n of them in order now */
void vm_in(i64 id, i64 ahead, i64 at, i64 n) {
  DMA_CHECK(at, n);
  u64 f = begin();
  Sock *s = sock_at(id);
  if (s && s->in && ahead >= 0 && (u64)s->in_n + (u64)ahead + (u64)n <= RING) {
    ring_put(s->in, s->in_at + s->in_n + (u32)ahead, (const u8 *)(dma + (u64)at), (u32)n);
    s->ahead = 1;                  /* (also until vm_in_add: another processor may read what is there before) */
  }
  end(f);
}
void vm_in_add(i64 id, i64 n, i64 more_ahead) {
  u64 f = begin();
  Sock *s = sock_at(id);
  if (s && s->in_n + (u64)n <= RING) {
    s->in_n += (u32)n;
    s->ahead = more_ahead != 0;
    changed(&s->f, EPOLLIN | EPOLLRDNORM);
  }
  end(f);
}
void vm_in_over(i64 id) {
  u64 f = begin();
  Sock *s = sock_at(id);
  if (s) { s->in_over = 1; changed(&s->f, EPOLLIN | EPOLLRDNORM | EPOLLRDHUP); }
  end(f);
}
/* n bytes of what the program sent, `from` past the first that is not acknowledged */
void vm_out(i64 id, i64 from, i64 at, i64 n) {
  DMA_CHECK(at, n);
  u64 f = begin();
  Sock *s = sock_at(id);
  if (s && s->out && from >= 0 && (u64)from + (u64)n <= s->out_n) ring_get(s->out, s->out_at + (u32)from, (u8 *)(dma + (u64)at), (u32)n);
  end(f);
}
void vm_out_done(i64 id, i64 n) {
  u64 f = begin();
  Sock *s = sock_at(id);
  if (s && n <= s->out_n) {
    s->out_n -= (u32)n;
    s->out_at = s->out_n ? s->out_at + (u32)n : 0;
    if (s->full && s->out_n <= RING / 3 * 2) { s->full = 0; changed(&s->f, EPOLLOUT | EPOLLWRNORM); }
  }
  end(f);
}
/* The connection is over for the network, with an error or 0. */
void vm_gone(i64 id, i64 error) {
  u64 f = begin();
  Sock *s = sock_at(id);
  if (s) {
    Sock *l = s->listener;
    s->known = 0;
    if (l) {                       /* nobody has accepted it */
      l->nline--;
      Sock *prev = NULL, *x = l->line;
      while (x && x != s) { prev = x; x = x->line; }
      if (x) { if (prev) prev->line = s->line; else l->line = s->line; if (l->line_end == s) l->line_end = prev; }
      s->listener = NULL; s->owned = 0;
    }
    s->state = S_OVER; s->in_over = s->out_over = 1;
    s->error = (int)error;
    changed(&s->f, EPOLLIN | EPOLLRDNORM | EPOLLOUT | EPOLLWRNORM | EPOLLRDHUP | EPOLLHUP | EPOLLERR);
    if (!s->tells) sock_free(s);
  }
  end(f);
}
/* A datagram of a socket that speaks to one peer came to a port nobody listens on. */
void vm_gram_refused(i64 port, i64 peer, i64 peer_port) {
  u64 f = begin();
  for (int i = 0; i < nsocks; i++) {
    Sock *s = socks[i];
    if (!s || s->f.kind != F_UDP || !s->owned || s->port != port || s->peer_port != peer_port || !peer_port || s->peer != (u32)peer) continue;
    s->error = ECONNREFUSED;
    changed(&s->f, EPOLLIN | EPOLLOUT | EPOLLERR);
  }
  end(f);
}
/* Datagrams: one that came, and the next of a socket's that goes out (what:
   0 its address, 1 its port, 2 its length; -1 for none), put at `at`. */
i64 vm_gram_in(i64 addr, i64 port, i64 peer, i64 peer_port, i64 at, i64 n) {
  DMA_CHECK(at, n);
  u64 f = begin();
  i64 r = 0;
  for (int i = 0; i < nsocks; i++) {
    Sock *s = socks[i];
    if (!s || s->f.kind != F_UDP || !s->owned || s->port != port || (s->addr && s->addr != (u32)addr)) continue;
    if (s->peer_port && (s->peer_port != peer_port || s->peer != (u32)peer)) continue;
    r = 1;
    if (s->ngrams >= 256) break;
    Datagram *d = (Datagram *)take(sizeof(Datagram) + (u64)n);
    d->addr = (u32)peer; d->port = (u16)peer_port; d->n = (u32)n;
    memcpy(d->data, (void *)(dma + (u64)at), (u64)n);
    if (s->grams) s->grams_end->next = d; else s->grams = d;
    s->grams_end = d; s->ngrams++;
    changed(&s->f, EPOLLIN | EPOLLRDNORM);
    break;
  }
  end(f);
  return r;
}
i64 vm_gram(i64 id, i64 what) {
  u64 f = begin();
  Sock *s = sock_at(id);
  i64 r = -1;
  if (s && s->going) r = what == 0 ? s->going->addr : what == 1 ? s->going->port : s->going->n;
  end(f);
  return r;
}
void vm_gram_out(i64 id, i64 at) {
  u64 f = begin();
  Sock *s = sock_at(id);
  Datagram *d = s ? s->going : NULL;
  if (d) {
    if (at >= 0) { DMA_CHECK(at, d->n); memcpy((void *)(dma + (u64)at), d->data, d->n); }
    s->going = d->next; s->ngoing--;
    give(d);
    if (!s->owned && !s->going && !s->tells) sock_free(s);
  }
  end(f);
}
/* The network is up: the machine's address, and who to ask for names. */
static int put_number(char *to, u32 v) { char t[10]; int n = 0, k = 0; do t[n++] = (char)('0' + v % 10); while (v /= 10); while (n) to[k++] = t[--n]; return k; }
static int put_addr(char *to, u32 a) { int k = 0; for (int i = 24; i >= 0; i -= 8) { k += put_number(to + k, a >> i & 255); if (i) to[k++] = '.'; } return k; }
void vm_net_up(i64 addr, i64 dns, i64 dns2) {
  u64 f = begin();
  own_addr = (u32)addr; net_up = 1;
  if (!addr) { end(f); return; }
  int k = 0;
  i64 all[2] = { dns, dns2 };
  for (int i = 0; i < 2; i++) if (all[i]) { memcpy(resolv + k, "nameserver ", 11); k += 11 + put_addr(resolv + k + 11, (u32)all[i]); resolv[k++] = '\n'; }
  resolv[k] = 0;
  end(f);
}
/* The program waits at its start for the network's address, for a while. */
void vm_net_ready(void) {
  u64 until = vm_now() + 5000000000;
  while (!net_up && (u64)vm_now() < until) { struct timespec t = { 0, 1000000 }; nanosleep(&t, NULL); }
}
/* The i-th letter of what the kernel command line says after `ip=`, or -1. */
i64 vm_ip_option(i64 i) {
  static const char *at;
  if (!at) {
    at = "";
    for (const char *p = cmdline; *p && !after(p, "-- ");) {
      const char *v = after(p, "ip=");
      if (v) { at = v; break; }
      while (*p && *p != ' ') p++;
      while (*p == ' ') p++;
    }
  }
  for (i64 k = 0; k <= i; k++) if (!at[k] || at[k] == ' ') return -1;
  return at[i];
}

/* ---------- from the start to the program ---------- */

static u64 number(const char **s) {
  u64 v = 0; const char *p = *s;
  if (p[0] == '0' && p[1] == 'x') { for (p += 2;; p++) { int c = *p | 32; if (c >= '0' && c <= '9') v = v * 16 + (u64)(c - '0'); else if (c >= 'a' && c <= 'f') v = v * 16 + (u64)(c - 'a' + 10); else break; } }
  else while (*p >= '0' && *p <= '9') v = v * 10 + (u64)(*p++ - '0');
  if (*p == 'K' || *p == 'k') { v <<= 10; p++; } else if (*p == 'M') { v <<= 20; p++; }
  *s = p;
  return v;
}
static void add_ram(u64 at, u64 size) {
  u64 end = at + size;
  if (at < 1ul << 20) at = 1ul << 20;
  at = ROUND(at, PAGE); end &= ~(PAGE - 1);
  if (at >= end) return;
  if (at < IMAGE_END && end > IMAGE_START) {
    if (at < IMAGE_START && nram < (int)LEN(ram)) ram[nram++] = (Range){ at, IMAGE_START };
    at = IMAGE_END;
    if (at >= end) return;
  }
  if (nram < (int)LEN(ram)) ram[nram++] = (Range){ at, end };
}
static void copy_line(u64 at) {
  const char *s = (const char *)at;
  size_t i = 0;
  if (at) for (; s[i] && i < sizeof cmdline - 1; i++) cmdline[i] = s[i] == '\t' || s[i] == '\n' ? ' ' : s[i];
  cmdline[i] = 0;
}

/* What the C library's start finds on its stack: the arguments, the
   environment, and what Linux says of the program and the machine. As Linux
   does with its first program, NAME=VALUE on the command line is the
   environment's when the name has no dot and is nobody's here, and what
   follows `--` are the arguments. */
static int hex(char c) { return c <= '9' ? c - '0' : (c | 32) - 'a' + 10; }
static u64 program_stack(void) {
  static char words[4096];
  static const char *args[128], *env[128];
  int na = 0, ne = 0, over = 0, escapes = 0;
  size_t k = 0;
  args[na++] = "limen";
  for (const char *p = cmdline; *p;) {
    while (*p == ' ') p++;
    if (!*p) break;
    char *w = words + k;
    int quoted = 0, eq = 0, dot = 0;
    for (; *p && (quoted || *p != ' '); p++) {
      if (*p == '"') { quoted = !quoted; continue; }
      if (escapes && *p == '%' && p[1] && p[2]) { words[k++] = (char)(hex(p[1]) << 4 | hex(p[2])); p += 2; continue; }
      if (*p == '=' && !eq) eq = 1;
      if (*p == '.' && !eq) dot = 1;
      words[k++] = *p;
    }
    words[k++] = 0;
    if (after(w, "virtio_mmio.device=")) continue;     /* QEMU says it last, past the `--` */
    if (same(w, "limen.escapes")) escapes = 1;       /* `limen run` writes %20 for a space, and so on, from here on */
    else if (over) { if (na < 127) args[na++] = w; }
    else if (same(w, "--")) over = 1;
    else if (eq && !dot && !after(w, "ip=") && !after(w, "console=") && !after(w, "reboot=") && !after(w, "panic=") && !after(w, "pci=") && !after(w, "root=") && ne < 127) env[ne++] = w;
  }
  u64 size = 8ul << 20;
  long at = map(USER_END - size - PAGE, size, PROT_READ | PROT_WRITE, 0);
  u64 *top = (u64 *)((u64)at + size);
  top -= 2;
  random_bytes((u8 *)top, 16);
  u64 seed = (u64)top;
  u32 r[4];
  cpuid(1, 0, r);
  u64 aux[] = { AT_PHDR, (u64)&__ehdr_start + __ehdr_start.e_phoff, AT_PHENT, sizeof(Elf64_Phdr), AT_PHNUM, __ehdr_start.e_phnum, AT_PAGESZ, PAGE, AT_ENTRY, __ehdr_start.e_entry,
                AT_UID, 0, AT_EUID, 0, AT_GID, 0, AT_EGID, 0, AT_SECURE, 0, AT_RANDOM, seed, AT_HWCAP, r[3], AT_CLKTCK, 100, AT_NULL, 0 };
  u64 n = 1 + (u64)na + 1 + (u64)ne + 1 + LEN(aux);
  top -= n + (n & 1);
  u64 *t = top;
  *t++ = (u64)na;
  for (int i = 0; i < na; i++) *t++ = (u64)args[i];
  *t++ = 0;
  for (int i = 0; i < ne; i++) *t++ = (u64)env[i];
  *t++ = 0;
  memcpy(t, aux, sizeof aux);
  return (u64)top;
}

/* How many processors there are, and their numbers. Firecracker says it in the
   table Intel once described for this, others in ACPI's, and QEMU when asked. */
static u32 apic_ids[MAX_CPUS]; static int napic;
static void apic_add(u32 id) { if (napic < MAX_CPUS) apic_ids[napic++] = id; }
static void find_cpus(u64 rsdp) {
  static const u64 places[][2] = { { 0x9fc00, 0xa0000 }, { 0xf0000, 0x100000 } };
  for (int i = 0; i < 2 && !napic; i++) for (u64 p = places[i][0]; p < places[i][1] && !napic; p += 16) {
    if (*(const u32 *)p != 0x5f504d5f || *(const u32 *)(p + 4) >= 0x100000) continue;       /* "_MP_" */
    const u8 *t = (const u8 *)(u64)*(const u32 *)(p + 4);
    if (*(const u32 *)t != 0x504d4350) continue;                                           /* "PCMP" */
    const u8 *e = t + 44;
    for (int n = *(const u16 *)(t + 34); n > 0 && *e == 0; n--, e += 20) if (e[3] & 1) apic_add(e[1]);
  }
  if (!napic && rsdp && *(const u64 *)rsdp == 0x2052545020445352) {                         /* "RSD PTR " */
    int wide = ((const u8 *)rsdp)[15] >= 2;
    u64 root = 0;
    memcpy(&root, (const u8 *)rsdp + (wide ? 24 : 16), wide ? 8 : 4);
    for (u64 p = 36; root < 4ul << 30 && p < *(const u32 *)(root + 4); p += wide ? 8 : 4) {
      u64 t = 0;
      memcpy(&t, (const u8 *)root + p, wide ? 8 : 4);
      if (t >= 4ul << 30 || *(const u32 *)t != 0x43495041) continue;                         /* "APIC" */
      const u8 *e = (const u8 *)t + 44, *last = (const u8 *)t + *(const u32 *)(t + 4);
      for (; e + 2 <= last && e[1]; e += e[1]) {
        if (e[0] == 0 && e[4] & 1) apic_add(e[3]);
        if (e[0] == 9 && e[8] & 1) apic_add(*(const u32 *)(e + 4));
      }
    }
  }
  if (!napic) {
    static const char is[] = "QEMU";
    int k = 0;
    outw(0x510, 0);
    while (k < 4 && inb(0x511) == (u8)is[k]) k++;
    if (k == 4) { outw(0x510, 5); int n = inb(0x511); n |= inb(0x511) << 8; for (int i = 0; i < n; i++) apic_add((u32)i); }
  }
}
#define AP_START 0x8000ul
__attribute__((used)) u64 vm_others_map, *vm_others_stacks;
__attribute__((used)) volatile u32 vm_others_came = 1, vm_others_most = 1;
static volatile int others_up;
static void cpu_new(Cpu *c) {
  Thread *t = thread_new();
  t->idles = 1;
  c->idler = c->now_on = t;
  *thread_frame(t) = (Frame){ .rip = (u64)idles, .cs = 8, .flags = 0x202, .rsp = (u64)(c->idle_stack + sizeof c->idle_stack) - 8, .ss = 16 };
  thread_ready(t);
  c->kernel_sp = c->tss.ist[0] = t->top;
}
/* where each of the others comes, on the stack it idles with */
__attribute__((used)) NORETURN void vm_other(int i) {
  Cpu *c = cpus[i];
  cpu_init(c);
  __atomic_add_fetch(&others_up, 1, __ATOMIC_SEQ_CST);
  __asm__ volatile("sti");
  idles();
}
static void start_others(u64 rsdp) {
  find_cpus(rsdp);
  if (napic < 2 || (u64)top_table >= 4ul << 30) return;
  static u64 stacks[MAX_CPUS];
  int n = 1;
  for (int i = 0; i < napic; i++) if (apic_ids[i] != first_cpu.apic) {
    Cpu *c = (Cpu *)pages_take(ROUND(sizeof(Cpu), PAGE) / PAGE, PAGE);
    cpu_new(c);
    cpus[n] = c;
    c->apic = apic_ids[i];                       /* (which of them comes first is not known: each says its own) */
    stacks[n++] = (u64)(c->idle_stack + sizeof c->idle_stack);
  }
  memcpy((void *)AP_START, vm_others, (size_t)(vm_others_end - vm_others));
  vm_others_map = (u64)top_table; vm_others_stacks = stacks;
  vm_others_most = (u32)n;
  u64 t0 = now();
  static Cpu to;
  for (int go = 0; go < 3; go++) {               /* start again, and where: said twice, as Intel has it */
    for (int i = 0; i < napic; i++) if (apic_ids[i] != first_cpu.apic) { to.apic = apic_ids[i]; ring(&to, go ? 0x4600 | AP_START >> 12 : 0x4500); }
    u64 until = now() + (go ? 1000000 : 10000);
    while (now() < until && others_up < n - 1) pause_();
    if (others_up == n - 1) break;
  }
  while (others_up < n - 1 && now() - t0 < 200000000) pause_();
  /* the ones that did not come stay out */
  vm_others_most = vm_others_came < (u32)n ? vm_others_came : (u32)n;
  while (others_up < (int)vm_others_most - 1) pause_();
  ncpus = (int)vm_others_most;
}

extern char _start[];
__attribute__((used)) NORETURN void vm_main(u64 pvh, u64 info) {
  if (pvh) {
    const u32 *h = (const u32 *)info;
    if (h[0] != 0x336ec578) die("started in a way Limen does not know");
    copy_line(*(const u64 *)(info + 24));
    const u8 *m = (const u8 *)*(const u64 *)(info + 40);
    if (h[1] >= 1) for (u32 i = 0; i < h[12]; i++, m += 24) if (*(const u32 *)(m + 16) == 1) add_ram(*(const u64 *)m, *(const u64 *)(m + 8));
  } else {
    copy_line(*(const u32 *)(info + 0x228));
    const u8 *m = (const u8 *)(info + 0x2d0);
    for (int i = 0; i < *(const u8 *)(info + 0x1e8); i++, m += 20) if (*(const u32 *)(m + 16) == 1) add_ram(*(const u64 *)m, *(const u64 *)(m + 8));
  }
  if (!nram) die("the machine does not say what memory it has");
  u64 rsdp = pvh ? *(const u64 *)(info + 32) : *(const u64 *)(info + 0x70), top = 0;
  for (int i = 0; i < nram; i++) { pages_all += (ram[i].end - ram[i].at) / PAGE; if (ram[i].end > top) top = ram[i].end; }
  pages_free = pages_all;
  cpu_init(&first_cpu);
  first_cpu.held = the_lock = 1;     /* until the first thread's turn */
  map_all(top);
  zeros = page_zeros();
  for (const char *p = cmdline; *p;) {
    while (*p == ' ') p++;
    const char *v = after(p, "limen.exit=");
    if (v) exit_port = (int)number(&v);
    if (after(p, "limen.stderr=ttyS1")) stderr_port = 0x2f8;
    if (after(p, "limen.stdin=ttyS1")) stdin_counted = 1;
    v = after(p, "virtio_mmio.device=");
    if (v && ndevices < (int)LEN(devices)) {
      devices[ndevices].size = number(&v);
      if (*v == '@') { v++; devices[ndevices].at = number(&v); }
      if (*v == ':') { v++; devices[ndevices].irq = (int)number(&v); }
      /* only a device that is there: "virt", and a kind */
      volatile u32 *r = (volatile u32 *)devices[ndevices].at;
      if (devices[ndevices].size >= 0x200 && devices[ndevices].irq < 24 && r[0] == 0x74726976 && r[2]) { if (r[2] == 1) nets++; ndevices++; }
    }
    while (*p && *p != ' ') p++;
  }
  fd_new(&console, 0); fd_new(&console, 0); fd_new(&console_errors, 0);
  cpu_new(&first_cpu);
  start_others(rsdp);
  Thread *t = thread_new();
  *thread_frame(t) = (Frame){ .rip = (u64)_start, .cs = 8, .flags = 0x202, .rsp = program_stack(), .ss = 16 };
  thread_ready(t);
  static Thread boot;                /* what is given up here */
  static u8 room[4096] __attribute__((aligned(64)));
  boot.vectors = room;
  me()->now_on = &boot;
  t->waits = 1;
  runs(t);
  threads_made = t->id = 1;
  turn();
  __builtin_unreachable();
}
