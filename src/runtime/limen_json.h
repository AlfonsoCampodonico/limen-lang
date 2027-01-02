/* JSON's texts and numbers, for limen_rt.c and the std json module, which
   has the same functions written in Limen for where these are not
   (`limen eval`). The writers put text into the Bytes *p from `at` on and
   give the position after it; there are at least W_JSON_ROOM bytes more. The
   module's writers make those Bytes themselves and share them with nobody,
   so nothing here looks at their count. */

/* Room for `need` bytes. What is new holds nothing in particular: the module
   writes each byte before it gives any away. */
W_NOINLINE W_RT WStr *w_json_grow(WStr **p, int64_t need) {
  int64_t n = (*p)->len * 2;
  if (n < 4000) n = 4000;   /* the text gets a block of its own size at the end */
  if (n < need) n = need;
  Bytes_make(p, n);
  (*p)->len = n;
  (*p)->data[n] = 0;
  return *p;
}

/* Whether eight bytes, the first lowest, hold a `"`, a `\` or one below 32:
   the top bit of each, where the lowest bit set is sure. */
static inline uint64_t w_json_marks(uint64_t w) {
  const uint64_t ones = 0x0101010101010101ull;
  uint64_t q = (w ^ ones * 0x22) - ones, s = (w ^ ones * 0x5c) - ones, c = w - ones * 32;
  return (q | s | c) & ~w & ones << 7;
}
static inline int w_json_get2(const char *s) { return (unsigned char)s[0] | (unsigned char)s[1] << 8; }
static inline uint64_t w_json_get8(const char *s) { uint64_t w; memcpy(&w, s, 8); return w; }
#if defined(__SSE2__)
/* the same of 16 bytes: a bit for each (without emmintrin.h, which takes
   longer to compile than all of this) */
typedef unsigned char WJson16 __attribute__((vector_size(16), aligned(1), may_alias));
static inline unsigned w_json_marks16(const char *s) {
  typedef char C16 __attribute__((vector_size(16)));
  WJson16 v = *(const WJson16 *)s;
  return (unsigned)__builtin_ia32_pmovmskb128((C16)((v == '"') | (v == '\\') | (v < 32)));
}
#endif

/* Reading a few bytes past a text's end is no error to the processor within
   a page, but it is one to the sanitizers. */
#ifdef __has_feature
#if __has_feature(address_sanitizer) || __has_feature(thread_sanitizer)
#define W_JSON_EXACT
#endif
#endif
#if defined(__SSE2__) && !defined(W_JSON_EXACT) && !defined(__SANITIZE_ADDRESS__) && !defined(__SANITIZE_THREAD__)
#define W_JSON_PAST
#endif

/* The first byte of s from i on, n bytes long, that is `"`, `\` or below 32,
   or n. */
static inline int64_t w_json_plain(const char *s, int64_t i, int64_t n) {
#if defined(__SSE2__)
  for (; i + 16 <= n; i += 16) {
    unsigned m = w_json_marks16(s + i);
    if (m) return i + __builtin_ctz(m);
  }
#endif
  for (; i + 8 <= n; i += 8) {
    uint64_t m = w_json_marks(w_json_get8(s + i));
    if (m) return i + (__builtin_ctzll(m) >> 3);
  }
  for (; i < n; i++) if ((unsigned char)s[i] < 32 || s[i] == '"' || s[i] == '\\') return i;
  return n;
}
W_RT int64_t w_json_end(WStr *b, int64_t i) { return i < 0 ? 0 : w_json_plain(b->data, i, b->len); }

/* s's bytes from i on, escaped, and the closing quote */
W_NOINLINE static int64_t w_json_escaped(WStr **p, int64_t at, const char *s, int64_t i, int64_t n) {
  while (i < n) {
    int64_t end = w_json_plain(s, i, n), k = end - i;
    WStr *b = *p;
    if (at + k + 6 + W_JSON_ROOM > b->len) b = w_json_grow(p, at + k + 6 + W_JSON_ROOM);
    memcpy(b->data + at, s + i, (size_t)k);
    at += k;
    i = end;
    if (i == n) break;
    unsigned char c = (unsigned char)s[i++];
    char *to = b->data + at;
    to[0] = '\\';
    char e = c == '"' || c == '\\' ? (char)c : c == '\n' ? 'n' : c == '\r' ? 'r' : c == '\t' ? 't' : 0;
    if (e) { to[1] = e; at += 2; continue; }
    memcpy(to + 1, "u00", 3);
    to[4] = "0123456789abcdef"[c >> 4];
    to[5] = "0123456789abcdef"[c & 15];
    at += 6;
  }
  (*p)->data[at] = '"';
  return at + 1;
}

