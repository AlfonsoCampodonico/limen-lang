/* Checksums and digests with the processor's own instructions, for the std
   hash, compress and kafka modules (limen_hash_blocks, limen_crc32 and
   limen_crc32c in ffi.runtime_fns). Those modules have the same functions written in Limen,
   which they use wherever these say they cannot: another processor, one
   without the instructions, WebAssembly, and `limen eval`. So nothing here
   needs a slow path of its own, and the two are checked against each other
   (test/run/hash-lengths). */
#if defined(__x86_64__) && !defined(LIMEN_ONE)
#include <cpuid.h>
#include <smmintrin.h>
#include <tmmintrin.h>
#include <wmmintrin.h>
#define W_HASH_X86 1
#elif defined(__aarch64__) && !defined(LIMEN_ONE)
#include <arm_neon.h>
#if defined(__linux__)
#include <sys/auxv.h>
#endif
#define W_HASH_ARM 1
#endif

/* What the processor has: 1 the SHA-1 and SHA-256 instructions, 2 those a
   CRC-32 needs, 8 those for a CRC-32C, and 4 once it has been asked. */
#if defined(W_HASH_X86) || defined(W_HASH_ARM)
static int w_hash_cpu_ask(void) {
  int has = 4;
#if defined(W_HASH_X86)
  unsigned a, b, c, d;
  if (__get_cpuid(1, &a, &b, &c, &d)) {
    int sse41 = (c >> 19 & 1) && (c >> 9 & 1);
    if (sse41 && (c >> 1 & 1)) has |= 2;
    if (c >> 20 & 1) has |= 8;
    if (sse41 && __get_cpuid_count(7, 0, &a, &b, &c, &d) && (b >> 29 & 1)) has |= 1;
  }
#elif defined(__linux__)
  unsigned long cap = getauxval(AT_HWCAP);
  if ((cap >> 5 & 1) && (cap >> 6 & 1)) has |= 1;
  if (cap >> 7 & 1) has |= 2 | 8;
#elif defined(__APPLE__)
  has |= 3 | 8;   /* every arm64 Mac has them all */
#endif
  return has;
}
static int w_hash_cpu(int want) {
  static int known;
  int has = __atomic_load_n(&known, __ATOMIC_RELAXED);
  if (!has) {
    has = w_hash_cpu_ask();
    __atomic_store_n(&known, has, __ATOMIC_RELAXED);
  }
  return has & want;
}

static const uint32_t w_sha256_k[64] __attribute__((aligned(16))) = {
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};
#endif

#if defined(W_HASH_X86)
/* The SHA instructions by the compilers' own names: the header that has the
   usual ones, immintrin.h, takes 0.3 s to compile. */
#define W_SHA2(op, a, b) ((__m128i)__builtin_ia32_##op((__v4si)(a), (__v4si)(b)))
#define W_SHA3(op, a, b, c) ((__m128i)__builtin_ia32_##op((__v4si)(a), (__v4si)(b), (__v4si)(c)))
#define W_SHA3I(op, a, b, n) ((__m128i)__builtin_ia32_##op((__v4si)(a), (__v4si)(b), n))
__attribute__((target("sha,sse4.1,ssse3")))
static void w_sha256_hw(uint32_t st[8], const uint8_t *p, int64_t count) {
  const __m128i swap = _mm_set_epi64x(0x0c0d0e0f08090a0b, 0x0405060700010203);
  /* the instructions want the words as ABEF and CDGH */
  __m128i t = _mm_shuffle_epi32(_mm_loadu_si128((const __m128i *)st), 0xB1);
  __m128i b = _mm_shuffle_epi32(_mm_loadu_si128((const __m128i *)(st + 4)), 0x1B);
  __m128i a = _mm_alignr_epi8(t, b, 8);
  b = _mm_blend_epi16(b, t, 0xF0);
  for (; count > 0; count--, p += 64) {
    const __m128i a0 = a, b0 = b;
    __m128i m[4];
    for (int i = 0; i < 16; i++) {
      __m128i w;
      if (i < 4) {
        w = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i *)(p + i * 16)), swap);
      } else {
        const __m128i w1 = m[(i + 3) & 3], w2 = m[(i + 2) & 3];
        w = _mm_add_epi32(W_SHA2(sha256msg1, m[i & 3], m[(i + 1) & 3]), _mm_alignr_epi8(w1, w2, 4));
        w = W_SHA2(sha256msg2, w, w1);
      }
      m[i & 3] = w;
      const __m128i k = _mm_add_epi32(w, _mm_load_si128((const __m128i *)(w_sha256_k + i * 4)));
      b = W_SHA3(sha256rnds2, b, a, k);
      a = W_SHA3(sha256rnds2, a, b, _mm_shuffle_epi32(k, 0x0E));
    }
    a = _mm_add_epi32(a, a0);
    b = _mm_add_epi32(b, b0);
  }
  t = _mm_shuffle_epi32(a, 0x1B);
  b = _mm_shuffle_epi32(b, 0xB1);
  _mm_storeu_si128((__m128i *)st, _mm_blend_epi16(t, b, 0xF0));
  _mm_storeu_si128((__m128i *)(st + 4), _mm_alignr_epi8(b, t, 8));
}

