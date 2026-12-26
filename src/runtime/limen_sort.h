/* Sorting, for limen_rt.c. What a list's items start with, as 64 bits that
   go in the same order (their lead), is sorted instead of the items: by
   radix, a byte of it at a time, or by merging where there are few. Items
   whose leads are the same are then told apart by the rest of what they are.
   A text's leads are its bytes, eight at a time.

   Everything here is stable. The items stay where they are: a sort moves
   their numbers, so a task cancelled at one of the checkpoints on the way
   leaves the list as it was, and its caller's buffers are freed. */

#define W_SORT_FEW 24       /* up to here, put each where it goes among those before it */
#ifdef LIMEN_BOARD
#define W_SORT_RADIX INT64_MAX   /* a stack too small to count on */
#else
#define W_SORT_RADIX 400    /* from here, by radix */
#endif

/* n of T, whose order is that of KEY(x), sorted in a, with b as room */
#define W_SORT_FUNCS(NAME, T, KEY)                                                             \
  static void NAME##_few(T *a, int64_t n) {                                                    \
    for (int64_t i = 1; i < n; i++) {                                                          \
      T x = a[i];                                                                              \
      int64_t j = i;                                                                           \
      for (; j > 0 && KEY(x) < KEY(a[j - 1]); j--) a[j] = a[j - 1];                            \
      a[j] = x;                                                                                \
    }                                                                                          \
  }                                                                                            \
  static void NAME##_merge(T *a, T *b, int64_t n) {                                            \
    for (int64_t lo = 0; lo < n; lo += 16) NAME##_few(a + lo, n - lo < 16 ? n - lo : 16);      \
    T *from = a, *to = b;                                                                      \
    for (int64_t w = 16; w < n; w *= 2) {                                                      \
      W_CHECK_FAR(n);                                                                          \
      for (int64_t lo = 0; lo < n; lo += 2 * w) {                                              \
        int64_t mid = lo + w < n ? lo + w : n, hi = lo + 2 * w < n ? lo + 2 * w : n;           \
        int64_t i = lo, j = mid, k = lo;                                                       \
        if (mid < hi && KEY(from[mid]) < KEY(from[mid - 1]))                                   \
          while (i < mid && j < hi) {                                                          \
            bool second = KEY(from[j]) < KEY(from[i]);                                         \
            to[k++] = from[second ? j : i];                                                    \
            j += second; i += !second;                                                         \
          }                                                                                    \
        memcpy(to + k, from + i, (size_t)(mid - i) * sizeof(T)); k += mid - i;                 \
        memcpy(to + k, from + j, (size_t)(hi - j) * sizeof(T));                                \
      }                                                                                        \
      T *t = from; from = to; to = t;                                                          \
    }                                                                                          \
    if (from != a) memcpy(a, from, (size_t)n * sizeof(T));                                     \
  }                                                                                            \
  W_NOINLINE static void NAME(T *a, T *b, int64_t n) {                                         \
    if (n <= W_SORT_FEW) { NAME##_few(a, n); return; }                                         \
    uint64_t any = 0, first = KEY(a[0]), last = first, down = 0;                               \
    for (int64_t i = 1; i < n; i++) {                                                          \
      uint64_t k = KEY(a[i]);                                                                  \
      any |= k ^ first; down |= k < last; last = k;                                            \
    }                                                                                          \
    if (!down) return;                                                                         \
    if (n < W_SORT_RADIX) { NAME##_merge(a, b, n); return; }                                   \
    int64_t at[256];                                                                           \
    T *from = a, *to = b;                                                                      \
    for (int s = 0; s < 64; s += 8) {                                                          \
      if (!(any >> s & 255)) continue;                                                         \
      W_CHECK_FAR(n);                                                                          \
      memset(at, 0, sizeof at);                                                                \
      for (int64_t i = 0; i < n; i++) at[KEY(from[i]) >> s & 255]++;                           \
      for (int64_t i = 0, sum = 0; i < 256; i++) { int64_t c = at[i]; at[i] = sum; sum += c; } \
      for (int64_t i = 0; i < n; i++) to[at[KEY(from[i]) >> s & 255]++] = from[i];             \
      T *t = from; from = to; to = t;                                                          \
    }                                                                                          \
    if (from != a) memcpy(a, from, (size_t)n * sizeof(T));                                     \
  }
#define W_INT_KEY(x) ((uint64_t)(x) ^ (uint64_t)1 << 63)
#define W_ITEM_KEY(x) ((x).k)
W_SORT_FUNCS(w_sort_int64, int64_t, W_INT_KEY)
W_SORT_FUNCS(w_sort_leads, WSortItem, W_ITEM_KEY)
W_RT void w_sort_ints(int64_t *a, int64_t *b, int64_t n) { w_sort_int64(a, b, n); }

/* by what cmp says of the items' numbers: a merge sort */
static void w_sort_by(WSortItem *a, WSortItem *b, int64_t n, const void *data, WSortCmp cmp) {
  enum { FEW = 8 };
  for (int64_t lo = 0; lo < n; lo += FEW) {
    int64_t hi = n - lo < FEW ? n : lo + FEW;
    for (int64_t i = lo + 1; i < hi; i++) {
      WSortItem x = a[i];
      int64_t j = i;
      for (; j > lo && cmp(data, x.i, a[j - 1].i) < 0; j--) a[j] = a[j - 1];
      a[j] = x;
    }
  }
  WSortItem *from = a, *to = b;
  int64_t merges = 0;
  for (int64_t w = FEW; w < n; w *= 2) {
    W_CHECK_FAR(n);
    for (int64_t lo = 0; lo < n; lo += 2 * w) {
      if ((++merges & 4095) == 0) W_CHECK_FAR(4096);
      int64_t mid = lo + w < n ? lo + w : n, hi = lo + 2 * w < n ? lo + 2 * w : n;
      int64_t i = lo, j = mid, k = lo;
      if (mid < hi && cmp(data, from[mid].i, from[mid - 1].i) < 0)
        while (i < mid && j < hi) {
          if (cmp(data, from[j].i, from[i].i) < 0) to[k++] = from[j++];
          else to[k++] = from[i++];
        }
      memcpy(to + k, from + i, (size_t)(mid - i) * sizeof *to); k += mid - i;
      memcpy(to + k, from + j, (size_t)(hi - j) * sizeof *to);
    }
    WSortItem *t = from; from = to; to = t;
  }
  if (from != a) memcpy(a, from, (size_t)n * sizeof *a);
}

/* the eight bytes of s from d on, the first the highest, zeros after its end */
static inline uint64_t w_sort_lead(const WStr *s, int64_t d) {
  const unsigned char *p = (const unsigned char *)s->data + d;
  int64_t n = s->len - d;
  uint64_t x = 0;
  if (n >= 8) { memcpy(&x, p, 8); return __builtin_bswap64(x); }
  for (int64_t i = 0; i < n; i++) x |= (uint64_t)p[i] << (56 - 8 * i);
  return x;
}
static int64_t w_sort_common(const char *a, const char *b, int64_t n) {
  int64_t i = 0;
  for (; n - i >= 8; i += 8) {
    uint64_t x, y;
    memcpy(&x, a + i, 8); memcpy(&y, b + i, 8);
    if (x != y) break;
  }
  while (i < n && a[i] == b[i]) i++;
  return i;
}
/* Items whose texts are the same up to byte d. A text is at strs + size * i. */
static void w_sort_texts(WSortItem *a, WSortItem *b, int64_t n, int64_t d, int level, const void *data, WSortCmp cmp, const char *strs, int64_t size) {
  #define W_TEXT(x) (*(WStr *const *)(strs + size * (x).i))
  enum { LEVELS = 64 };   /* a stack has an end: texts that part ways a few at a time, very often */
  while (n > W_SORT_FEW && level < LEVELS) {
    W_CHECK_FAR(n);
    uint64_t any = 0;
    int64_t shortest = INT64_MAX;
    for (int64_t i = 0; i < n; i++) {
      WStr *s = W_TEXT(a[i]);
      a[i].k = w_sort_lead(s, d);
      any |= a[i].k ^ a[0].k;
      if (s->len < shortest) shortest = s->len;
    }
    if (!any && shortest >= d + 8) {
      /* all start the same: go on where the first of them differs */
      WStr *s = W_TEXT(a[0]);
      int64_t same = shortest;
      for (int64_t i = 1; i < n && same > d + 8; i++) same = d + w_sort_common(s->data + d, W_TEXT(a[i])->data + d, same - d);
      if (same > d + 8 || shortest > d + 8) { d = same; continue; }
    }
    /* or most of these eight bytes are the same: skip those */
    int same = any ? __builtin_clzll(any) / 8 : 0;
    if (same > 2 && shortest >= d + same) { d += same; continue; }
    w_sort_leads(a, b, n);
    /* the runs that start the same: the largest goes on in this loop */
    int64_t most = 0, most_n = 0;
    for (int64_t lo = 0, hi; lo < n; lo = hi) {
      for (hi = lo + 1; hi < n && a[hi].k == a[lo].k; hi++) {}
      int64_t m = hi - lo;
      if (m == 1) continue;
      if (m <= W_SORT_FEW) { w_sort_by(a + lo, b + lo, m, data, cmp); continue; }
      /* those that end within these eight bytes come first, shorter ones
         before longer ones (zeros may be bytes of theirs), and those of the
         same length are the same text */
      int64_t ends = 0;
      for (int64_t i = lo; i < hi; i++) {
        int64_t left = W_TEXT(a[i])->len - d;
        a[i].k = left > 8 ? 9 : (uint64_t)(left < 0 ? 0 : left);
        ends += left <= 8;
      }
      if (ends) {
        w_sort_leads(a + lo, b + lo, m);
        for (int64_t i = lo, j; i < lo + ends; i = j) {
          for (j = i + 1; j < lo + ends && a[j].k == a[i].k; j++) {}
          if (j - i > 1 && size != (int64_t)sizeof(WStr *)) w_sort_by(a + i, b + i, j - i, data, cmp);
        }
        lo += ends; m -= ends;
      }
      if (m < 2) continue;
      if (m > most_n) {
        if (most_n) w_sort_texts(a + most, b + most, most_n, d + 8, level + 1, data, cmp, strs, size);
        most = lo; most_n = m;
      } else w_sort_texts(a + lo, b + lo, m, d + 8, level + 1, data, cmp, strs, size);
    }
    if (!most_n) return;
    a += most; b += most; n = most_n; d += 8;
  }
  w_sort_by(a, b, n, data, cmp);
  #undef W_TEXT
}
W_RT void w_sort_items(WSortItem *a, WSortItem *b, int64_t n, const void *data, WSortCmp cmp, const void *strs, int64_t size) {
  w_sort_leads(a, b, n);
  if (!cmp) return;
  for (int64_t lo = 0, hi; lo < n; lo = hi) {
    for (hi = lo + 1; hi < n && a[hi].k == a[lo].k; hi++) {}
    if (hi - lo < 2) continue;
    if (strs) w_sort_texts(a + lo, b + lo, hi - lo, 0, 0, data, cmp, (const char *)strs, size);
    else w_sort_by(a + lo, b + lo, hi - lo, data, cmp);
  }
}