/* s as a string literal */
W_RT int64_t w_json_str(WStr **p, int64_t at, WStr *str) {
  int64_t n = str->len, i = 0;
  const char *s = str->data;
  WStr *b = *p;
  if (at + n + 2 + W_JSON_ROOM > b->len) b = w_json_grow(p, at + n + 2 + W_JSON_ROOM);
  char *to = b->data + at;
  *to++ = '"';
#ifdef W_JSON_PAST
  /* Sixteen bytes at a time, the last ones with some that are not the
     text's: most texts are shorter, and need no guess at how long they are.
     Those bytes are in the same page as the text's last, or it goes on
     below. */
  for (; __builtin_expect(((uintptr_t)(s + i) & 4095) <= 4096 - 16, 1); i += 16) {
    unsigned m = w_json_marks16(s + i);
    int64_t left = n - i;
    if (left <= 16) {
      if (m & ((1u << left) - 1)) return w_json_escaped(p, at + 1 + i, s, i, n);
      memcpy(to + i, s + i, 16);
      to[n] = '"';
      return at + n + 2;
    }
    if (m) return w_json_escaped(p, at + 1 + i, s, i, n);
    memcpy(to + i, s + i, 16);
  }
#endif
  for (; i + 8 <= n; i += 8) {
    uint64_t w = w_json_get8(s + i);
    if (w_json_marks(w)) return w_json_escaped(p, at + 1 + i, s, i, n);
    memcpy(to + i, &w, 8);
  }
  for (; i < n; i++) {
    if ((unsigned char)s[i] < 32 || s[i] == '"' || s[i] == '\\') return w_json_escaped(p, at + 1 + i, s, i, n);
    to[i] = s[i];
  }
  to[n] = '"';
  return at + n + 2;
}

/* 00 to 99 */
static const char w_json_pairs[201] =
  "0001020304050607080910111213141516171819202122232425262728293031323334353637383940414243444546474849"
  "5051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899";

static inline int w_json_width(uint64_t n) {
  if (n < 100) return n < 10 ? 1 : 2;
  if (n < 10000) return n < 1000 ? 3 : 4;
  int k = 5;
  for (uint64_t top = 100000; k < 20 && n >= top; top *= 10) k++;
  return k;
}
/* n in k digits, which are enough, to `to` */
static inline char *w_json_digits(char *to, uint64_t n, int k) {
  char *q = to + k;
  while (k >= 2) { uint64_t m = n / 100; q -= 2; k -= 2; memcpy(q, w_json_pairs + (n - m * 100) * 2, 2); n = m; }
  if (k) q[-1] = (char)('0' + n);
  return to;
}
/* Writes up to eight bytes from `to` on, and gives the place after n's
   digits. Under 10^8 they are all worked out at once and the zeros before
   the first shifted away. */
static inline char *w_json_put_u(char *to, uint64_t n) {
  if (__builtin_expect(n < 100000000, 1)) {
    const uint64_t ones = 0x0101010101010101ull;
    uint64_t v = n / 10000 | (n % 10000) << 32;
    uint64_t top = (v * 10486 >> 20) & 0x0000007f0000007full;
    v = top | (v - top * 100) << 16;
    top = (v * 103 >> 10) & 0x000f000f000f000full;
    v = top | (v - top * 10) << 8;
    int zeros = __builtin_ctzll(v | 1ull << 56) & ~7;
    v = (v + ones * '0') >> zeros;
    memcpy(to, &v, 8);
    return to + 8 - (zeros >> 3);
  }
  int k = w_json_width(n);
  w_json_digits(to, n, k);
  return to + k;
}
W_RT int64_t w_json_int(WStr **p, int64_t at, int64_t n) {
  WStr *b = *p;
  if (at + 20 + W_JSON_ROOM > b->len) b = w_json_grow(p, at + 20 + W_JSON_ROOM);
  char *to = b->data + at;
  uint64_t u = (uint64_t)n;
  if (n < 0) { *to++ = '-'; u = 0 - u; }
  return w_json_put_u(to, u) - b->data;
}

/* A Float, as the module's `num_text` has it, or -1 for one of those that it
   writes itself. */
