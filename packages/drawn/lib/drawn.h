// What the macOS and the Linux half share: the shapes as drawn.lmn writes
// them, the sheet of letters, and a renderer without a GPU for tests.
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { float rect[4], clip[4], radius, edge, blur, kind; uint32_t fill, border, uv0, uv1; } Shape;
typedef struct { float pen; uint32_t at; float left, top, wide, tall; uint32_t uv0, uv1; } Glyph;
_Static_assert(sizeof(Shape) == 64 && sizeof(Glyph) == 32, "the sizes drawn.lmn has");

// The sheet: how solid each pixel of each letter is, filled in rows. A place
// for a letter is kept by what it is a picture of.
#define SHEET 2048
static uint8_t sheet[SHEET * SHEET];
static pthread_mutex_t sheet_mu = PTHREAD_MUTEX_INITIALIZER;
static int sheet_x = 1, sheet_y = 1, sheet_row, sheet_lo = SHEET, sheet_hi;   // lo to hi: rows the GPU has not seen
typedef struct { uint64_t font; uint32_t glyph, sub; float left, top; uint16_t x, y, w, h; int used; } Slot;
static Slot *slots;
static size_t slots_n, slots_cap;

static Slot *slot_of(uint64_t font, uint32_t glyph, uint32_t sub) {
  if (slots_n * 2 >= slots_cap) {
    size_t cap = slots_cap ? slots_cap * 2 : 1024;
    Slot *to = calloc(cap, sizeof *to);
    if (!to) abort();
    for (size_t i = 0; i < slots_cap; i++) if (slots[i].used) {
      size_t h = (slots[i].font * 31 + slots[i].glyph * 4 + slots[i].sub) * 0x9e3779b97f4a7c15ULL >> 20;
      while (to[h % cap].used) h++;
      to[h % cap] = slots[i];
    }
    free(slots); slots = to; slots_cap = cap;
  }
  size_t h = (font * 31 + glyph * 4 + sub) * 0x9e3779b97f4a7c15ULL >> 20;
  while (slots[h % slots_cap].used) {
    Slot *s = &slots[h % slots_cap];
    if (s->font == font && s->glyph == glyph && s->sub == sub) return s;
    h++;
  }
  Slot *s = &slots[h % slots_cap];
  s->font = font; s->glyph = glyph; s->sub = sub;
  return s;   // not used yet: the caller fills it in
}

// Room for w by h pixels, with one free around them; 0 when the sheet is full.
static int sheet_take(int w, int h, int *x, int *y) {
  if (sheet_x + w + 1 > SHEET) { sheet_x = 1; sheet_y += sheet_row + 1; sheet_row = 0; }
  if (w + 2 > SHEET || sheet_y + h + 1 > SHEET) return 0;
  *x = sheet_x; *y = sheet_y;
  sheet_x += w + 1;
  if (h > sheet_row) sheet_row = h;
  if (*y < sheet_lo) sheet_lo = *y;
  if (*y + h > sheet_hi) sheet_hi = *y + h;
  return 1;
}

// `pen` is how far along the text a letter is, `left` where that is on screen
// from the text's left end, `at` where its picture stands, and `byte` what it
// is for.
static void glyph_put(Glyph *g, const Slot *s, double pen, double left, double at, uint32_t byte, double scale) {
  g->pen = (float)pen; g->at = byte;
  // the picture stands on whole pixels when the line does
  double px = floor(at * scale * 4 + 0.5) / 4;
  g->left = (float)((floor(px) + s->left) / scale - left);
  g->top = (float)(s->top / scale);
  g->wide = (float)(s->w / scale); g->tall = (float)(s->h / scale);
  g->uv0 = s->x | (uint32_t)s->y << 16; g->uv1 = (uint32_t)(s->x + s->w) | (uint32_t)(s->y + s->h) << 16;
}
static uint32_t sub_of(double pen, double scale) { double q = floor(pen * scale * 4 + 0.5); return (uint32_t)(q - floor(q / 4) * 4); }

// ---- pictures ----

