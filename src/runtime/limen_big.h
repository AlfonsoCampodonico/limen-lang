/* The inner loops of multiplying and dividing numbers of any size, for the
   std bigint module (limen_big_mul and limen_big_div in ffi.runtime_fns). The
   module has the same written in Limen, and uses that wherever these say they
   cannot: a compiler without 128-bit integers, WebAssembly, and `limen eval`.
   Limbs are bigint's: digits of base 10^9, 4 bytes each, big-endian, the
   highest first. */

#define W_BIG_LIMBS 512
#if defined(__SIZEOF_INT128__) && !defined(LIMEN_WASM)
#define W_BIG 1
/* `acc` divided by 10^18: what is left goes to `rem`. The quotient has more
   than 64 bits. Division by a constant with a reciprocal computed ahead
   (Moeller and Granlund, "Improved division by invariant integers"). */
static inline unsigned __int128 w_big_digit(unsigned __int128 acc, uint64_t *rem) {
  const uint64_t ten18 = 1000000000000000000u, d = ten18 << 4, v = 0x2725dd1d243aba0eu;
  uint64_t top = (uint64_t)(acc >> 64), low = (uint64_t)acc;
  uint64_t q0 = top / ten18;
  top %= ten18;
  uint64_t u1 = top << 4 | low >> 60, u0 = low << 4;
  unsigned __int128 q = (unsigned __int128)v * u1 + (((unsigned __int128)(u1 + 1) << 64) | u0);
  uint64_t q1 = (uint64_t)(q >> 64), r = u0 - q1 * d;
  /* one too many about as often as not, so without a branch; one too few
     hardly ever */
  uint64_t over = 0 - (uint64_t)(r > (uint64_t)q);
  q1 += over; r += d & over;
  if (__builtin_expect(r >= d, 0)) { q1++; r -= d; }
  *rem = r >> 4;
  return (unsigned __int128)q0 << 64 | q1;
}
/* The `n` limbs of `b`, each taken from 999,999,999 when `neg`, as digits of base 10^18 with the lowest first. */
static int64_t w_big_load(uint64_t *to, const WStr *b, int64_t n, int neg) {
  const char *p = b->data + 4 * n;
  for (int64_t i = 0; i < (n + 1) / 2; i++) {
    uint32_t x[2] = {0, 0};
    for (int j = 0; j < 2 && 2 * i + j < n; j++) {
      p -= 4;
      memcpy(&x[j], p, 4);
      x[j] = __builtin_bswap32(x[j]);
      if (neg) x[j] = 999999999 - x[j];
    }
    to[i] = x[0] + (uint64_t)x[1] * 1000000000;
  }
  return (n + 1) / 2;
}
#endif

/* The limbs of the product of two numbers that are not 0, stored as bigint's
   BigInt stores them. Bit 0 of `signs` says that `a` is negative, bit 1 that
   `b` is. Empty Bytes when this cannot: also when both have more than
   W_BIG_LIMBS limbs. */
W_RT WStr *w_big_mul(WStr *a, WStr *b, int64_t signs) {
#ifdef W_BIG
  int64_t n = a->len / 4, k = b->len / 4;
  uint32_t flip = signs == 1 || signs == 2 ? 999999999 : 0;
  if (n == 1) {
    WStr *c = a; a = b; b = c;
    n = k; k = 1;
    signs = (signs & 1) << 1 | signs >> 1;
  }
  if (k == 1) {
    /* times a single limb: a limb at a time, with nothing to put together */
    uint32_t w, fa = signs & 1 ? 999999999 : 0;
    memcpy(&w, b->data, 4);
    w = __builtin_bswap32(w);
    uint64_t by = signs >> 1 ? 999999999 - w : w, carry = 0;
    WStr *s = Str_new(4 * (n + 1));
    for (int64_t i = n - 1; i >= 0; i--) {
      memcpy(&w, a->data + 4 * i, 4);
      w = __builtin_bswap32(w);
      uint64_t t = (fa ? fa - w : w) * by + carry;
      carry = t / 1000000000;
      w = (uint32_t)(t - carry * 1000000000);
      w = __builtin_bswap32(flip ? flip - w : w);
      memcpy(s->data + 4 * (i + 1), &w, 4);
    }
    if (carry == 0) {
      memmove(s->data, s->data + 4, (size_t)(4 * n));
      s->len = 4 * n;
      s->data[s->len] = 0;
      return s;
    }
    w = __builtin_bswap32(flip ? flip - (uint32_t)carry : (uint32_t)carry);
    memcpy(s->data, &w, 4);
    return s;
  }
  if (n > 0 && k > 0 && (n <= W_BIG_LIMBS || k <= W_BIG_LIMBS)) {
    /* a column adds up at most W_BIG_LIMBS / 2 products below 10^36, and
       that many with a carry are below 2^128 */
    uint64_t space[W_BIG_LIMBS];
    int64_t room = 2 * ((n + 1) / 2 + (k + 1) / 2);
    uint64_t *x = room <= W_BIG_LIMBS ? space : w_alloc((size_t)room * 8), *y = x + (n + 1) / 2, *r = y + (k + 1) / 2;
    int64_t nx = w_big_load(x, a, n, signs & 1), ny = w_big_load(y, b, k, signs >> 1 & 1);
    unsigned __int128 acc = 0;
    for (int64_t at = 0; at < nx + ny - 1; at++) {
      int64_t i = at < ny ? 0 : at - ny + 1, end = at < nx ? at : nx - 1;
      const uint64_t *u = x + i, *v = y + (at - i);
      int64_t c = end - i + 1;
      for (; c >= 4; c -= 4, u += 4, v -= 4)
        acc += (unsigned __int128)u[0] * v[0] + (unsigned __int128)u[1] * v[-1] + (unsigned __int128)u[2] * v[-2] + (unsigned __int128)u[3] * v[-3];
      for (; c > 0; c--) acc += (unsigned __int128)*u++ * *v--;
      acc = w_big_digit(acc, &r[at]);
    }
    r[nx + ny - 1] = (uint64_t)acc;
    /* the limbs of the product, without zeros at the top */
    int64_t len = 2 * (nx + ny);
    while ((len & 1 ? r[len / 2] % 1000000000 : r[len / 2 - 1] / 1000000000) == 0) len--;
    WStr *s = Str_new(4 * len);
    char *p = s->data + 4 * len;
    for (int64_t i = 0; i < len; i++) {
      uint32_t d = (uint32_t)(i & 1 ? r[i / 2] / 1000000000 : r[i / 2] % 1000000000);
      d = __builtin_bswap32(flip ? flip - d : d);
      p -= 4;
      memcpy(p, &d, 4);
    }
    if (x != space) w_free(x);
    return s;
  }
#else
  (void)a; (void)b; (void)signs;
#endif
  return Str_from("", 0);
}