__attribute__((target("sha,sse4.1,ssse3")))
static void w_sha1_hw(uint32_t st[5], const uint8_t *p, int64_t count) {
  const __m128i swap = _mm_set_epi64x(0x0001020304050607, 0x08090a0b0c0d0e0f);
  __m128i a = _mm_shuffle_epi32(_mm_loadu_si128((const __m128i *)st), 0x1B);
  __m128i e = _mm_set_epi32((int)st[4], 0, 0, 0);
  for (; count > 0; count--, p += 64) {
    const __m128i a0 = a, e0 = e;
    __m128i m[4], last = a;
    for (int i = 0; i < 20; i++) {
      __m128i w;
      if (i < 4) {
        w = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i *)(p + i * 16)), swap);
      } else {
        w = _mm_xor_si128(W_SHA2(sha1msg1, m[i & 3], m[(i + 1) & 3]), m[(i + 2) & 3]);
        w = W_SHA2(sha1msg2, w, m[(i + 3) & 3]);
      }
      m[i & 3] = w;
      e = i == 0 ? _mm_add_epi32(e, w) : W_SHA2(sha1nexte, last, w);
      last = a;
      a = i < 5 ? W_SHA3I(sha1rnds4, a, e, 0) : i < 10 ? W_SHA3I(sha1rnds4, a, e, 1)
        : i < 15 ? W_SHA3I(sha1rnds4, a, e, 2) : W_SHA3I(sha1rnds4, a, e, 3);
    }
    e = W_SHA2(sha1nexte, last, e0);
    a = _mm_add_epi32(a, a0);
  }
  _mm_storeu_si128((__m128i *)st, _mm_shuffle_epi32(a, 0x1B));
  st[4] = (uint32_t)_mm_extract_epi32(e, 3);
}

/* CRC-32 by carry-less multiplication, 64 bytes at a time: Intel's "Fast CRC
   Computation for Generic Polynomials Using PCLMULQDQ", with its constants
   for this polynomial. `n` is at least 64 and a multiple of 16, and `c` is
   the register, not the finished value. */
__attribute__((target("pclmul,sse4.1")))
static uint32_t w_crc32_hw(uint32_t c, const uint8_t *p, int64_t n) {
  const __m128i *at = (const __m128i *)p;
  __m128i x1 = _mm_xor_si128(_mm_loadu_si128(at), _mm_cvtsi32_si128((int)c));
  __m128i x2 = _mm_loadu_si128(at + 1), x3 = _mm_loadu_si128(at + 2), x4 = _mm_loadu_si128(at + 3);
  __m128i k = _mm_set_epi64x(0x01c6e41596, 0x0154442bd4);
#define W_FOLD(x, y) _mm_xor_si128(_mm_xor_si128(_mm_clmulepi64_si128(x, k, 0x00), _mm_clmulepi64_si128(x, k, 0x11)), y)
  for (at += 4, n -= 64; n >= 64; at += 4, n -= 64) {
    x1 = W_FOLD(x1, _mm_loadu_si128(at));
    x2 = W_FOLD(x2, _mm_loadu_si128(at + 1));
    x3 = W_FOLD(x3, _mm_loadu_si128(at + 2));
    x4 = W_FOLD(x4, _mm_loadu_si128(at + 3));
  }
  k = _mm_set_epi64x(0x00ccaa009e, 0x01751997d0);
  x1 = W_FOLD(x1, x2);
  x1 = W_FOLD(x1, x3);
  x1 = W_FOLD(x1, x4);
  for (; n >= 16; at++, n -= 16) x1 = W_FOLD(x1, _mm_loadu_si128(at));
#undef W_FOLD
  /* 128 bits to 64, then to 32 (Barrett) */
  const __m128i low = _mm_setr_epi32(-1, 0, -1, 0);
  x1 = _mm_xor_si128(_mm_srli_si128(x1, 8), _mm_clmulepi64_si128(x1, k, 0x10));
  x1 = _mm_xor_si128(_mm_srli_si128(x1, 4), _mm_clmulepi64_si128(_mm_and_si128(x1, low), _mm_set_epi64x(0, 0x0163cd6124), 0x00));
  k = _mm_set_epi64x(0x01f7011641, 0x01db710641);
  x2 = _mm_clmulepi64_si128(_mm_and_si128(x1, low), k, 0x10);
  x2 = _mm_clmulepi64_si128(_mm_and_si128(x2, low), k, 0x00);
  return (uint32_t)_mm_extract_epi32(_mm_xor_si128(x1, x2), 1);
}
#endif

