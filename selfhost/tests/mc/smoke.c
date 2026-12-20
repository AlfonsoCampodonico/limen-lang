/* Links with the object selfhost/mcsmoke.lmn writes: calls its functions,
   and walks the stack from below one of them with the unwinder. */
#include <stdio.h>
#include <stdint.h>
#include <unwind.h>
int64_t mc_add(int64_t, int64_t);
int64_t mc_fib(int64_t);
void mc_hello(void);
int64_t mc_through(int64_t (*)(void));
extern const char *mc_msg_ptr;
static int frames;
static _Unwind_Reason_Code count(struct _Unwind_Context *c, void *p) { (void)c; (void)p; frames++; return _URC_NO_REASON; }
static int64_t deep(void) { _Unwind_Backtrace(count, NULL); return 41; }
int main(void) {
  printf("add %lld\n", (long long)mc_add(40, 2));
  printf("fib %lld\n", (long long)mc_fib(20));
  mc_hello();
  printf("ptr %s\n", mc_msg_ptr);
  int base;
  frames = 0; _Unwind_Backtrace(count, NULL); base = frames;
  printf("through %lld\n", (long long)mc_through(deep));
  /* deep's frame and mc_through's on top of main's */
  printf("unwinds %s\n", frames >= base + 2 ? "through native frames" : "STOPPED");
  return 0;
}