W_RT int64_t w_json_num(WStr **p, int64_t at, double x) {
#ifdef __SIZEOF_INT128__
  double a = x < 0 ? -x : x;
  /* not NaN, an infinity, nor one held with fewer bits */
  if (!((a >= DBL_MIN && a <= DBL_MAX) || a == 0)) return -1;
  if (a < 1e17 && a == (double)(int64_t)a) return w_json_int(p, at, (int64_t)x);
  WStr *b = *p;
  if (at + 40 + W_JSON_ROOM > b->len) b = w_json_grow(p, at + 40 + W_JSON_ROOM);
  char *to = b->data + at;
  if (x < 0) *to++ = '-';
  int e;
  uint64_t m = (uint64_t)lc_float_digits(a, &e);
  while (m % 10 == 0) { m /= 10; e++; }
  int n = w_json_width(m), point = n + e;
  /* as the text of up to 15 digits is written, and of more */
  if (n <= 15 ? point > -4 && point <= 15 : point > -6 && point <= 21) {
    if (point <= 0) {
      memcpy(to, "0.000000", 8);
      to += 2 - point;
      w_json_digits(to, m, n);
      return to + n - b->data;
    }
    if (e >= 0) {
      w_json_digits(to, m, n);
      memset(to + n, '0', (size_t)e);
      return to + n + e - b->data;
    }
    /* the digits one place on, and those before the point moved back */
    w_json_digits(to + 1, m, n);
    memmove(to, to + 1, (size_t)point);
    to[point] = '.';
    return to + n + 1 - b->data;
  }
  w_json_digits(to + 1, m, n);
  to[0] = to[1];
  if (n > 1) { to[1] = '.'; to += n + 1; } else to += 1;
  *to++ = 'e';
  int ex = point - 1;
  *to++ = ex < 0 ? '-' : '+';
  if (ex < 0) ex = -ex;
  if (n <= 15 && ex < 10) *to++ = '0';
  return w_json_put_u(to, (uint64_t)ex) - b->data;
#else
  (void)p; (void)at; (void)x;
  return -1;
#endif
}

/* ---------- reading ---------- */

/* The number that b's bytes from `at` to `end` are, by JSON's grammar. */
W_RT double w_json_float(WStr *b, int64_t at, int64_t end) {
  double x = 0;
  if (at < 0 || end > b->len || at >= end) return 0;
  lc_parse_float(b->data + at, (size_t)(end - at), &x);
  return x;
}

static inline int w_json_hex4(const char *s) {
  int n = 0;
  for (int i = 0; i < 4; i++) {
    unsigned char c = (unsigned char)s[i], l = c | 32;
    int d = c >= '0' && c <= '9' ? c - '0' : l >= 'a' && l <= 'f' ? l - 'a' + 10 : -1;
    if (d < 0) return -1;
    n = n << 4 | d;
  }
  return n;
}
/* Where the string literal that goes on at `at`, after its opening quote,
   has its closing one; 0 where it has none or is not one. */
W_RT int64_t w_json_close(WStr *b, int64_t at) {
  const char *s = b->data;
  int64_t i = at, n = b->len;
  for (;;) {
    i = w_json_plain(s, i, n);
    if (i >= n || (unsigned char)s[i] < 32) return 0;
    if (s[i] == '"') return i;
    i += 2;
    if (i >= n) return 0;
  }
}
/* The text of such a one from `at` to `end`, or empty where an escape in it is none. */
W_RT WStr *w_json_text(WStr *b, int64_t at, int64_t end) {
  const char *s = b->data;
  WStr *r = Str_new(end - at);
  char *to = r->data;
  int64_t i = at;
  while (i < end) {
    int64_t k = w_json_plain(s, i, end) - i;
    memcpy(to, s + i, (size_t)k);
    to += k; i += k;
    if (i >= end) break;
    char c = s[i + 1];
    i += 2;
    switch (c) {
      case '"': case '\\': case '/': *to++ = c; continue;
      case 'n': *to++ = '\n'; continue;
      case 't': *to++ = '\t'; continue;
      case 'r': *to++ = '\r'; continue;
      case 'b': *to++ = '\b'; continue;
      case 'f': *to++ = '\f'; continue;
      case 'u': break;
      default: goto bad;
    }
    int u = i + 4 <= end ? w_json_hex4(s + i) : -1;
    if (u < 0) goto bad;
    i += 4;
    if (u >= 0xd800 && u < 0xe000) {
      int lo = u < 0xdc00 && i + 6 <= end && s[i] == '\\' && s[i + 1] == 'u' ? w_json_hex4(s + i + 2) : -1;
      if (lo < 0xdc00 || lo > 0xdfff) goto bad;
      u = 0x10000 + ((u - 0xd800) << 10) + (lo - 0xdc00);
      i += 6;
    }
    if (u < 0x80) *to++ = (char)u;
    else if (u < 0x800) { *to++ = (char)(0xc0 | u >> 6); *to++ = (char)(0x80 | (u & 63)); }
    else if (u < 0x10000) { *to++ = (char)(0xe0 | u >> 12); *to++ = (char)(0x80 | (u >> 6 & 63)); *to++ = (char)(0x80 | (u & 63)); }
    else { *to++ = (char)(0xf0 | u >> 18); *to++ = (char)(0x80 | (u >> 12 & 63)); *to++ = (char)(0x80 | (u >> 6 & 63)); *to++ = (char)(0x80 | (u & 63)); }
  }
  r->len = to - r->data;
  *to = 0;
  return r;
bad:
  r->len = 0;
  r->data[0] = 0;
  return r;
}