// By name, which is its place here and one more: RGBA with its colours times
// its alpha, and what the GPU has of it.
// `moves` is a picture that is filled again and again, and `fresh` one whose
// pixels the GPU has not seen since.
typedef struct { int64_t w, h; uint8_t *px; const void *gpu; int moves, fresh; } Pic;
static Pic *pics;
static int64_t pics_n;
static pthread_mutex_t pics_mu = PTHREAD_MUTEX_INITIALIZER;

static int64_t pic_add(uint8_t *px, int64_t w, int64_t h) {
  pthread_mutex_lock(&pics_mu);
  int64_t i = 0;
  while (i < pics_n && pics[i].px) i++;
  if (i == pics_n) {
    pics = realloc(pics, (size_t)++pics_n * sizeof *pics);
    if (!pics) abort();
  }
  pics[i] = (Pic){ .w = w, .h = h, .px = px };
  pthread_mutex_unlock(&pics_mu);
  return i + 1;
}

// A picture to fill, black until then: 0 when it is too large.
int64_t drawn_image_blank(int64_t w, int64_t h) {
  if (w < 1 || h < 1 || w > 8192 || h > 8192) return 0;
  uint8_t *px = calloc((size_t)(w * h), 4);
  if (!px) return 0;
  for (int64_t i = 0; i < w * h; i++) px[i * 4 + 3] = 255;
  int64_t id = pic_add(px, w, h);
  pthread_mutex_lock(&pics_mu);
  pics[id - 1].moves = 1;
  pthread_mutex_unlock(&pics_mu);
  return id;
}

// Fills one from `drawn_image_blank` with RGBA pixels, as many as it has.
int32_t drawn_image_fill(int64_t id, const uint8_t *px, int64_t len) {
  int ok = 0;
  pthread_mutex_lock(&pics_mu);
  if (id > 0 && id <= pics_n && pics[id - 1].moves && len == pics[id - 1].w * pics[id - 1].h * 4) {
    memcpy(pics[id - 1].px, px, (size_t)len);
    pics[id - 1].fresh = ok = 1;
  }
  pthread_mutex_unlock(&pics_mu);
  return ok;
}

// The mean of the pixels of `p` in a box, in pixels of it.
static void pic_mean(const Pic *p, float x0, float y0, float x1, float y1, float out[4]) {
  float all = 0, sum[4] = { 0 };
  for (int64_t y = (int64_t)fmaxf(0, floorf(y0)); y < p->h && (float)y < y1; y++) for (int64_t x = (int64_t)fmaxf(0, floorf(x0)); x < p->w && (float)x < x1; x++) {
    float in = (fminf(x1, (float)x + 1) - fmaxf(x0, (float)x)) * (fminf(y1, (float)y + 1) - fmaxf(y0, (float)y));
    for (int c = 0; c < 4; c++) sum[c] += in * p->px[(y * p->w + x) * 4 + c];
    all += in;
  }
  for (int c = 0; c < 4; c++) out[c] = all > 0 ? sum[c] / all / 255 : 0;
}

// ---- without a GPU: the same shapes into RGBA, as the shader draws them ----

static float box_far(float px, float py, float hw, float hh, float r) {
  if (r > hw) r = hw;
  if (r > hh) r = hh;
  float qx = fabsf(px) - hw + r, qy = fabsf(py) - hh + r;
  float ox = qx > 0 ? qx : 0, oy = qy > 0 ? qy : 0, in = qx > qy ? qx : qy;
  return (in < 0 ? in : 0) + sqrtf(ox * ox + oy * oy) - r;
}
static float unit(float x) { return x < 0 ? 0 : x > 1 ? 1 : x; }