#ifdef W_BIG
/* `n` digits of base 10^18, the lowest first, as limbs that end at `end`. */
static void w_big_store(char *end, const uint64_t *x, int64_t n) {
  for (int64_t i = 0; i < n; i++) {
    uint32_t d[2] = {__builtin_bswap32((uint32_t)(x[i] / 1000000000)), __builtin_bswap32((uint32_t)(x[i] % 1000000000))};
    memcpy(end - 8 * (i + 1), d, 8);
  }
}
#endif

/* `a` divided by `b`, neither negative, both without zeros at the top and `a`
   not below `b`: the quotient and then the remainder, in as many limbs as `b`
   has, or one more where that is odd; either may have zeros at the top. Empty
   Bytes when this cannot: also when `a` has more than twice W_BIG_LIMBS
   limbs. Long division, Knuth's Algorithm D in base 10^18. */
W_RT WStr *w_big_div(WStr *a, WStr *b) {
#ifdef W_BIG
  typedef unsigned __int128 big;
  const uint64_t base = 1000000000000000000u;
  if (b->len > 0 && a->len >= b->len && a->len <= 8 * W_BIG_LIMBS) {
    uint64_t u[W_BIG_LIMBS + 1], v[W_BIG_LIMBS], quot[W_BIG_LIMBS + 1];
    int64_t len = w_big_load(u, a, a->len / 4, 0), n = w_big_load(v, b, b->len / 4, 0), m = len - n;
    /* scale both, so that the divisor's top digit is at least half the base */
    uint64_t scale = base / (v[n - 1] + 1), carry = 0;
    for (int64_t i = 0; i < n; i++) carry = (uint64_t)w_big_digit((big)v[i] * scale + carry, &v[i]);
    for (int64_t i = 0; i < len; i++) carry = (uint64_t)w_big_digit((big)u[i] * scale + carry, &u[i]);
    u[len] = carry;
    uint64_t vt = v[n - 1], vs = n > 1 ? v[n - 2] : 0;
    for (int64_t j = m; j >= 0; j--) {
      uint64_t *x = u + j, below = n > 1 ? x[n - 2] : 0;
      big num = (big)x[n] * base + x[n - 1], q = num / vt, r = num - q * vt;
      while (q >= base || q * vs > r * base + below) {
        q--; r += vt;
        if (r >= base) break;
      }
      if (q != 0) {
        /* take q times the divisor away; what goes from digit to digit is
           kept in two parts, since only the small one waits for the digit
           before */
        uint64_t high = 0, by = (uint64_t)q;
        int64_t less = 0;
        for (int64_t i = 0; i < n; i++) {
          uint64_t low, h = (uint64_t)w_big_digit((big)by * v[i], &low);
          int64_t t = (int64_t)(x[i] - low - high) - less;
          less = t < 0;
          t += t < 0 ? (int64_t)base : 0;
          less += t < 0;
          t += t < 0 ? (int64_t)base : 0;
          x[i] = (uint64_t)t;
          high = h;
        }
        int64_t top = (int64_t)(x[n] - high) - less;
        if (top < 0) {
          /* one too many: put the divisor back once */
          q--;
          uint64_t c = 0;
          for (int64_t i = 0; i < n; i++) {
            uint64_t t = x[i] + v[i] + c;
            c = t >= base;
            x[i] = c ? t - base : t;
          }
          top += (int64_t)c;
        }
        x[n] = (uint64_t)top;
      }
      quot[j] = (uint64_t)q;
    }
    big left = 0;
    for (int64_t i = n - 1; i >= 0; i--) {
      big t = left * base + u[i];
      u[i] = (uint64_t)(t / scale);
      left = t % scale;
    }
    WStr *s = Str_new(8 * (len + 1));
    w_big_store(s->data + 8 * (m + 1), quot, m + 1);
    w_big_store(s->data + s->len, u, n);
    return s;
  }
#else
  (void)a; (void)b;
#endif
  return Str_from("", 0);
}