#if defined(W_HASH_ARM)
/* The instructions by name: the compiler's functions for them are there only
   when the whole program may use them. */
#define W_SHA_OP(name, op) \
  static inline uint32x4_t name(uint32x4_t a, uint32x4_t b, uint32x4_t c) { \
    __asm__(".arch_extension crypto\n\t" op : "+w"(a) : "w"(b), "w"(c)); \
    return a; \
  }
W_SHA_OP(w_sha256h, "sha256h %q0, %q1, %2.4s")
W_SHA_OP(w_sha256h2, "sha256h2 %q0, %q1, %2.4s")
W_SHA_OP(w_sha256su1, "sha256su1 %0.4s, %1.4s, %2.4s")
W_SHA_OP(w_sha1su0, "sha1su0 %0.4s, %1.4s, %2.4s")
#undef W_SHA_OP
static inline uint32x4_t w_sha256su0(uint32x4_t a, uint32x4_t b) {
  __asm__(".arch_extension crypto\n\tsha256su0 %0.4s, %1.4s" : "+w"(a) : "w"(b));
  return a;
}
static inline uint32x4_t w_sha1su1(uint32x4_t a, uint32x4_t b) {
  __asm__(".arch_extension crypto\n\tsha1su1 %0.4s, %1.4s" : "+w"(a) : "w"(b));
  return a;
}
static inline uint32_t w_sha1h(uint32_t x) {
  uint32_t r;
  __asm__(".arch_extension crypto\n\tsha1h %s0, %s1" : "=w"(r) : "w"(x));
  return r;
}
static inline uint32x4_t w_sha1rounds(int how, uint32x4_t a, uint32_t e, uint32x4_t k) {
  if (how == 0) __asm__(".arch_extension crypto\n\tsha1c %q0, %s1, %2.4s" : "+w"(a) : "w"(e), "w"(k));
  else if (how == 2) __asm__(".arch_extension crypto\n\tsha1m %q0, %s1, %2.4s" : "+w"(a) : "w"(e), "w"(k));
  else __asm__(".arch_extension crypto\n\tsha1p %q0, %s1, %2.4s" : "+w"(a) : "w"(e), "w"(k));
  return a;
}
static inline uint32x4_t w_big_words(const uint8_t *p) {
  return vreinterpretq_u32_u8(vrev32q_u8(vld1q_u8(p)));
}

static void w_sha256_hw(uint32_t st[8], const uint8_t *p, int64_t count) {
  uint32x4_t a = vld1q_u32(st), b = vld1q_u32(st + 4);
  for (; count > 0; count--, p += 64) {
    const uint32x4_t a0 = a, b0 = b;
    uint32x4_t m[4];
    for (int i = 0; i < 16; i++) {
      uint32x4_t w = i < 4 ? w_big_words(p + i * 16)
        : w_sha256su1(w_sha256su0(m[i & 3], m[(i + 1) & 3]), m[(i + 2) & 3], m[(i + 3) & 3]);
      m[i & 3] = w;
      const uint32x4_t k = vaddq_u32(w, vld1q_u32(w_sha256_k + i * 4)), was = a;
      a = w_sha256h(a, b, k);
      b = w_sha256h2(b, was, k);
    }
    a = vaddq_u32(a, a0);
    b = vaddq_u32(b, b0);
  }
  vst1q_u32(st, a);
  vst1q_u32(st + 4, b);
}

static void w_sha1_hw(uint32_t st[5], const uint8_t *p, int64_t count) {
  static const uint32_t ks[4] = { 0x5a827999, 0x6ed9eba1, 0x8f1bbcdc, 0xca62c1d6 };
  uint32x4_t a = vld1q_u32(st);
  uint32_t e = st[4];
  for (; count > 0; count--, p += 64) {
    const uint32x4_t a0 = a;
    const uint32_t e0 = e;
    uint32x4_t m[4];
    for (int i = 0; i < 20; i++) {
      uint32x4_t w = i < 4 ? w_big_words(p + i * 16)
        : w_sha1su1(w_sha1su0(m[i & 3], m[(i + 1) & 3], m[(i + 2) & 3]), m[(i + 3) & 3]);
      m[i & 3] = w;
      const uint32_t next = w_sha1h(vgetq_lane_u32(a, 0));
      a = w_sha1rounds(i / 5, a, e, vaddq_u32(w, vdupq_n_u32(ks[i / 5])));
      e = next;
    }
    a = vaddq_u32(a, a0);
    e += e0;
  }
  vst1q_u32(st, a);
  st[4] = e;
}