W_NOINLINE W_RT int64_t w_json_skip(WStr *b, int64_t at) {
  int64_t n = b->len;
  if (at < 0) return 0;
  /* a new line, and the spaces before what is on it */
  if (at < n && b->data[at] == '\n') at++;
  while (at + 8 <= n && w_json_get8(b->data + at) == 0x2020202020202020ull) at += 8;
  while (at < n && (b->data[at] == ' ' || b->data[at] == '\n' || b->data[at] == '\r' || b->data[at] == '\t')) at++;
  return at >= n ? n << 8 : at << 8 | (unsigned char)b->data[at];
}

/* The string literal that goes on at *at, after its opening quote; *at is
   then after its closing one, or -1 where it is wrong. */
W_RT WStr *w_json_string(int64_t *at, WStr *b) {
  int64_t i = *at, end = w_json_plain(b->data, i, b->len);
  if (end < b->len && b->data[end] == '"') { *at = end + 1; return w_str_piece(b->data + i, end - i); }
  if (end < b->len && b->data[end] == '\\' && (end = w_json_close(b, i))) {
    WStr *r = w_json_text(b, i, end);
    if (r->len) { *at = end + 1; return r; }
    Str_drop(r);
  }
  *at = -1;
  return Str_new(0);
}

/* A hash of b's bytes from `at` to `end`, by the first and last eight of
   them and how many they are, and the first eight, or all with zeros after
   them, in *head. */
static inline int64_t w_json_hash_of(int64_t *head, const char *s, int64_t len, int64_t room) {
  uint64_t h = 0, t = 0;
  if (len >= 8) { h = w_json_get8(s); if (len > 8) t = w_json_get8(s + len - 8); }
  else if (room >= 8) { if (len) h = w_json_get8(s) & (~0ull >> (64 - len * 8)); }
  else for (int64_t i = 0; i < len; i++) h |= (uint64_t)(unsigned char)s[i] << i * 8;
  *head = (int64_t)h;
  return (int64_t)((h + t * 31 + (uint64_t)len) * 0x9e3779b97f4a7c15ull);
}
W_RT int64_t w_json_hash(int64_t *head, WStr *b, int64_t at, int64_t end) {
  if (at < 0 || end > b->len || at > end) return 0;
  return w_json_hash_of(head, b->data + at, end - at, b->len - at);
}
/* Where the key that goes on at `at` ends, with its hash, or -1 when it has
   an escape in it or is wrong. */
W_RT int64_t w_json_key(int64_t *head, int64_t *hash, WStr *b, int64_t at) {
  int64_t end = w_json_plain(b->data, at, b->len);
  if (end >= b->len || b->data[end] != '"') return -1;
  *hash = w_json_hash_of(head, b->data + at, end - at, b->len - at);
  return end;
}

/* The digits from s on, after those that made *v; `safe` is the last place
   where eight bytes can be read. Eight at a time, as how many there are is
   not a thing a processor guesses. */
