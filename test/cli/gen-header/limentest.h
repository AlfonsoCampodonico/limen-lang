/* Some of test/ffi_test.c's functions, declared as a library's header
   would: a guard, macros, a second header, attributes, typedefs. */
#ifndef LIMENTEST_H
#define LIMENTEST_H

#include <stddef.h>
#include <stdint.h>
#include "limentest_types.h"

#ifdef __cplusplus
extern "C" {
#endif

#if defined(__GNUC__) && __GNUC__ >= 4
#  define VT_API __attribute__ ((visibility("default")))
#else
#  define VT_API
#endif
#define VT_ARGS(list) list

/* constants */
#define VT_VERSION "2.1" "-test"
#define VT_MAJOR 2
#define VT_FLAG_A (1 << 0)
#define VT_FLAG_B (VT_FLAG_A << 3)
#define VT_ALL (VT_FLAG_A | VT_FLAG_B)
#define VT_MASK 0xFFFFFFFFu
#define VT_BIG 0x7fffffffffffffffLL
#define VT_HALF 0.5
#define VT_LETTER 'v'
#define VT_ANY ((void *)-1)
#define VT_DOUBLE(x) ((x) * 2)
#define VT_FOUR VT_DOUBLE(2)
#define VT_NAME vt_neg8
#ifdef VT_EXTRA
#define VT_EXTRA_IS (VT_EXTRA + 1)
#endif
enum { VT_RED, VT_GREEN = 5, VT_BLUE };
typedef enum vt_level { VT_LOW = -1, VT_HIGH = VT_BLUE * 2 } vt_level;

/* integers of every width, and those changed in place */
VT_API int64_t vt_fixed_args VT_ARGS((int8_t a, uint8_t b, int16_t c, uint16_t d,
                                      int32_t e, uint32_t f, uint64_t g));
VT_API int8_t vt_neg8(int8_t);
extern uint16_t vt_dec16(register const uint16_t x);
void vt_fixed_out(int8_t *a, uint16_t *b, int32_t *c);
void vt_fixed_bump(int16_t *x, uint8_t *y);

/* structs by value, and by pointer */
int64_t vt_tight(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, T3 t);
double vt_spill(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, NX n, double z);
void vt_big_bump(Big *b, int32_t *d);

/* callbacks: a pointer, a typedef of one, one the library keeps */
typedef double (*vt_step)(double, int64_t);
double vt_apply(vt_step f, double x, int64_t n);
int64_t vt_each(int64_t (*f)(const char *, int64_t), int64_t n);
void vt_times(void (*f)(int64_t), int64_t n);

/* text, and a call that waits */
int64_t vt_slow_len(const char *s, int64_t ms);
const char *vt_slow_name(int64_t ms) VT_API;
int64_t vt_slow_out(int64_t ms, int64_t *out);

/* what a foreign block has no words for */
extern int vt_counter;
long double vt_wide(long double x);
int vt_print(const char *format, va_list ap);
struct vt_nested { struct { int a; } in; };
struct vt_nested vt_get_nested(void);
static inline int vt_twice(int x) { return x * 2; }

#ifdef __cplusplus
}
#endif
#endif