static uint32_t w_crc32_hw(uint32_t c, const uint8_t *p, int64_t n) {
  for (; n >= 8; p += 8, n -= 8) {
    uint64_t v;
    memcpy(&v, p, 8);
    __asm__(".arch_extension crc\n\tcrc32x %w0, %w0, %x1" : "+r"(c) : "r"(v));
  }
  return c;
}
#endif

/* The state after `count` 64-byte blocks of `data` from byte `from` on, as
   the 32-bit words of `state` in the machine's order: op 1 SHA-256, op 2
   SHA-1. Nothing when this machine cannot. */
W_RT WStr *w_hash_blocks(int64_t op, WStr *state, WStr *data, int64_t from, int64_t count) {
#if defined(W_HASH_X86) || defined(W_HASH_ARM)
  int64_t words = op == 1 ? 8 : 5;
  if (w_hash_cpu(1) && state->len == words * 4 && from >= 0 && count >= 0 && count <= (data->len - from) / 64) {
    uint32_t st[8];
    memcpy(st, state->data, (size_t)words * 4);
    const uint8_t *p = (const uint8_t *)data->data + from;
    if (op == 1) w_sha256_hw(st, p, count);
    else w_sha1_hw(st, p, count);
    return Str_from((const char *)st, words * 4);
  }
#else
  (void)op; (void)state; (void)data; (void)from; (void)count;
#endif
  return Str_from("", 0);
}

/* The CRC-32 of what `crc` is the CRC-32 of and then `data`, or -1 when this
   machine cannot, or `data` is so short that the module's own is as good. */
W_RT int64_t w_crc32(int64_t crc, WStr *data) {
#if defined(W_HASH_X86) || defined(W_HASH_ARM)
  if (data->len >= 64 && w_hash_cpu(2)) {
    static const uint32_t half[16] = {
      0x00000000, 0x1db71064, 0x3b6e20c8, 0x26d930ac, 0x76dc4190, 0x6b6b51f4, 0x4db26158, 0x5005713c,
      0xedb88320, 0xf00f9344, 0xd6d6a3e8, 0xcb61b38c, 0x9b64c2b0, 0x86d3d2d4, 0xa00ae278, 0xbdbdf21c,
    };
    const uint8_t *p = (const uint8_t *)data->data;
    int64_t whole = data->len & ~(int64_t)15;
    uint32_t c = w_crc32_hw((uint32_t)crc ^ 0xffffffffu, p, whole);
    for (int64_t i = whole; i < data->len; i++) {
      c ^= p[i];
      c = half[c & 15] ^ c >> 4;
      c = half[c & 15] ^ c >> 4;
    }
    return (int64_t)(c ^ 0xffffffffu);
  }
#else
  (void)crc; (void)data;
#endif
  return -1;
}

#if defined(W_HASH_X86)
/* in assembly, since compilers disagree on which target has the builtins */
static uint32_t w_crc32c_hw(uint32_t c, const uint8_t *p, int64_t n) {
  uint64_t x = c;
  for (; n >= 8; p += 8, n -= 8) {
    uint64_t v;
    memcpy(&v, p, 8);
    __asm__("crc32q %1, %0" : "+r"(x) : "r"(v));
  }
  c = (uint32_t)x;
  for (; n > 0; p++, n--) __asm__("crc32b %1, %0" : "+r"(c) : "q"(*p));
  return c;
}
#elif defined(W_HASH_ARM)
static uint32_t w_crc32c_hw(uint32_t c, const uint8_t *p, int64_t n) {
  for (; n >= 8; p += 8, n -= 8) {
    uint64_t v;
    memcpy(&v, p, 8);
    __asm__(".arch_extension crc\n\tcrc32cx %w0, %w0, %x1" : "+r"(c) : "r"(v));
  }
  for (; n > 0; p++, n--) __asm__(".arch_extension crc\n\tcrc32cb %w0, %w0, %w1" : "+r"(c) : "r"((uint32_t)*p));
  return c;
}
#endif

/* The CRC-32C (Castagnoli) of what `crc` is the CRC-32C of and then `data`,
   or -1 when this machine has no instructions for it. */
W_RT int64_t w_crc32c(int64_t crc, WStr *data) {
#if defined(W_HASH_X86) || defined(W_HASH_ARM)
  if (w_hash_cpu(8)) return (int64_t)(w_crc32c_hw((uint32_t)crc ^ 0xffffffffu, (const uint8_t *)data->data, data->len) ^ 0xffffffffu);
#else
  (void)crc; (void)data;
#endif
  return -1;
}