void drawn_snap(const uint8_t *shapes, int64_t n, int64_t w, int64_t h, double scale, int64_t ground, uint8_t *out) {
  float *px = malloc((size_t)(w * h) * 3 * sizeof *px);
  if (!px) abort();
  for (int64_t i = 0; i < w * h; i++) for (int c = 0; c < 3; c++) px[i * 3 + c] = (float)((ground >> (16 - 8 * c)) & 255) / 255;
  pthread_mutex_lock(&sheet_mu);
  pthread_mutex_lock(&pics_mu);
  for (int64_t i = 0; i < n; i++) {
    Shape s; memcpy(&s, shapes + i * 64, 64);
    float sc = (float)scale, spread = s.kind == 2 ? s.blur * 1.5f : 0;
    float x0 = s.rect[0] * sc, y0 = s.rect[1] * sc, x1 = x0 + s.rect[2] * sc, y1 = y0 + s.rect[3] * sc;
    float cx0 = fmaxf(floorf(x0 - spread * sc), s.clip[0] * sc), cy0 = fmaxf(floorf(y0 - spread * sc), s.clip[1] * sc);
    float cx1 = fminf(ceilf(x1 + spread * sc), s.clip[2] * sc), cy1 = fminf(ceilf(y1 + spread * sc), s.clip[3] * sc);
    for (int64_t y = (int64_t)fmaxf(0, floorf(cy0)); y < h && y < cy1; y++) for (int64_t x = (int64_t)fmaxf(0, floorf(cx0)); x < w && x < cx1; x++) {
      float fx = (float)x + 0.5f, fy = (float)y + 0.5f, a = 0, b = 0;
      if (fx < cx0 || fy < cy0 || fx >= cx1 || fy >= cy1) continue;
      if (s.kind == 3) {
        if (!s.uv0 || s.uv0 > pics_n || !pics[s.uv0 - 1].px) continue;
        const Pic *q = &pics[s.uv0 - 1];
        float wide = (float)q->w * (1 - 2 * s.edge) / (x1 - x0), tall = (float)q->h * (1 - 2 * s.blur) / (y1 - y0), c4[4];
        float u = (float)q->w * s.edge + ((float)x - x0) * wide, v = (float)q->h * s.blur + ((float)y - y0) * tall;
        // larger than it is, it is blended between pixels, as the GPU does
        float more = fmaxf(0, 1 - wide) / 2, higher = fmaxf(0, 1 - tall) / 2;
        pic_mean(q, u - more, v - higher, u + wide + more, v + tall + higher, c4);
        float m = unit(0.5f - box_far(fx - (x0 + x1) / 2, fy - (y0 + y1) / 2, (x1 - x0) / 2, (y1 - y0) / 2, s.radius * sc)) * (float)(s.fill >> 24) / 255;
        float *p = px + (y * w + x) * 3;
        for (int c = 0; c < 3; c++) p[c] = p[c] * (1 - m * c4[3]) + m * c4[c];
        continue;
      }
      if (s.kind == 1) {
        int u = (int)((s.uv0 & 65535) + (fx - x0)), v = (int)((s.uv0 >> 16) + (fy - y0));
        if (u >= 0 && v >= 0 && u < SHEET && v < SHEET) a = sheet[v * SHEET + u] / 255.0f;
      } else {
        float d = box_far(fx - (x0 + x1) / 2, fy - (y0 + y1) / 2, (x1 - x0) / 2, (y1 - y0) / 2, s.radius * sc);
        if (s.kind == 2) a = 0.5f * (1 - erff(d / (s.blur * sc * 0.7f)));
        else {
          float all = unit(0.5f - d), in = s.edge > 0 ? unit(0.5f - d - s.edge * sc) : all;
          a = in; b = all - in;
        }
      }
      float fa = a * (float)(s.fill >> 24) / 255, ba = b * (float)(s.border >> 24) / 255;
      float *p = px + (y * w + x) * 3;
      for (int c = 0; c < 3; c++)
        p[c] = p[c] * (1 - fa - ba) + fa * (float)((s.fill >> (8 * c)) & 255) / 255 + ba * (float)((s.border >> (8 * c)) & 255) / 255;
    }
  }
  pthread_mutex_unlock(&pics_mu);
  pthread_mutex_unlock(&sheet_mu);
  for (int64_t i = 0; i < w * h; i++) { for (int c = 0; c < 3; c++) out[i * 4 + c] = (uint8_t)(unit(px[i * 3 + c]) * 255 + 0.5f); out[i * 4 + 3] = 255; }
  free(px);
}