static inline const char *w_json_read_digits(const char *s, const char *safe, uint64_t *v) {
  static const uint32_t tens[8] = { 1, 10, 100, 1000, 10000, 100000, 1000000, 10000000 };
  const uint64_t ones = 0x0101010101010101ull;
  while (s <= safe) {
    uint64_t w = w_json_get8(s), d = w - ones * '0';
    /* the lowest mark is the first byte that is no digit */
    uint64_t m = ((w + ones * 0x46) | d) & ones << 7;
    int k = m ? __builtin_ctzll(m) >> 3 : 8;
    if (!k) return s;
    d <<= 64 - k * 8;
    d = d * 10 + (d >> 8);
    d = ((d & 0x000000ff000000ffull) * 0x000f424000000064ull + (d >> 16 & 0x000000ff000000ffull) * 0x0000271000000001ull) >> 32;
    *v = *v * (k == 8 ? 100000000 : tens[k]) + d;
    s += k;
    if (k < 8) return s;
  }
  for (unsigned c; (c = (unsigned)(unsigned char)*s - '0') < 10; s++) *v = *v * 10 + c;
  return s;
}

/* The number at `at`, into *n when it is whole and else into *x: twice where
   it ends, and one more for a Float. 0 where it is wrong, or longer than is
   read here. */
W_RT int64_t w_json_number(int64_t *n, double *x, WStr *b, int64_t at) {
  /* a text ends in a byte that is no digit */
  const char *s = b->data + at, *safe = b->data + b->len - 8;
  bool neg = *s == '-';
  if (neg) s++;
  const char *from = s;
  uint64_t v = 0;
  s = w_json_read_digits(s, safe, &v);
  int64_t digits = s - from;
  if (digits == 0 || (digits > 1 && *from == '0')) return 0;
  if (*s != '.' && *s != 'e' && *s != 'E' && !(neg && v == 0)) {
    if (digits > 18) return 0;
    *n = neg ? -(int64_t)v : (int64_t)v;
    return (s - b->data) * 2;
  }
  int64_t e = 0;
  if (*s == '.') {
    const char *point = ++s;
    s = w_json_read_digits(s, safe, &v);
    e = point - s;
    if (e == 0) return 0;
    digits -= e;
  }
  /* zeros before the first digit that counts do too, here */
  if (digits > 19) return 0;
  if (*s == 'e' || *s == 'E') {
    s++;
    bool down = *s == '-';
    if (*s == '-' || *s == '+') s++;
    const char *exp = s;
    int64_t k = 0;
    while (*s >= '0' && *s <= '9' && s - exp < 6) k = k * 10 + (*s++ - '0');
    if (s == exp || s - exp == 6) return 0;
    e += down ? -k : k;
  }
  double r;
  if (v == 0) r = 0;
#ifdef __SIZEOF_INT128__
  else if (e < -1000 || e > 1000 || !lc_float_of(v, (int)e, &r)) return 0;
#else
  else return 0;
#endif
  *x = neg ? -r : r;
  return (s - b->data) * 2 + 1;
}

/* ---------- straight into a struct ----------
   What a reader that the compiler writes for a type calls for each member of
   an object. `keys` holds the names it knows: for each, how many bytes follow
   that are it and a quote, then those; and 8 bytes that are none of them. */

/* Whether the n bytes at `at`, a name and the quote after it, are those at k. */
static inline bool w_json_is(const char *k, WStr *b, int64_t at, int64_t n) {
  const char *s = b->data + at;
  if (__builtin_expect(at + 8 > b->len || n > 16, 0)) return at + n <= b->len && !memcmp(k, s, (size_t)n);
  if (n <= 8) return !((w_json_get8(k) ^ w_json_get8(s)) << (64 - n * 8));
  return at + n <= b->len && w_json_get8(k) == w_json_get8(s) && w_json_get8(k + n - 8) == w_json_get8(s + n - 8);
}
/* A number below 0 for the name of n bytes at s; two names that share one
   are taken to be the same one until somebody looks. */
static inline int64_t w_json_name(const char *s, int64_t n, int64_t room) {
  int64_t head;
  uint64_t h = (uint64_t)w_json_hash_of(&head, s, n, room);
  for (int64_t i = 8; i + 8 < n; i += 8) h = (h ^ h >> 32 ^ w_json_get8(s + i)) * 0x9e3779b97f4a7c15ull;
  return (int64_t)(h | 1ull << 63);
}

