#include <stdatomic.h>
#define __atomic_add_fetch(p, v, o) (__atomic_fetch_add((p), (v), (o)) + (v))
#define __atomic_sub_fetch(p, v, o) (__atomic_fetch_sub((p), (v), (o)) - (v))
#define __builtin_ia32_pause() ((void)0)
#define __builtin_sub_overflow(a, b, r) (*(r) = (a) - (b), (a) < (b))
typedef union { long long a; long double b; void *c; } max_align_t;
#define __atomic_exchange_n(p, v, o) ({ __typeof__(*(p)) __t = (v), __r; __atomic_exchange((p), &__t, &__r, (o)); __r; })
