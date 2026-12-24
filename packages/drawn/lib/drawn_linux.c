// Letters without a window, for the tests: FreeType, one font, no shaping.
#include "drawn.h"
#include <ft2build.h>
#include FT_FREETYPE_H
#include FT_OUTLINE_H

static FT_Face face(int bold) {
  static FT_Library ft;
  static FT_Face f[2];
  if (!ft && FT_Init_FreeType(&ft)) abort();
  if (!f[bold]) {
    const char *dir = getenv("DRAWN_FONTS");
    char path[4096];
    snprintf(path, sizeof path, "%s/%s", dir ? dir : "/usr/share/fonts/truetype/dejavu", bold ? "DejaVuSans-Bold.ttf" : "DejaVuSans.ttf");
    if (FT_New_Face(ft, path, 0, &f[bold])) { fprintf(stderr, "drawn: no font at %s\n", path); exit(1); }
  }
  return f[bold];
}

int64_t drawn_shape(const char *text, int64_t len, double size, int64_t weight, double scale, uint8_t *out, int64_t cap, double *width, double *up, double *down) {
  pthread_mutex_lock(&sheet_mu);
  int bold = weight >= 600;
  FT_Face f = face(bold);
  FT_Set_Char_Size(f, 0, (FT_F26Dot6)(size * scale * 64), 72, 72);
  double em = size / f->units_per_EM, pen = 0;
  int64_t n = 0;
  for (int64_t i = 0; i < len;) {
    int64_t at = i;
    uint32_t c = (uint8_t)text[i++];
    int more = c >= 0xf0 ? 3 : c >= 0xe0 ? 2 : c >= 0xc0 ? 1 : 0;
    if (more) c &= 0x3f >> more;
    while (more-- > 0 && i < len) c = c << 6 | ((uint8_t)text[i++] & 63);
    uint32_t g = FT_Get_Char_Index(f, c), sub = sub_of(pen, scale);
    Slot *s = slot_of((uint64_t)(size * scale * 64) << 1 | (uint64_t)bold, g, sub);
    if (!s->used) {
      FT_Load_Glyph(f, g, FT_LOAD_NO_HINTING | FT_LOAD_NO_BITMAP);
      FT_Outline_Translate(&f->glyph->outline, (FT_Pos)sub * 16, 0);
      FT_Render_Glyph(f->glyph, FT_RENDER_MODE_NORMAL);
      FT_Bitmap *b = &f->glyph->bitmap;
      int x = 0, y = 0;
      if (b->width && sheet_take((int)b->width, (int)b->rows, &x, &y)) {
        for (unsigned r = 0; r < b->rows; r++) memcpy(sheet + ((size_t)y + r) * SHEET + x, b->buffer + (int)r * b->pitch, b->width);
        s->x = (uint16_t)x; s->y = (uint16_t)y; s->w = (uint16_t)b->width; s->h = (uint16_t)b->rows;
        s->left = (float)f->glyph->bitmap_left; s->top = (float)-f->glyph->bitmap_top;
      }
      s->used = 1; slots_n++;
    }
    if (n < cap) { Glyph o; glyph_put(&o, s, pen, (uint32_t)at, scale); memcpy(out + n * 32, &o, 32); }
    n++;
    FT_Load_Glyph(f, g, FT_LOAD_NO_SCALE);
    pen += (double)f->glyph->metrics.horiAdvance * em;
  }
  *width = pen; *up = f->ascender * em; *down = -f->descender * em;
  pthread_mutex_unlock(&sheet_mu);
  return n;
}

int32_t drawn_open(const char *title, double w, double h, void (*event)(int64_t, double, double, double)) { (void)title; (void)w; (void)h; (void)event; return 1; }
void drawn_present(const uint8_t *shapes, int64_t n, int64_t ground, int64_t more) { (void)shapes; (void)n; (void)ground; (void)more; }
double drawn_scale(void) { return 2; }
void drawn_close(void) {}
int32_t drawn_gpu_snap(const uint8_t *s, int64_t n, int64_t w, int64_t h, double scale, int64_t ground, uint8_t *out) { (void)s; (void)n; (void)w; (void)h; (void)scale; (void)ground; (void)out; return 2; }