/* Which of `keys` the next member's is. *at is where the value before it
   ended, or with *want at -1 what w_json_next gave for the object; it is then
   what w_json_next gives for the member's value. *want is where in `keys` to
   look first: members mostly come in the order that they are written in.
   Below 0 for a key that is not there; W_JSON_DONE after the last member,
   with *at after the object; W_JSON_ODD, and *at -1, where the text is wrong
   or a key has an escape in it. With *want at -2 it is a string that is one
   of `keys` which goes on there, and nothing after it is looked at. With it
   at -3, see w_json_seek. */
static int64_t w_json_seek(int64_t *at, int64_t *want, WStr *b, WStr *keys);
#define W_JSON_DONE 1000
#define W_JSON_ODD 1001
W_RT int64_t w_json_field(int64_t *at, int64_t *want, WStr *b, WStr *keys) {
  int64_t next = *at, from = *want, i;
  if (__builtin_expect(from == -3, 0)) return w_json_seek(at, want, b, keys);
  /* the usual case: the next name in `keys`, with no space before it */
  if (from >= 0 && next >= 0 && next + 24 <= b->len && w_json_get2(b->data + next) == (',' | '"' << 8)) {
    const char *k = keys->data + (from >> 16), *s = b->data + next + 2;
    int64_t n = (unsigned char)*k++;
    if (n <= 16 && (n <= 8 ? !((w_json_get8(k) ^ w_json_get8(s)) << (64 - n * 8))
                           : w_json_get8(k) == w_json_get8(s) && w_json_get8(k + n - 8) == w_json_get8(s + n - 8)) && s[n] == ':') {
      *want = from + ((n + 1) << 16) + 1;
      *at = w_json_next(b, next + n + 3);
      return from & 65535;
    }
  }
  if (next < 0) return W_JSON_ODD;
  if (from >= 0) {
    next = w_json_next(b, next);
    if ((next & 255) == ',') {
      next = w_json_next(b, (next >> 8) + 1);
      if ((next & 255) != '"') goto odd;
    } else if ((next & 255) != '}') goto odd;
  } else {
    if (from == -1) {
      if ((next & 255) != '{') goto odd;
      next = w_json_next(b, (next >> 8) + 1);
    } else if ((next & 255) != '"') goto odd;
    from = 0;
  }
  if ((next & 255) == '}') { *at = (next >> 8) + 1; return W_JSON_DONE; }
  if ((next & 255) != '"') goto odd;
  i = (next >> 8) + 1;
  int64_t place = from >> 16, k = from & 65535, last = keys->len - 8, first = place, found;
  if (place >= last) { place = 0; k = 0; first = 0; }
  for (;;) {
    if (last <= 0) break;
    int64_t n = (unsigned char)keys->data[place];
    bool same = w_json_is(keys->data + place + 1, b, i, n);
    place += n + 1;
    if (same) {
      found = k;
      i += n;
      if (*want == -2) { *at = i; return found; }
      *want = place << 16 | (k + 1);
      goto value;
    }
    k++;
    if (place >= last) { place = 0; k = 0; }
    if (place == first) break;
  }
  if (*want == -2) goto odd;
  if (*want < 0) *want = 0;
  {
    int64_t end = w_json_plain(b->data, i, b->len);
    if (end >= b->len || b->data[end] != '"') goto odd;
    found = w_json_name(b->data + i, end - i, b->len - i);
    i = end + 1;
  }
value:
  next = w_json_next(b, i);
  if ((next & 255) != ':') goto odd;
  *at = w_json_next(b, (next >> 8) + 1);
  return found;
odd:
  *at = -1;
  return W_JSON_ODD;
}

/* Where the string that goes on at i ends, after its closing quote, or 0
   where it has none or this can't tell whether it is right. A `name` is also
   not told when it could be written in another way with only such escapes. */
static int64_t w_json_pass_string(WStr *b, int64_t i, bool name) {
  const char *s = b->data;
  for (;;) {
    i = w_json_plain(s, i, b->len);
    if (i >= b->len || (unsigned char)s[i] < 32) return 0;
    if (s[i] == '"') return i + 1;
    char c = s[i + 1];
    if (c == 'u') {
      int u = !name && i + 6 <= b->len ? w_json_hex4(s + i + 2) : -1;
      if (u < 0 || (u >= 0xd800 && u < 0xe000)) return 0;
      i += 6;
    } else if (c == '"' || c == '\\' || c == 'n' || c == 't' || c == 'r' || c == 'b' || c == 'f' || (c == '/' && !name)) i += 2;
    else return 0;
  }
}

typedef struct { int64_t names[128]; int used, depth; } WJsonPass;
static int64_t w_json_pass_value(WStr *b, int64_t next, WJsonPass *p) {
  int64_t i = next >> 8;
  switch (next & 255) {
    case '"': return w_json_pass_string(b, i + 1, false);
    case 't': return i + 4 <= b->len && !memcmp(b->data + i, "true", 4) ? i + 4 : 0;
    case 'f': return i + 5 <= b->len && !memcmp(b->data + i, "false", 5) ? i + 5 : 0;
    case 'n': return i + 4 <= b->len && !memcmp(b->data + i, "null", 4) ? i + 4 : 0;
    case '[':
      next = w_json_next(b, i + 1);
      if ((next & 255) == ']') return (next >> 8) + 1;
      if (p->depth == 32) return 0;
      p->depth++;
      for (;;) {
        i = w_json_pass_value(b, next, p);
        if (!i) return 0;
        next = w_json_next(b, i);
        if ((next & 255) == ']') break;
        if ((next & 255) != ',') return 0;
        next = w_json_next(b, (next >> 8) + 1);
      }
      p->depth--;
      return (next >> 8) + 1;
    case '{': {
      next = w_json_next(b, i + 1);
      if ((next & 255) == '}') return (next >> 8) + 1;
      if (p->depth == 32) return 0;
      p->depth++;
      int first = p->used;
      uint64_t marks = 0;
      for (;;) {
        if ((next & 255) != '"' || p->used == 128) return 0;
        int64_t at = (next >> 8) + 1;
        i = w_json_pass_string(b, at, true);
        if (!i) return 0;
        int64_t name = w_json_name(b->data + at, i - 1 - at, b->len - at);
        uint64_t mark = 1ull << (name >> 40 & 63) | 1ull << (name >> 50 & 63);
        if ((marks & mark) == mark) for (int k = first; k < p->used; k++) if (p->names[k] == name) return 0;
        marks |= mark;
        p->names[p->used++] = name;
        next = w_json_next(b, i);
        if ((next & 255) != ':') return 0;
        i = w_json_pass_value(b, w_json_next(b, (next >> 8) + 1), p);
        if (!i) return 0;
        next = w_json_next(b, i);
        if ((next & 255) == '}') break;
        if ((next & 255) != ',') return 0;
        next = w_json_next(b, (next >> 8) + 1);
      }
      p->used = first;
      p->depth--;
      return (next >> 8) + 1;
    }
    default: {
      int64_t n;
      double x;
      return w_json_number(&n, &x, b, i) >> 1;
    }
  }
}
/* Where the value that `next` says starts ends, or 0 where it is wrong, or
   deeper or larger than is looked at here: then the module reads it. */
W_RT int64_t w_json_pass(WStr *b, int64_t next) {
  WJsonPass p;
  p.used = p.depth = 0;
  return next < 0 ? 0 : w_json_pass_value(b, next, &p);
}

/* The object at *at looked through for its member `keys`, a single name: 0,
   with *at what w_json_next gives for that member's value, and *want 0 where
   it is the first one, else -1. W_JSON_ODD, and *at -1, where it is not
   there, or an object or an array is before it: passing over one at each
   level of a deep value would take the square of its length. The names before
   it are only passed, so one that is there twice is not seen here. */
static int64_t w_json_seek(int64_t *at, int64_t *want, WStr *b, WStr *keys) {
  int64_t next = *at, n = (unsigned char)keys->data[0];
  WJsonPass p;
  p.used = p.depth = 0;
  *want = 0;
  if (next < 0 || (next & 255) != '{') goto odd;
  next = w_json_next(b, (next >> 8) + 1);
  for (;;) {
    if ((next & 255) != '"') goto odd;
    int64_t i = (next >> 8) + 1;
    bool found = w_json_is(keys->data + 1, b, i, n);
    if (found) i += n;
    else {
      i = w_json_plain(b->data, i, b->len);
      if (i >= b->len || b->data[i] != '"') goto odd;
      i++;
    }
    next = w_json_next(b, i);
    if ((next & 255) != ':') goto odd;
    next = w_json_next(b, (next >> 8) + 1);
    if (found) { *at = next; return 0; }
    if ((next & 255) == '{' || (next & 255) == '[') goto odd;
    i = w_json_pass_value(b, next, &p);
    if (!i) goto odd;
    next = w_json_next(b, i);
    if ((next & 255) != ',') goto odd;
    next = w_json_next(b, (next >> 8) + 1);
    *want = -1;
  }
odd:
  *at = -1;
  return W_JSON_ODD;
}

/* ---------- HPACK's Huffman code ----------
   For the std hpack module (limen_huff_decode), as above: a text of the
   symbols whose codes have up to 10 bits, which are all but a few marks and
   what is not ASCII. NULL bytes, so an empty text, where it holds another or
   the code is wrong: the module's own reader says what it is. */
/* For each 12 bits, the symbol whose code they start with, as `length |
   symbol << 4`, or 0; and the one or two such symbols, as `length | first << 4
   | second << 12 | (symbols - 1) << 20`. */
static uint32_t w_huff_one[4096], w_huff_two[4096];
static int w_huff_ready;
static void w_huff_make(void) {
  /* the symbols by the length of their codes, which count up from the first */
  static const struct { int bits, first; const char *syms; } groups[] = {
    { 5, 0x0, "012aceiost" }, { 6, 0x14, " %-./3456789=A_bdfghlmnpru" },
    { 7, 0x5c, ":BCDEFGHIJKLMNOPQRSTUVWYjkqvwxyz" }, { 8, 0xf8, "&*,;XZ" }, { 10, 0x3f8, "!\"()?" },
  };
  for (size_t g = 0; g < sizeof groups / sizeof *groups; g++) {
    int more = 12 - groups[g].bits;
    for (int i = 0; groups[g].syms[i]; i++)
      for (int k = 0; k < 1 << more; k++)
        w_huff_one[((groups[g].first + i) << more) + k] = (uint32_t)(groups[g].bits | (unsigned char)groups[g].syms[i] << 4);
  }
  for (unsigned i = 0; i < 4096; i++) {
    uint32_t a = w_huff_one[i], n = a & 15;
    if (a) {
      uint32_t b = w_huff_one[i << n & 4095], m = b & 15;
      if (b && n + m <= 12) a = (n + m) | (a >> 4) << 4 | (b >> 4) << 12 | 1u << 20;
    }
    w_huff_two[i] = a;
  }
  __atomic_store_n(&w_huff_ready, 1, __ATOMIC_RELEASE);
}
W_RT WStr *w_huff_decode(WStr *raw, int64_t from, int64_t to) {
  static pthread_once_t once = PTHREAD_ONCE_INIT;
  if (from < 0 || to > raw->len || from >= to) return Str_new_cap(0, 0);
  if (!__atomic_load_n(&w_huff_ready, __ATOMIC_ACQUIRE)) pthread_once(&once, w_huff_make);
  const unsigned char *s = (const unsigned char *)raw->data + from, *end = (const unsigned char *)raw->data + to;
  /* the shortest codes have 5 bits, and two symbols are written at a time */
  WStr *out = Str_new_cap(0, (to - from) * 8 / 5 + 2);
  char *d = out->data;
  uint64_t acc = 0;             /* its high `bits` are not decoded yet */
  int bits = 0;
  uint32_t e;
#define w_huff_put() (d[0] = (char)(e >> 4), d[1] = (char)(e >> 12), d += 1 + (e >> 20), acc <<= e & 15, bits -= (int)(e & 15))
  while (end - s >= 8) {
    uint64_t next = 0;
    for (int i = 0; i < 8; i++) next = next << 8 | s[i];
    /* the bytes there is room for; what is there of the one after them stays,
       and is the same when it is read again */
    acc |= next >> bits;
    s += (63 - bits) >> 3;
    bits |= 56;
    for (int i = 0; i < 4; i++) {
      if (!(e = w_huff_two[acc >> 52])) goto wrong;
      w_huff_put();
    }
  }
  for (;;) {
    while (s < end && bits <= 56) { acc |= (uint64_t)*s++ << (56 - bits); bits += 8; }
    /* the last ones on their own, with ones after them */
    uint64_t ones = bits < 12 ? acc | ~(uint64_t)0 >> bits : acc;
    e = w_huff_two[ones >> 52];
    if ((int)(e & 15) > bits) e = w_huff_one[ones >> 52];
    if (!e || (int)(e & 15) > bits) break;
    w_huff_put();
  }
  /* the padding: at most 7 bits, all ones */
  if (bits > 7 || (bits && acc >> (64 - bits) != ((uint64_t)1 << bits) - 1)) {
  wrong:
    d = out->data;
  }
#undef w_huff_put
  out->len = d - out->data;
  out->data[out->len] = 0;
  return out;
}
