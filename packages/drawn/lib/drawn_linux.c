// Linux's half of drawn.lmn: an X11 window with OpenGL in it (under Wayland,
// XWayland's), what the user does in it, and letters by fontconfig, HarfBuzz
// and FreeType. Everything else is in Limen.
#define _GNU_SOURCE
// (X11 has these names too)
#define Glyph XGlyph
#define Font XFont
#include <GL/glx.h>
#include <GL/glext.h>
#include <X11/XKBlib.h>
#include <X11/Xatom.h>
#include <X11/Xresource.h>
#include <X11/Xutil.h>
#include <X11/cursorfont.h>
#include <X11/extensions/Xrandr.h>
#include <X11/keysym.h>
#undef Glyph
#undef Font
#include "drawn.h"
#include "drawn_reader.h"
#include <errno.h>
#include <fcntl.h>
#include <fontconfig/fontconfig.h>
#include <ft2build.h>
#include FT_FREETYPE_H
#include FT_MULTIPLE_MASTERS_H
#include FT_OUTLINE_H
#include <hb-ft.h>
#include <jpeglib.h>
#include <locale.h>
#include <png.h>
#include <poll.h>
#include <setjmp.h>
#include <sys/eventfd.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static double now_(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (double)t.tv_sec + (double)t.tv_nsec / 1e9; }

// ---- letters ----

// A font's file is opened when a letter needs it. The sandbox keeps the ones
// outside /usr out of reach, so those are opened before it.
typedef struct { FcPattern *of; FT_Face ft; hb_font_t *hb; int tried; uint32_t id; double size; } Font;
typedef struct { int weight, n; Font *all; FcFontSet *set; } Fonts;
typedef struct { char *path; int fd; } Held;
static Fonts sorted[10];
static Held *held;
static int held_n;
static FT_Library ft;
static uint32_t fonts_n;

// The fonts for a weight, the best first, each for what those before it have not.
static Fonts *fonts(int64_t weight) {
  int k = (int)((weight + 50) / 100);
  if (k < 1) k = 1;
  if (k > 9) k = 9;
  Fonts *f = &sorted[k];
  if (f->set) return f;
  FcPattern *p = FcPatternCreate();
  FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)"sans-serif");
  FcPatternAddInteger(p, FC_WEIGHT, FcWeightFromOpenType(k * 100));
  FcPatternAddBool(p, FC_COLOR, FcFalse);
  FcPatternAddBool(p, FC_SCALABLE, FcTrue);
  FcConfigSubstitute(NULL, p, FcMatchPattern);
  FcDefaultSubstitute(p);
  FcResult r;
  f->set = FcFontSort(NULL, p, FcTrue, NULL, &r);
  if (!f->set || !f->set->nfont) { fprintf(stderr, "drawn: no fonts on this system\n"); exit(1); }
  f->all = calloc((size_t)f->set->nfont, sizeof *f->all);
  if (!f->all) abort();
  for (int i = 0; i < f->set->nfont; i++) {
    FcBool scalable = FcTrue;
    FcPattern *q = FcFontRenderPrepare(NULL, p, f->set->fonts[i]);
    if (!q) continue;
    if (FcPatternGetBool(q, FC_SCALABLE, 0, &scalable) == FcResultMatch && !scalable) { FcPatternDestroy(q); continue; }
    f->all[f->n].of = q;
    f->all[f->n++].id = ++fonts_n;
  }
  f->weight = k;
  FcPatternDestroy(p);
  return f;
}

static void hold_fonts(void) {
  for (int w = 400; w <= 700; w += 300) {
    Fonts *f = fonts(w);
    for (int i = 0; i < f->n; i++) {
      FcChar8 *path;
      if (FcPatternGetString(f->all[i].of, FC_FILE, 0, &path) != FcResultMatch || !strncmp((char *)path, "/usr/", 5)) continue;
      int have = 0;
      for (int k = 0; k < held_n; k++) have |= !strcmp(held[k].path, (char *)path);
      int fd = have || held_n >= 64 ? -1 : open((char *)path, O_RDONLY | O_CLOEXEC);
      if (fd < 0) continue;
      held = realloc(held, (size_t)++held_n * sizeof *held);
      if (!held) abort();
      held[held_n - 1] = (Held){ strdup((char *)path), fd };
    }
  }
}

static int font_open(Font *f) {
  if (f->tried) return f->ft != NULL;
  f->tried = 1;
  FcChar8 *path, *how;
  int index = 0, fd = -1;
  if (FcPatternGetString(f->of, FC_FILE, 0, &path) != FcResultMatch) return 0;
  FcPatternGetInteger(f->of, FC_INDEX, 0, &index);
  if (!ft && FT_Init_FreeType(&ft)) abort();
  for (int k = 0; k < held_n; k++) if (!strcmp(held[k].path, (char *)path)) fd = dup(held[k].fd);
  if (fd < 0) fd = open((char *)path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return 0;
  struct stat s;
  void *all = fstat(fd, &s) ? MAP_FAILED : mmap(NULL, (size_t)s.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
  close(fd);
  if (all == MAP_FAILED) return 0;
  if (FT_New_Memory_Face(ft, all, s.st_size, index & 0x7fffffff, &f->ft)) { f->ft = NULL; munmap(all, (size_t)s.st_size); return 0; }
  // a font of all weights at once: this one's
  FT_MM_Var *v;
  if (FcPatternGetString(f->of, FC_FONT_VARIATIONS, 0, &how) == FcResultMatch && !FT_Get_MM_Var(f->ft, &v)) {
    FT_Fixed at[16];
    FT_UInt n = v->num_axis < 16 ? v->num_axis : 16;
    for (FT_UInt i = 0; i < n; i++) {
      at[i] = v->axis[i].def;
      char tag[6] = { (char)(v->axis[i].tag >> 24), (char)(v->axis[i].tag >> 16), (char)(v->axis[i].tag >> 8), (char)v->axis[i].tag, '=', 0 };
      const char *is = strstr((char *)how, tag);
      if (is) at[i] = (FT_Fixed)(strtod(is + 5, NULL) * 65536);
    }
    FT_Set_Var_Design_Coordinates(f->ft, n, at);
    FT_Done_MM_Var(ft, v);
  }
  FT_Set_Char_Size(f->ft, 0, 16 * 64, 72, 72);
  f->hb = hb_ft_font_create_referenced(f->ft);
  hb_ft_font_set_load_flags(f->hb, FT_LOAD_NO_HINTING | FT_LOAD_NO_BITMAP);
  return 1;
}
static void font_size(Font *f, double px) {
  if (f->size == px) return;
  f->size = px;
  FT_Set_Char_Size(f->ft, 0, (FT_F26Dot6)(px * 64 + 0.5), 72, 72);
  hb_ft_font_changed(f->hb);
}
static Font *font_for(Fonts *f, uint32_t c) {
  Font *first = NULL;
  for (int i = 0; i < f->n; i++) {
    FcCharSet *has;
    if (first && FcPatternGetCharSet(f->all[i].of, FC_CHARSET, 0, &has) == FcResultMatch && !FcCharSetHasChar(has, c)) continue;
    if (!font_open(&f->all[i])) continue;
    if (!first) first = &f->all[i];
    if (FT_Get_Char_Index(f->all[i].ft, c)) return &f->all[i];
  }
  if (!first) { fprintf(stderr, "drawn: no font could be read\n"); exit(1); }
  return first;
}

static uint32_t next_char(const char *s, int64_t len, int64_t *i) {
  uint32_t c = (uint8_t)s[(*i)++];
  int more = c >= 0xf0 ? 3 : c >= 0xe0 ? 2 : c >= 0xc0 ? 1 : 0;
  if (more) c &= 0x3f >> more;
  while (more-- > 0 && *i < len) c = c << 6 | ((uint8_t)s[(*i)++] & 63);
  return c;
}
// joins what is before it, so it stays in its font
static int joins(uint32_t c) {
  if (c < 0x300) return 0;
  return c == 0x200d || c == 0x200c || (c >= 0x1f3fb && c <= 0x1f3ff) || hb_unicode_general_category(hb_unicode_funcs_get_default(), c) == HB_UNICODE_GENERAL_CATEGORY_NON_SPACING_MARK;
}
// The writing a character is of; 0 for what all share.
static hb_script_t writing(uint32_t c) {
  if (c < 0x80) return (c | 32) >= 'a' && (c | 32) <= 'z' ? HB_SCRIPT_LATIN : 0;
  hb_script_t s = hb_unicode_script(hb_unicode_funcs_get_default(), c);
  return s == HB_SCRIPT_COMMON || s == HB_SCRIPT_INHERITED || s == HB_SCRIPT_UNKNOWN ? 0 : s;
}

// A letter as it is set: its font and place in it, and its offset, in pixels.
typedef struct { Font *f; uint32_t glyph, at; double wide, x, y; } Set;

// Text that is all read one way: with `weight` below 0, from right to left.
int64_t drawn_shape(const char *text, int64_t len, double size, int64_t weight, double scale, uint8_t *out, int64_t cap, double *width, double *up, double *down) {
  pthread_mutex_lock(&sheet_mu);
  static hb_buffer_t *line;
  static Set *all; static size_t all_cap;
  if (!line) line = hb_buffer_create();
  int right = weight < 0;
  Fonts *fs = fonts(right ? -weight : weight);
  double px = size * scale, pen = 0;
  size_t n = 0;
  Font *main_ = font_for(fs, ' ');
  font_size(main_, px);
  *up = (double)main_->ft->size->metrics.ascender / 64 / scale;
  *down = (double)-main_->ft->size->metrics.descender / 64 / scale;
  *width = 0;
  for (int64_t i = 0; i < len;) {
    // as far as one font and one writing go
    int64_t from = i, to;
    uint32_t c = next_char(text, len, &i);
    Font *f = font_for(fs, c);
    hb_script_t is = writing(c);
    for (to = i; i < len; to = i) {
      c = next_char(text, len, &i);
      if (joins(c)) continue;
      hb_script_t other = writing(c);
      if ((is && other && is != other) || (f != main_ && c == ' ' ? main_ : font_for(fs, c)) != f) { i = to; break; }
      if (other) is = other;
    }
    font_size(f, px);
    hb_buffer_clear_contents(line);
    hb_buffer_add_utf8(line, text, (int)len, (unsigned)from, (int)(to - from));
    hb_buffer_guess_segment_properties(line);
    hb_buffer_set_direction(line, right ? HB_DIRECTION_RTL : HB_DIRECTION_LTR);
    hb_shape(f->hb, line, NULL, 0);
    unsigned count;
    hb_glyph_info_t *g = hb_buffer_get_glyph_infos(line, &count);
    hb_glyph_position_t *p = hb_buffer_get_glyph_positions(line, &count);
    if (n + count > all_cap) { all_cap = (n + count) * 2; all = realloc(all, all_cap * sizeof *all); if (!all) abort(); }
    for (unsigned j = 0; j < count; j++) {
      // in the order they are read
      unsigned k = right ? count - 1 - j : j;
      all[n++] = (Set){ f, g[k].codepoint, g[k].cluster, (double)p[k].x_advance / 64 / scale, (double)p[k].x_offset / 64 / scale, (double)p[k].y_offset / 64 / scale };
      *width += all[n - 1].wide;
    }
  }
  for (size_t k = 0; k < n; k++) {
    Set *l = &all[k];
    Font *f = l->f;
    // where it starts on screen, and where its picture does
    double left = right ? *width - pen - l->wide : pen, at = left + l->x;
    uint32_t sub = sub_of(at, scale);
    Slot *s = slot_of((uint64_t)f->id << 32 | (uint32_t)(px * 64 + 0.5), l->glyph, sub);
    if (!s->used) {
      font_size(f, px);
      if (!FT_Load_Glyph(f->ft, l->glyph, FT_LOAD_NO_HINTING | FT_LOAD_NO_BITMAP) && f->ft->glyph->format == FT_GLYPH_FORMAT_OUTLINE) {
        FT_Outline_Translate(&f->ft->glyph->outline, (FT_Pos)sub * 16, 0);
        FT_Render_Glyph(f->ft->glyph, FT_RENDER_MODE_NORMAL);
        FT_Bitmap *b = &f->ft->glyph->bitmap;
        int x = 0, y = 0;
        if (b->width && b->pixel_mode == FT_PIXEL_MODE_GRAY && sheet_take((int)b->width, (int)b->rows, &x, &y)) {
          for (unsigned r = 0; r < b->rows; r++) memcpy(sheet + ((size_t)y + r) * SHEET + x, b->buffer + (int)r * b->pitch, b->width);
          s->x = (uint16_t)x; s->y = (uint16_t)y; s->w = (uint16_t)b->width; s->h = (uint16_t)b->rows;
          s->left = (float)f->ft->glyph->bitmap_left; s->top = (float)-f->ft->glyph->bitmap_top;
        }
      }
      s->used = 1; slots_n++;
    }
    if ((int64_t)k < cap) {
      Glyph o; glyph_put(&o, s, pen, left, at, l->at, scale);
      o.top -= (float)l->y;
      memcpy(out + k * 32, &o, 32);
    }
    pen += l->wide;
  }
  pthread_mutex_unlock(&sheet_mu);
  return (int64_t)n;
}

// ---- pictures ----

typedef struct { struct jpeg_error_mgr is; jmp_buf out; } Bad;
static void bad(j_common_ptr c) { longjmp(((Bad *)c->err)->out, 1); }
static void hush(j_common_ptr c, int level) { (void)c; (void)level; }

// The way its camera was held, 1 to 8, from the Exif part of a JPEG.
static int turned(const uint8_t *b, size_t n) {
  if (n < 14 || memcmp(b, "Exif\0\0", 6)) return 1;
  b += 6; n -= 6;
  int big = b[0] == 'M';
#define U16(i) ((uint32_t)(big ? b[i] << 8 | b[(i) + 1] : b[(i) + 1] << 8 | b[i]))
#define U32(i) (big ? U16(i) << 16 | U16((i) + 2) : U16((i) + 2) << 16 | U16(i))
  size_t at = U32(4);
  if (at > n || n - at < 2) return 1;
  uint32_t many = U16(at);
  for (at += 2; many-- && n - at >= 12; at += 12) if (U16(at) == 0x112) { uint32_t v = U16(at + 8); return v >= 1 && v <= 8 ? (int)v : 1; }
#undef U16
#undef U32
  return 1;
}

static uint8_t *jpeg(const uint8_t *data, size_t len, int64_t *w, int64_t *h, int *way) {
  struct jpeg_decompress_struct c;
  Bad e;
  uint8_t *volatile px = NULL;
  c.err = jpeg_std_error(&e.is);
  e.is.error_exit = bad;
  e.is.emit_message = hush;
  if (setjmp(e.out)) { jpeg_destroy_decompress(&c); free(px); return NULL; }
  jpeg_create_decompress(&c);
  jpeg_mem_src(&c, data, (unsigned long)len);
  jpeg_save_markers(&c, JPEG_APP0 + 1, 65535);
  jpeg_read_header(&c, TRUE);
  if ((uint64_t)c.image_width * c.image_height > 1u << 28) longjmp(e.out, 1);
  for (jpeg_saved_marker_ptr m = c.marker_list; m; m = m->next) if (m->marker == JPEG_APP0 + 1 && *way == 1) *way = turned(m->data, m->data_length);
  int cmyk = c.jpeg_color_space == JCS_CMYK || c.jpeg_color_space == JCS_YCCK;
  c.out_color_space = cmyk ? JCS_CMYK : JCS_EXT_RGBX;
  jpeg_start_decompress(&c);
  size_t row = (size_t)c.output_width * 4;
  px = malloc(row * c.output_height);
  if (!px) longjmp(e.out, 1);
  while (c.output_scanline < c.output_height) {
    uint8_t *to = px + row * c.output_scanline;
    jpeg_read_scanlines(&c, &to, 1);
    // (cameras and Photoshop write CMYK upside down)
    for (size_t i = 0; i < row; i += 4) { if (cmyk) for (int k = 0; k < 3; k++) to[i + (size_t)k] = (uint8_t)(to[i + (size_t)k] * to[i + 3] / 255); to[i + 3] = 255; }
  }
  *w = c.output_width; *h = c.output_height;
  jpeg_finish_decompress(&c);
  jpeg_destroy_decompress(&c);
  return px;
}

static uint8_t *png(const uint8_t *data, size_t len, int64_t *w, int64_t *h) {
  png_image p = { .version = PNG_IMAGE_VERSION };
  if (!png_image_begin_read_from_memory(&p, data, len)) return NULL;
  p.format = PNG_FORMAT_RGBA;
  uint8_t *px = (uint64_t)p.width * p.height > 1u << 28 ? NULL : malloc(PNG_IMAGE_SIZE(p));
  if (!px || !png_image_finish_read(&p, NULL, px, 0, NULL)) { png_image_free(&p); free(px); return NULL; }
  for (size_t i = 0; i < PNG_IMAGE_SIZE(p); i += 4) for (size_t c = 0; c < 3; c++) px[i + c] = (uint8_t)((px[i + c] * px[i + 3] + 127) / 255);
  *w = p.width; *h = p.height;
  return px;
}

int64_t drawn_image(const uint8_t *data, int64_t len, int64_t *w, int64_t *h) {
  *w = *h = 0;
  int way = 1;
  int64_t iw = 0, ih = 0;
  uint8_t *px = len > 2 && data[0] == 0xff && data[1] == 0xd8 ? jpeg(data, (size_t)len, &iw, &ih, &way) : png(data, (size_t)len, &iw, &ih);
  if (!px) return 0;
  if (way > 1) {
    int side = way >= 5;
    int64_t nw = side ? ih : iw, nh = side ? iw : ih;
    uint32_t *to = malloc((size_t)(nw * nh) * 4), *from = (uint32_t *)(void *)px;
    if (!to) { free(px); return 0; }
    for (int64_t y = 0; y < nh; y++) for (int64_t x = 0; x < nw; x++) {
      int64_t a = side ? y : x, b = side ? x : y;
      if (way == 2 || way == 3 || way == 7 || way == 8) a = iw - 1 - a;
      if (way == 3 || way == 4 || way == 6 || way == 7) b = ih - 1 - b;
      to[y * nw + x] = from[b * iw + a];
    }
    free(px); px = (uint8_t *)to; iw = nw; ih = nh;
  }
  // no larger than a graphics card takes
  while (iw > 8192 || ih > 8192) {
    int64_t nw = (iw + 1) / 2, nh = (ih + 1) / 2;
    for (int64_t y = 0; y < nh; y++) for (int64_t x = 0; x < nw; x++) for (int c = 0; c < 4; c++) {
      int64_t x1 = x * 2 + 1 < iw ? x * 2 + 1 : x * 2, y1 = y * 2 + 1 < ih ? y * 2 + 1 : y * 2;
      px[(y * nw + x) * 4 + c] = (uint8_t)((px[(y * 2 * iw + x * 2) * 4 + c] + px[(y * 2 * iw + x1) * 4 + c] + px[(y1 * iw + x * 2) * 4 + c] + px[(y1 * iw + x1) * 4 + c] + 2) / 4);
    }
    iw = nw; ih = nh;
  }
  *w = iw; *h = ih;
  return pic_add(px, iw, ih);
}

// ---- the window ----

// What the program asks for, for the window's thread to do: it has X and
// OpenGL to itself.
typedef void (*Event)(int64_t, double, double, double, const char *);
static Event tell_;
static void tell(int what, double x, double y, double z) { tell_(what, x, y, z, ""); }
static void say(int what, double x, const char *s) { tell_(what, x, 0, 0, s); }
enum { E_TICK = 0, E_POINTER, E_DOWN, E_UP, E_WHEEL, E_SIZE, E_LEFT, E_NEXT, E_BEFORE, E_CLOSE, E_TYPED, E_COMPOSED, E_GO, E_ERASE, E_ALL, E_COPY, E_CUT, E_UNDO, E_REDO, E_ENTER, E_BLINK, E_ESCAPE, E_PART, E_READING, E_CLICK, E_SHOW, E_SAY, E_BREAK, E_ARROW };

typedef struct { const uint8_t *shapes; int64_t n, w, h, ground; double scale; uint8_t *out; int done; } Shot;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cv = PTHREAD_COND_INITIALIZER;
static struct {
  int wanted, opened, failed, over;
  const char *title;
  double w, h;
  uint8_t *shapes; size_t cap; int64_t n, ground;
  int frame, tick;
  int field, on; double x, y, tall;
  char *copy;
  int cursor, bar;
  uint32_t *gone; int gone_n;
  Shot *shot;
} ask;
static int bell = -1;
static void ring(void) { uint64_t one = 1; if (bell >= 0 && write(bell, &one, 8) < 0) {} }

static Display *dpy;
static Window win;
static double scale_ = 1;
static int wide, tall_;
static Atom a_delete, a_protocols, a_ping, a_clip, a_utf8, a_targets, a_paste, a_incr, a_plain;
static int moved = 1; // the window may be elsewhere, or active or not
static XIM ims[2];    // the user's, and one that only puts accents on letters: for passwords
static XIC ics[2];
static int typing, secret, focused, composing;
static char *copied;  // what this program has put on the clipboard
static char *pasting; static size_t pasting_n; static int in_parts;

#define GLS(X) \
  X(CREATESHADER, CreateShader) X(SHADERSOURCE, ShaderSource) X(COMPILESHADER, CompileShader) X(GETSHADERIV, GetShaderiv) X(GETSHADERINFOLOG, GetShaderInfoLog) \
  X(CREATEPROGRAM, CreateProgram) X(ATTACHSHADER, AttachShader) X(LINKPROGRAM, LinkProgram) X(GETPROGRAMIV, GetProgramiv) X(USEPROGRAM, UseProgram) \
  X(GETUNIFORMLOCATION, GetUniformLocation) X(UNIFORM4F, Uniform4f) X(UNIFORM1I, Uniform1i) X(GENBUFFERS, GenBuffers) X(BINDBUFFER, BindBuffer) X(BUFFERDATA, BufferData) \
  X(GENVERTEXARRAYS, GenVertexArrays) X(BINDVERTEXARRAY, BindVertexArray) X(ENABLEVERTEXATTRIBARRAY, EnableVertexAttribArray) X(VERTEXATTRIBPOINTER, VertexAttribPointer) \
  X(VERTEXATTRIBIPOINTER, VertexAttribIPointer) X(VERTEXATTRIBDIVISOR, VertexAttribDivisor) X(DRAWARRAYSINSTANCED, DrawArraysInstanced) X(GENERATEMIPMAP, GenerateMipmap) \
  X(GENFRAMEBUFFERS, GenFramebuffers) X(BINDFRAMEBUFFER, BindFramebuffer) X(FRAMEBUFFERTEXTURE2D, FramebufferTexture2D) X(DELETEFRAMEBUFFERS, DeleteFramebuffers)
#define X(T, N) static PFNGL##T##PROC p##N;
GLS(X)
#undef X

static const char vert[] =
  "#version 330 core\n"
  "layout(location=0) in vec4 rect; layout(location=1) in vec4 cut; layout(location=2) in vec4 look; layout(location=3) in uvec4 ink;\n"
  "uniform vec4 win;\n"
  "out vec2 p, uv; flat out vec2 half_; flat out vec4 clip, how, fill, border;\n"
  "vec4 rgba(uint c) { return vec4(uvec4(c, c >> 8, c >> 16, c >> 24) & 255u) / 255.0; }\n"
  "vec2 pair(uint c) { return vec2(c & 65535u, c >> 16); }\n"
  "void main() {\n"
  "  vec2 c = vec2(gl_VertexID & 1, gl_VertexID >> 1);\n"
  "  float out_ = look.w == 1.0 ? 0.0 : look.w == 2.0 ? look.z * 1.5 : 1.0;\n"
  "  vec2 q = rect.xy - out_ + c * (rect.zw + 2.0 * out_);\n"
  "  gl_Position = vec4(q.x / win.x * 2.0 - 1.0, 1.0 - q.y / win.y * 2.0, 0.0, 1.0);\n"
  "  p = (q - rect.xy - rect.zw / 2.0) * win.z; half_ = rect.zw / 2.0 * win.z;\n"
  "  uv = look.w == 3.0 ? look.yz : mix(pair(ink.z), pair(ink.w), c) / 2048.0;\n"
  "  clip = cut * win.z; how = vec4(look.xyz * win.z, look.w); fill = rgba(ink.x); border = rgba(ink.y);\n"
  "}\n";
static const char frag[] =
  "#version 330 core\n"
  "layout(origin_upper_left) in vec4 gl_FragCoord;\n"
  "in vec2 p, uv; flat in vec2 half_; flat in vec4 clip, how, fill, border;\n"
  "uniform sampler2D sheet, pic;\n"
  "out vec4 o;\n"
  "float far(vec2 a, vec2 h, float r) { r = min(r, min(h.x, h.y)); vec2 q = abs(a) - h + r; return min(max(q.x, q.y), 0.0) + length(max(q, vec2(0.0))) - r; }\n"
  "float unit(float x) { return clamp(x, 0.0, 1.0); }\n"
  "void main() {\n"
  // (sampled before anything is thrown away: the mipmap's level needs all four pixels)
  "  vec4 seen = texture(pic, uv + (p / half_ / 2.0 + 0.5) * (1.0 - 2.0 * uv));\n"
  "  if (gl_FragCoord.x < clip.x || gl_FragCoord.y < clip.y || gl_FragCoord.x >= clip.z || gl_FragCoord.y >= clip.w) discard;\n"
  "  if (how.w == 3.0) { o = seen * unit(0.5 - far(p, half_, how.x)) * fill.a; return; }\n"
  "  float a, b = 0.0;\n"
  "  if (how.w == 1.0) a = textureLod(sheet, uv, 0.0).r;\n"
  "  else {\n"
  "    float d = far(p, half_, how.x);\n"
  "    if (how.w == 2.0) { float x = d / (how.z * 0.7), t = 1.0 / (1.0 + 0.47047 * abs(x)), e = 1.0 - t * (0.3480242 + t * (-0.0958798 + t * 0.7478556)) * exp(-x * x); a = 0.5 * (1.0 - sign(x) * e); }\n"
  "    else { float all = unit(0.5 - d); a = how.y > 0.0 ? unit(0.5 - d - how.y) : all; b = all - a; }\n"
  "  }\n"
  "  float fa = a * fill.a, ba = b * border.a;\n"
  "  o = vec4(fill.rgb * fa + border.rgb * ba, fa + ba);\n"
  "}\n";

static GLuint sheet_tex, buffer;
static GLint u_win;

static GLuint built(GLenum what, const char *text) {
  GLuint s = pCreateShader(what);
  pShaderSource(s, 1, &text, NULL);
  pCompileShader(s);
  GLint ok;
  pGetShaderiv(s, GL_COMPILE_STATUS, &ok);
  if (!ok) { char e[1024]; pGetShaderInfoLog(s, sizeof e, NULL, e); fprintf(stderr, "drawn: %s\n", e); return 0; }
  return s;
}

static int no_error(Display *d, XErrorEvent *e) { (void)d; (void)e; return 0; }

// The window, and OpenGL in it. Not shown yet.
static int gl_start(void) {
  int want[] = { GLX_DOUBLEBUFFER, True, GLX_RED_SIZE, 8, GLX_GREEN_SIZE, 8, GLX_BLUE_SIZE, 8, GLX_X_VISUAL_TYPE, GLX_TRUE_COLOR, None }, n = 0, major, minor;
  if (!glXQueryVersion(dpy, &major, &minor)) return 0;
  GLXFBConfig *all = glXChooseFBConfig(dpy, DefaultScreen(dpy), want, &n), use;
  if (!all || !n) return 0;
  use = all[0];
  // one that isn't see-through
  for (int i = n; i-- > 0;) { XVisualInfo *v = glXGetVisualFromFBConfig(dpy, all[i]); if (v && v->depth == 24) use = all[i]; if (v) XFree(v); }
  XFree(all);
  XVisualInfo *v = glXGetVisualFromFBConfig(dpy, use);
  if (!v) return 0;
  XSetWindowAttributes a = { .colormap = XCreateColormap(dpy, DefaultRootWindow(dpy), v->visual, AllocNone), .bit_gravity = NorthWestGravity,
    .event_mask = StructureNotifyMask | ExposureMask | FocusChangeMask | KeyPressMask | ButtonPressMask | ButtonReleaseMask | PointerMotionMask | LeaveWindowMask | PropertyChangeMask };
  win = XCreateWindow(dpy, DefaultRootWindow(dpy), 0, 0, (unsigned)wide, (unsigned)tall_, 0, v->depth, InputOutput, v->visual, CWColormap | CWBitGravity | CWEventMask, &a);
  XFree(v);
  PFNGLXCREATECONTEXTATTRIBSARBPROC make = (PFNGLXCREATECONTEXTATTRIBSARBPROC)glXGetProcAddressARB((const GLubyte *)"glXCreateContextAttribsARB");
  int how[] = { GLX_CONTEXT_MAJOR_VERSION_ARB, 3, GLX_CONTEXT_MINOR_VERSION_ARB, 3, GLX_CONTEXT_PROFILE_MASK_ARB, GLX_CONTEXT_CORE_PROFILE_BIT_ARB, None };
  int (*was)(Display *, XErrorEvent *) = XSetErrorHandler(no_error);
  GLXContext c = make ? make(dpy, use, NULL, True, how) : NULL;
  XSync(dpy, False);
  XSetErrorHandler(was);
  if (!c || !glXMakeCurrent(dpy, win, c)) return 0;
#define X(T, N) if (!(p##N = (PFNGL##T##PROC)glXGetProcAddressARB((const GLubyte *)"gl" #N))) return 0;
  GLS(X)
#undef X
  PFNGLXSWAPINTERVALEXTPROC every = (PFNGLXSWAPINTERVALEXTPROC)glXGetProcAddressARB((const GLubyte *)"glXSwapIntervalEXT");
  const char *can = glXQueryExtensionsString(dpy, DefaultScreen(dpy));
  if (every && can && strstr(can, "GLX_EXT_swap_control")) every(dpy, win, 1);
  GLuint vs = built(GL_VERTEX_SHADER, vert), fs = built(GL_FRAGMENT_SHADER, frag), prog = pCreateProgram();
  if (!vs || !fs) return 0;
  pAttachShader(prog, vs); pAttachShader(prog, fs);
  pLinkProgram(prog);
  GLint ok;
  pGetProgramiv(prog, GL_LINK_STATUS, &ok);
  if (!ok) return 0;
  pUseProgram(prog);
  u_win = pGetUniformLocation(prog, "win");
  pUniform1i(pGetUniformLocation(prog, "sheet"), 0);
  pUniform1i(pGetUniformLocation(prog, "pic"), 1);
  GLuint vao;
  pGenVertexArrays(1, &vao); pBindVertexArray(vao);
  pGenBuffers(1, &buffer); pBindBuffer(GL_ARRAY_BUFFER, buffer);
  for (GLuint i = 0; i < 4; i++) { pEnableVertexAttribArray(i); pVertexAttribDivisor(i, 1); }
  glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
  glPixelStorei(GL_PACK_ALIGNMENT, 1);
  glGenTextures(1, &sheet_tex);
  glBindTexture(GL_TEXTURE_2D, sheet_tex);
  glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, SHEET, SHEET, 0, GL_RED, GL_UNSIGNED_BYTE, NULL);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
  glEnable(GL_BLEND);
  glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
  return 1;
}

// The card's copy of a picture, made when it is first drawn, with smaller ones
// for when it is drawn small.
static GLuint picture(uint32_t name) {
  GLuint t = 0;
  pthread_mutex_lock(&pics_mu);
  if (name && name <= pics_n && pics[name - 1].px) {
    Pic *p = &pics[name - 1];
    t = (GLuint)(uintptr_t)p->gpu;
    if (!t) {
      glGenTextures(1, &t);
      glBindTexture(GL_TEXTURE_2D, t);
      glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, (GLsizei)p->w, (GLsizei)p->h, 0, GL_RGBA, GL_UNSIGNED_BYTE, p->px);
      // (smaller ones for every frame of a video would cost more than they give)
      if (!p->moves) pGenerateMipmap(GL_TEXTURE_2D);
      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, p->moves ? GL_LINEAR : GL_LINEAR_MIPMAP_LINEAR);
      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
      p->gpu = (const void *)(uintptr_t)t;
    } else if (p->fresh) {
      glBindTexture(GL_TEXTURE_2D, t);
      glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, (GLsizei)p->w, (GLsizei)p->h, GL_RGBA, GL_UNSIGNED_BYTE, p->px);
    }
    p->fresh = 0;
  }
  pthread_mutex_unlock(&pics_mu);
  return t;
}

void drawn_image_gone(int64_t id) {
  uint32_t t = 0;
  pthread_mutex_lock(&pics_mu);
  if (id > 0 && id <= pics_n) {
    t = (uint32_t)(uintptr_t)pics[id - 1].gpu;
    free(pics[id - 1].px);
    pics[id - 1] = (Pic){ 0 };
  }
  pthread_mutex_unlock(&pics_mu);
  if (!t) return;
  pthread_mutex_lock(&mu);
  ask.gone = realloc(ask.gone, (size_t)++ask.gone_n * sizeof *ask.gone);
  if (!ask.gone) abort();
  ask.gone[ask.gone_n - 1] = t;
  pthread_mutex_unlock(&mu);
}

static void from_(int64_t i) {
  char *at = (char *)(intptr_t)(i * 64);
  pVertexAttribPointer(0, 4, GL_FLOAT, GL_FALSE, 64, at);
  pVertexAttribPointer(1, 4, GL_FLOAT, GL_FALSE, 64, at + 16);
  pVertexAttribPointer(2, 4, GL_FLOAT, GL_FALSE, 64, at + 32);
  pVertexAttribIPointer(3, 4, GL_UNSIGNED_INT, 64, at + 48);
}

static void draw(const uint8_t *shapes, int64_t n, int64_t ground, int64_t w, int64_t h, double scale) {
  glActiveTexture(GL_TEXTURE0);
  glBindTexture(GL_TEXTURE_2D, sheet_tex);
  pthread_mutex_lock(&sheet_mu);
  if (sheet_lo < sheet_hi) {
    glTexSubImage2D(GL_TEXTURE_2D, 0, 0, sheet_lo, SHEET, sheet_hi - sheet_lo, GL_RED, GL_UNSIGNED_BYTE, sheet + (size_t)sheet_lo * SHEET);
    sheet_lo = SHEET; sheet_hi = 0;
  }
  pthread_mutex_unlock(&sheet_mu);
  glActiveTexture(GL_TEXTURE1);
  glViewport(0, 0, (GLsizei)w, (GLsizei)h);
  glClearColor((float)(ground >> 16 & 255) / 255, (float)(ground >> 8 & 255) / 255, (float)(ground & 255) / 255, 1);
  glClear(GL_COLOR_BUFFER_BIT);
  if (n <= 0) return;
  pUniform4f(u_win, (float)((double)w / scale), (float)((double)h / scale), (float)scale, 0);
  pBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)n * 64, shapes, GL_STREAM_DRAW);
  // all at once, but for the pictures: each has a texture of its own
  int64_t from = 0;
  for (int64_t i = 0; i <= n; i++) {
    Shape s = { .kind = 0 };
    if (i < n) memcpy(&s, shapes + i * 64, 64);
    if (i < n && s.kind != 3) continue;
    if (i > from) { from_(from); pDrawArraysInstanced(GL_TRIANGLE_STRIP, 0, 4, (GLsizei)(i - from)); }
    from = i + 1;
    GLuint t = i < n ? picture(s.uv0) : 0;
    if (!t) continue;
    glBindTexture(GL_TEXTURE_2D, t);
    from_(i);
    pDrawArraysInstanced(GL_TRIANGLE_STRIP, 0, 4, 1);
  }
}

static void shoot(Shot *s) {
  GLuint t, f;
  glActiveTexture(GL_TEXTURE1);
  glGenTextures(1, &t); glBindTexture(GL_TEXTURE_2D, t);
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, (GLsizei)s->w, (GLsizei)s->h, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
  pGenFramebuffers(1, &f); pBindFramebuffer(GL_FRAMEBUFFER, f);
  pFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, t, 0);
  draw(s->shapes, s->n, s->ground, s->w, s->h, s->scale);
  for (int64_t y = 0; y < s->h; y++) glReadPixels(0, (GLint)(s->h - 1 - y), (GLsizei)s->w, 1, GL_RGBA, GL_UNSIGNED_BYTE, s->out + y * s->w * 4);
  pBindFramebuffer(GL_FRAMEBUFFER, 0);
  pDeleteFramebuffers(1, &f); glDeleteTextures(1, &t);
}

// ---- typing ----

// What an input method shows of what it is composing, kept to tell all of it.
static wchar_t *preedit; static int preedit_n;
static void compose_tell(int caret) {
  char *s = malloc((size_t)preedit_n * 4 + 1), *p = s;
  if (!s) abort();
  int at = 0;
  for (int i = 0; i < preedit_n; i++) {
    if (i == caret) at = (int)(p - s);
    uint32_t c = (uint32_t)preedit[i];
    if (c < 0x80) *p++ = (char)c;
    else if (c < 0x800) { *p++ = (char)(0xc0 | c >> 6); *p++ = (char)(0x80 | (c & 63)); }
    else if (c < 0x10000) { *p++ = (char)(0xe0 | c >> 12); *p++ = (char)(0x80 | (c >> 6 & 63)); *p++ = (char)(0x80 | (c & 63)); }
    else { *p++ = (char)(0xf0 | c >> 18); *p++ = (char)(0x80 | (c >> 12 & 63)); *p++ = (char)(0x80 | (c >> 6 & 63)); *p++ = (char)(0x80 | (c & 63)); }
  }
  if (caret >= preedit_n) at = (int)(p - s);
  *p = 0;
  if (typing && (preedit_n || composing)) { composing = preedit_n > 0; say(E_COMPOSED, at, s); }
  free(s);
}
static int compose_start(XIC c, XPointer a, XPointer b) { (void)c; (void)a; (void)b; return -1; }
static void compose_done(XIC c, XPointer a, XPointer b) { (void)c; (void)a; (void)b; preedit_n = 0; compose_tell(0); }
static void compose_draw(XIC c, XPointer a, XIMPreeditDrawCallbackStruct *d) {
  (void)c; (void)a;
  int from = d->chg_first, gone = d->chg_length, len = d->text ? d->text->length : 0;
  if (from > preedit_n) from = preedit_n;
  if (from < 0) from = 0;
  if (gone < 0 || gone > preedit_n - from) gone = preedit_n - from;
  if (d->text && !d->text->string.multi_byte) { if (len) return; }   // only its colours are new
  wchar_t *in = calloc((size_t)len + 1, sizeof *in), *to = malloc((size_t)(preedit_n + len + 1) * sizeof *to);
  if (!in || !to) abort();
  if (len) {
    if (d->text->encoding_is_wchar) memcpy(in, d->text->string.wide_char, (size_t)len * sizeof *in);
    else if (mbstowcs(in, d->text->string.multi_byte, (size_t)len) == (size_t)-1) len = 0;
  }
  if (from) memcpy(to, preedit, (size_t)from * sizeof *to);
  memcpy(to + from, in, (size_t)len * sizeof *to);
  if (preedit_n > from + gone) memcpy(to + from + len, preedit + from + gone, (size_t)(preedit_n - from - gone) * sizeof *to);
  free(preedit); free(in);
  preedit = to; preedit_n += len - gone;
  compose_tell(d->caret);
}
static void compose_caret(XIC c, XPointer a, XIMPreeditCaretCallbackStruct *d) { (void)c; (void)a; if (d->direction == XIMAbsolutePosition) compose_tell(d->position); }

static XIC context(XIM im) {
  if (!im) return NULL;
  XIMStyles *all = NULL;
  XIMStyle use = 0;
  XGetIMValues(im, XNQueryInputStyle, &all, NULL);
  for (int i = 0; all && i < all->count_styles; i++) {
    XIMStyle s = all->supported_styles[i];
    if (s == (XIMPreeditCallbacks | XIMStatusNothing) || (!use && s == (XIMPreeditNothing | XIMStatusNothing))) use = s;
  }
  if (all) XFree(all);
  if (!(use & XIMPreeditCallbacks)) return XCreateIC(im, XNInputStyle, XIMPreeditNothing | XIMStatusNothing, XNClientWindow, win, XNFocusWindow, win, NULL);
  XIMCallback start = { NULL, (XIMProc)(void *)compose_start }, done = { NULL, (XIMProc)compose_done }, put = { NULL, (XIMProc)(void *)compose_draw }, caret = { NULL, (XIMProc)(void *)compose_caret };
  XVaNestedList l = XVaCreateNestedList(0, XNPreeditStartCallback, &start, XNPreeditDoneCallback, &done, XNPreeditDrawCallback, &put, XNPreeditCaretCallback, &caret, NULL);
  XIC c = XCreateIC(im, XNInputStyle, use, XNClientWindow, win, XNFocusWindow, win, XNPreeditAttributes, l, NULL);
  XFree(l);
  return c;
}
static XIC keys_to(void) { return typing ? ics[secret ? 1 : 0] : NULL; }
// The one input method that is to hear the keys does.
static void focus_keys(void) {
  XIC now = focused ? keys_to() : NULL;
  for (int i = 0; i < 2; i++) if (ics[i] && ics[i] != now) XUnsetICFocus(ics[i]);
  if (now) XSetICFocus(now);
}

static void ask_paste(Time t) {
  XDeleteProperty(dpy, win, a_paste);
  XConvertSelection(dpy, a_clip, a_utf8, a_paste, win, t);
}

// A shortcut's letter, also where the keyboard writes others.
static KeySym latin(XKeyEvent *e) {
  for (unsigned g = 0; g < 4; g++) { KeySym k = XkbKeycodeToKeysym(dpy, (KeyCode)e->keycode, (g + XkbGroupForCoreState(e->state)) % 4, 0); if (k >= 'a' && k <= 'z') return k; }
  return 0;
}

static void key(XKeyEvent *e) {
  char small[64], *s = small;
  KeySym k = 0;
  Status is = 0;
  XIC c = keys_to();
  int n = c ? Xutf8LookupString(c, e, s, sizeof small - 1, &k, &is) : 0;
  if (c && is == XBufferOverflow) { s = malloc((size_t)n + 1); if (!s) abort(); n = Xutf8LookupString(c, e, s, n, &k, &is); }
  if (c && is == XLookupNone) return;
  if (c && is == XLookupChars) k = 0;
  if (c && is == XLookupKeySym) n = 0;
  if (!c) XLookupString(e, NULL, 0, &k, NULL);
  s[n] = 0;
  int shift = (e->state & ShiftMask) != 0, ctrl = (e->state & ControlMask) != 0, alt = (e->state & Mod1Mask) != 0;
  switch (k) {
    case XK_KP_Left: k = XK_Left; break;
    case XK_KP_Right: k = XK_Right; break;
    case XK_KP_Up: k = XK_Up; break;
    case XK_KP_Down: k = XK_Down; break;
    case XK_KP_Prior: k = XK_Prior; break;
    case XK_KP_Next: k = XK_Next; break;
    case XK_KP_Home: k = XK_Home; break;
    case XK_KP_End: k = XK_End; break;
    case XK_KP_Delete: k = XK_Delete; break;
    case XK_KP_Insert: k = XK_Insert; break;
  }
  switch (k) {
    case XK_ISO_Left_Tab: tell(E_BEFORE, 0, 0, 0); break;
    case XK_Tab: case XK_KP_Tab: if (!ctrl && !alt) tell(shift ? E_BEFORE : E_NEXT, 0, 0, 0); break;
    case XK_Return: case XK_KP_Enter: tell(shift ? E_BREAK : E_ENTER, 0, 0, 0); break;
    case XK_Escape: tell(E_ESCAPE, 0, 0, 0); break;
    case XK_Left: case XK_Right: if (typing && !alt) tell(E_ARROW, ctrl, k == XK_Left, shift); break;
    // 2 is a line's start or end, 5 the text's, 3 a line up or down, and 4 a page
    case XK_Home: case XK_End: if (typing) tell(E_GO, ctrl ? 5 : 2, k == XK_Home, shift); break;
    case XK_Up: case XK_Down: if (typing) tell(E_GO, 3, k == XK_Up, shift); break;
    case XK_Prior: case XK_Next: if (typing) tell(E_GO, 4, k == XK_Prior, shift); break;
    case XK_BackSpace: if (typing) tell(E_ERASE, ctrl, 1, 0); break;
    case XK_Delete: if (typing) tell(shift ? E_CUT : E_ERASE, ctrl, 0, 0); break;
    case XK_Insert: if (typing && shift) ask_paste(e->time); else if (typing && ctrl) tell(E_COPY, 0, 0, 0); break;
    default:
      if (ctrl && !alt) {
        if (typing) switch (latin(e)) {
          case 'a': tell(E_ALL, 0, 0, 0); break;
          case 'c': tell(E_COPY, 0, 0, 0); break;
          case 'x': tell(E_CUT, 0, 0, 0); break;
          case 'v': ask_paste(e->time); break;
          case 'z': tell(shift ? E_REDO : E_UNDO, 0, 0, 0); break;
          case 'y': tell(E_REDO, 0, 0, 0); break;
        }
      } else if (n && !alt && (uint8_t)s[0] >= 32 && s[0] != 127) { composing = 0; say(E_TYPED, 0, s); }
      else if (!c && !alt && k == ' ') say(E_TYPED, 0, " ");
  }
  if (s != small) free(s);
}

// ---- the clipboard ----

static void give(XSelectionRequestEvent *q) {
  XSelectionEvent a = { .type = SelectionNotify, .display = dpy, .requestor = q->requestor, .selection = q->selection, .target = q->target, .property = None, .time = q->time };
  Atom to = q->property ? q->property : q->target;
  size_t n = copied ? strlen(copied) : 0;
  long most = XExtendedMaxRequestSize(dpy);
  if (!most) most = XMaxRequestSize(dpy);
  if (copied && q->target == a_targets) {
    Atom all[] = { a_targets, a_utf8, a_plain, XA_STRING };
    XChangeProperty(dpy, q->requestor, to, XA_ATOM, 32, PropModeReplace, (uint8_t *)all, 4);
    a.property = to;
  } else if (copied && (q->target == a_utf8 || q->target == a_plain || q->target == XA_STRING) && n < (size_t)most * 4 - 100) {
    XChangeProperty(dpy, q->requestor, to, q->target, 8, PropModeReplace, (uint8_t *)copied, (int)n);
    a.property = to;
  }
  int (*was)(Display *, XErrorEvent *) = XSetErrorHandler(no_error);
  XSendEvent(dpy, q->requestor, False, 0, (XEvent *)&a);
  XSync(dpy, False);
  XSetErrorHandler(was);
}

// Reads what was pasted, all of it or its next part; 0 when there is no more.
static size_t took(void) {
  Atom type = None; int format = 0; unsigned long n = 0, left = 0; uint8_t *b = NULL;
  if (XGetWindowProperty(dpy, win, a_paste, 0, 1 << 28, True, AnyPropertyType, &type, &format, &n, &left, &b) != Success) return 0;
  size_t got = 0;
  if (type == a_incr) { in_parts = 1; got = 1; }
  else if (format == 8 && n && pasting_n + n < 1u << 28) {
    pasting = realloc(pasting, pasting_n + n + 1);
    if (!pasting) abort();
    memcpy(pasting + pasting_n, b, n);
    pasting_n += n; pasting[pasting_n] = 0;
    got = n;
  }
  if (b) XFree(b);
  return got;
}
static void paste_end(void) {
  if (pasting_n && typing) say(E_TYPED, 0, pasting);
  free(pasting); pasting = NULL; pasting_n = 0; in_parts = 0;
}

// ---- screen readers ----

// The process in drawn_reader.c, and what waits to be sent to it.
static int reader = -1;
static uint8_t *wait_; static size_t wait_n, wait_cap;

static void to_reader(uint32_t what, const void *a, size_t an, const void *b, size_t bn) {
  if (reader < 0) return;
  uint32_t h[2] = { what, (uint32_t)(an + bn) };
  pthread_mutex_lock(&mu);
  size_t all = wait_n + sizeof h + an + bn;
  if (all > wait_cap) { wait_cap = all * 2; wait_ = realloc(wait_, wait_cap); if (!wait_) abort(); }
  memcpy(wait_ + wait_n, h, sizeof h); memcpy(wait_ + wait_n + sizeof h, a, an);
  if (bn) memcpy(wait_ + wait_n + sizeof h + an, b, bn);
  wait_n = all;
  pthread_mutex_unlock(&mu);
  ring();
}

// Sends what the line takes; whether some is left.
static int reader_send(void) {
  pthread_mutex_lock(&mu);
  size_t at = 0;
  while (reader >= 0 && at < wait_n) {
    ssize_t n = send(reader, wait_ + at, wait_n - at, MSG_NOSIGNAL | MSG_DONTWAIT);
    if (n < 0 && errno == EINTR) continue;
    if (n < 0 && errno != EAGAIN) { close(reader); reader = -1; }
    if (n <= 0) break;
    at += (size_t)n;
  }
  if (reader < 0) at = wait_n;
  memmove(wait_, wait_ + at, wait_n - at);
  wait_n -= at;
  int left = wait_n > 0;
  pthread_mutex_unlock(&mu);
  return left;
}

// What a screen reader does.
static void reader_hear(void) {
  static uint8_t *in; static size_t have, cap;
  if (cap - have < 4096) { cap = cap * 2 + 8192; in = realloc(in, cap); if (!in) abort(); }
  ssize_t n = recv(reader, in + have, cap - have - 1, MSG_DONTWAIT);
  if (n < 0 && (errno == EINTR || errno == EAGAIN)) return;
  if (n <= 0) { pthread_mutex_lock(&mu); close(reader); reader = -1; pthread_mutex_unlock(&mu); return; }
  have += (size_t)n;
  size_t at = 0;
  while (have - at >= sizeof(ReaderDid)) {
    ReaderDid d;
    memcpy(&d, in + at, sizeof d);
    if (have - at - sizeof d < d.len) break;
    char *s = (char *)in + at + sizeof d, was = s[d.len];
    s[d.len] = 0;
    switch (d.what) {
      case READER_HERE: tell(E_READING, 0, 0, 0); break;
      case READER_CLICK: tell(E_CLICK, d.x, 0, 0); break;
      case READER_SHOW: tell(E_SHOW, d.x, 0, 0); break;
      case READER_SAY: say(E_SAY, d.x, s); break;
      case READER_PART: tell(E_PART, d.x, d.y, 0); break;
      case READER_TYPED: if (typing) say(E_TYPED, 0, s); break;
      case READER_ERASE: if (typing) tell(E_ERASE, 0, 0, 0); break;
    }
    s[d.len] = was;
    at += sizeof d + d.len;
  }
  memmove(in, in + at, have - at);
  have -= at;
}

static void reader_window(void) {
  Window child;
  ReaderWindow w = { .scale = scale_, .w = wide, .h = tall_, .active = focused };
  XTranslateCoordinates(dpy, win, DefaultRootWindow(dpy), 0, 0, &w.x, &w.y, &child);
  to_reader(READER_WINDOW, &w, sizeof w, NULL, 0);
}

// ---- the loop ----

static double every_ = 1.0 / 60;
static uint8_t *last; static size_t last_cap; static int64_t last_n = -1, last_ground;   // the frame that shows
static void show(void) {
  if (last_n < 0) return;
  draw(last, last_n, last_ground, wide, tall_, scale_);
  glXSwapBuffers(dpy, win);
}

static int hear(void) {
  static int clicks; static Time clicked; static int cx, cy;
  int again = 0;
  while (XPending(dpy)) {
    XEvent e;
    XNextEvent(dpy, &e);
    if (XFilterEvent(&e, None)) continue;
    switch (e.type) {
      case ClientMessage:
        if (e.xclient.message_type != a_protocols) break;
        if ((Atom)e.xclient.data.l[0] == a_delete) tell(E_CLOSE, 0, 0, 0);
        else if ((Atom)e.xclient.data.l[0] == a_ping) {
          e.xclient.window = DefaultRootWindow(dpy);
          XSendEvent(dpy, e.xclient.window, False, SubstructureNotifyMask | SubstructureRedirectMask, &e);
        }
        break;
      case DestroyNotify: tell(E_CLOSE, 0, 0, 0); break;
      case ConfigureNotify:
        while (XCheckTypedWindowEvent(dpy, win, ConfigureNotify, &e)) {}
        moved = 1;
        if (e.xconfigure.width == wide && e.xconfigure.height == tall_) break;
        wide = e.xconfigure.width; tall_ = e.xconfigure.height;
        tell(E_SIZE, wide / scale_, tall_ / scale_, scale_);
        break;
      case Expose: again = 1; break;
      case MappingNotify: XRefreshKeyboardMapping(&e.xmapping); break;
      case FocusIn: focused = moved = 1; focus_keys(); break;
      case FocusOut: focused = 0; moved = 1; focus_keys(); break;
      case MotionNotify:
        // the last of those that wait
        while (XEventsQueued(dpy, QueuedAlready)) { XEvent n; XPeekEvent(dpy, &n); if (n.type != MotionNotify) break; XNextEvent(dpy, &e); }
        tell(E_POINTER, e.xmotion.x / scale_, e.xmotion.y / scale_, 0);
        break;
      case LeaveNotify: if (e.xcrossing.mode == NotifyNormal && !(e.xcrossing.state & Button1Mask)) tell(E_LEFT, 0, 0, 0); break;
      case ButtonPress: {
        XButtonEvent *b = &e.xbutton;
        double x = b->x / scale_, y = b->y / scale_;
        if (b->button == 4 || b->button == 5) tell(E_WHEEL, x, y, b->button == 4 ? -48 : 48);
        if (b->button != 1) break;
        if (composing) { char *s = XmbResetIC(keys_to()); if (s) XFree(s); preedit_n = 0; compose_tell(0); }
        clicks = b->time - clicked < 400 && abs(b->x - cx) < 5 * scale_ && abs(b->y - cy) < 5 * scale_ ? clicks + 1 : 1;
        clicked = b->time; cx = b->x; cy = b->y;
        tell(E_DOWN, x, y, b->state & ShiftMask ? 16 : clicks < 3 ? clicks : 3);
        break;
      }
      case ButtonRelease: if (e.xbutton.button == 1) tell(E_UP, e.xbutton.x / scale_, e.xbutton.y / scale_, 0); break;
      case KeyPress: key(&e.xkey); break;
      case SelectionRequest: give(&e.xselectionrequest); break;
      case SelectionClear: free(copied); copied = NULL; break;
      case SelectionNotify: if (e.xselection.property == a_paste) { took(); if (!in_parts) paste_end(); } break;
      case PropertyNotify: if (in_parts && e.xproperty.atom == a_paste && e.xproperty.state == PropertyNewValue && !took()) paste_end(); break;
    }
  }
  return again;
}

static int start(void) {
  XSetLocaleModifiers("");
  char *res = XResourceManagerString(dpy), *type;
  XrmValue v;
  if (res) {
    XrmInitialize();
    XrmDatabase db = XrmGetStringDatabase(res);
    if (XrmGetResource(db, "Xft.dpi", "Xft.Dpi", &type, &v) && v.addr && atof(v.addr) > 0) scale_ = fmin(4, fmax(1, atof(v.addr) / 96));
    XrmDestroyDatabase(db);
  }
  wide = (int)(ask.w * scale_); tall_ = (int)(ask.h * scale_);
  if (!gl_start()) return 0;
  int major, minor;
  if (XRRQueryExtension(dpy, &major, &minor)) {
    XRRScreenConfiguration *c = XRRGetScreenInfo(dpy, DefaultRootWindow(dpy));
    int hz = c ? XRRConfigCurrentRate(c) : 0;
    if (hz >= 30 && hz <= 1000) every_ = 1.0 / hz;
    if (c) XRRFreeScreenConfigInfo(c);
  }
#define ATOM(v, s) v = XInternAtom(dpy, s, False)
  ATOM(a_delete, "WM_DELETE_WINDOW"); ATOM(a_protocols, "WM_PROTOCOLS"); ATOM(a_ping, "_NET_WM_PING"); ATOM(a_clip, "CLIPBOARD"); ATOM(a_utf8, "UTF8_STRING");
  ATOM(a_targets, "TARGETS"); ATOM(a_paste, "DRAWN_PASTE"); ATOM(a_incr, "INCR"); ATOM(a_plain, "text/plain;charset=utf-8");
  Atom both[] = { a_delete, a_ping };
  XSetWMProtocols(dpy, win, both, 2);
  // the desktop groups windows, and finds their icon, by the program's name
  char self[4096];
  ssize_t n = readlink("/proc/self/exe", self, sizeof self - 1);
  self[n > 0 ? n : 0] = 0;
  char *base = strrchr(self, '/') ? strrchr(self, '/') + 1 : self;
  XClassHint hint = { base, base };
  Xutf8SetWMProperties(dpy, win, ask.title, ask.title, NULL, 0, NULL, NULL, &hint);
  long pid = getpid();
  XChangeProperty(dpy, win, XInternAtom(dpy, "_NET_WM_PID", False), XA_CARDINAL, 32, PropModeReplace, (uint8_t *)&pid, 1);
  for (int i = 0; i < 2; i++) ics[i] = context(ims[i]);
  XkbSetDetectableAutoRepeat(dpy, True, NULL);
  to_reader(READER_NAMES, base, strlen(base) + 1, ask.title, strlen(ask.title));
  XMapWindow(dpy, win);
  XFlush(dpy);
  return 1;
}

static void h_help(const char *n) { (void)n; exit(1); }
static void h_files(const char *(*p)(const char *, const char *)) { (void)p; }
// Before the sandbox, and before there is a second thread: what needs files or
// sockets the sandbox has not.
static void h_connect(int sandboxed) {
  (void)sandboxed;
  // (it takes nothing of the display's with it)
  if (getenv("DISPLAY")) reader = drawn_reader();
  XInitThreads();
  dpy = XOpenDisplay(NULL);
  if (!dpy) return;
  hold_fonts();
  const char *l = setlocale(LC_CTYPE, "");
  if (!l || !XSupportsLocale() || MB_CUR_MAX < 4) setlocale(LC_CTYPE, "C.UTF-8");
  XSetLocaleModifiers("");
  ims[0] = XOpenIM(dpy, NULL, NULL, NULL);
  XSetLocaleModifiers("@im=none");
  ims[1] = XOpenIM(dpy, NULL, NULL, NULL);
}

static void h_loop(void) {
  pthread_mutex_lock(&mu);
  while (!ask.wanted && !ask.over) pthread_cond_wait(&cv, &mu);
  int go = ask.wanted;
  pthread_mutex_unlock(&mu);
  if (!go) return;
  int ok = start();
  pthread_mutex_lock(&mu);
  ask.opened = 1; ask.failed = !ok;
  pthread_cond_broadcast(&cv);
  pthread_mutex_unlock(&mu);
  if (!ok) return;
  double ticked = 0, blink = 0;
  int tick = 0;
  Cursor bar = XCreateFontCursor(dpy, XC_xterm);
  for (;;) {
    int again = hear();
    if (moved && reader >= 0) reader_window();
    moved = 0;
    pthread_mutex_lock(&mu);
    if (ask.over) { pthread_mutex_unlock(&mu); break; }
    if (ask.frame) {
      // the frame that shows, and room for the next
      uint8_t *p = last; size_t c = last_cap;
      last = ask.shapes; last_cap = ask.cap; last_n = ask.n; last_ground = ask.ground;
      ask.shapes = p; ask.cap = c; ask.frame = 0;
      again = 1;
    }
    if (ask.tick) { tick = 1; ask.tick = 0; }
    int field = ask.field, on = ask.on, cursor = ask.cursor, shape = ask.bar, gone = ask.gone_n;
    double fx = ask.x, fy = ask.y, ft_ = ask.tall;
    char *copy = ask.copy;
    uint32_t *drop = ask.gone;
    Shot *shot = ask.shot;
    ask.field = ask.cursor = ask.gone_n = 0; ask.copy = NULL; ask.gone = NULL; ask.shot = NULL;
    pthread_mutex_unlock(&mu);
    if (gone) glDeleteTextures(gone, drop);
    free(drop);
    if (copy) { free(copied); copied = copy; XSetSelectionOwner(dpy, a_clip, win, CurrentTime); }
    if (cursor) { if (shape) XDefineCursor(dpy, win, bar); else XUndefineCursor(dpy, win); }
    if (field) {
      if (composing && (!on || (on == 2) != secret)) { char *s = XmbResetIC(ics[secret ? 1 : 0]); if (s) XFree(s); preedit_n = 0; composing = 0; }
      typing = on != 0; secret = on == 2;
      focus_keys();
      // the caret shows for a while after each change
      blink = typing ? now_() + 0.53 : 0;
      XPoint at = { (short)(fx * scale_), (short)((fy + ft_) * scale_) };
      XVaNestedList l = XVaCreateNestedList(0, XNSpotLocation, &at, NULL);
      if (keys_to()) XSetICValues(keys_to(), XNPreeditAttributes, l, NULL);
      XFree(l);
    }
    if (shot) { shoot(shot); pthread_mutex_lock(&mu); shot->done = 1; pthread_cond_broadcast(&cv); pthread_mutex_unlock(&mu); }
    if (again) show();
    double now = now_(), rest = 1e9;
    if (tick) {
      // one a frame of the screen, which showing waits for on most systems
      double next = ticked + every_ * 0.9;
      if (now >= next) { tick = 0; ticked = now; tell(E_TICK, now, 0, 0); }
      else rest = next - now;
    }
    if (blink) { if (now >= blink) { blink = now + 0.53; tell(E_BLINK, 0, 0, 0); } if (blink - now < rest) rest = blink - now; }
    XFlush(dpy);
    if (XEventsQueued(dpy, QueuedAlready)) continue;
    int more = reader_send();
    struct pollfd p[3] = { { ConnectionNumber(dpy), POLLIN, 0 }, { bell, POLLIN, 0 }, { reader, (short)(more ? POLLIN | POLLOUT : POLLIN), 0 } };
    struct timespec wait = { (time_t)rest, (long)((rest - floor(rest)) * 1e9) };
    if (ppoll(p, 3, rest < 1e8 ? &wait : NULL, NULL) <= 0) continue;
    if (p[1].revents) { uint64_t n; if (read(bell, &n, 8) < 0) {} }
    if (p[2].revents & ~POLLOUT) reader_hear();
  }
  XDestroyWindow(dpy, win);
  XCloseDisplay(dpy);
}
static void h_done(void) {
  pthread_mutex_lock(&mu); ask.over = 1; pthread_cond_broadcast(&cv); pthread_mutex_unlock(&mu);
  ring();
}

// Limen's tasks run on other threads once these are in place: the first one is
// the window's (limen_rt.h, WUiHooks).
typedef struct { void (*help)(const char *); void (*files)(const char *(*)(const char *, const char *)); void (*connect)(int); void (*loop)(void); void (*done)(void); } Hooks;
static const Hooks hooks = { h_help, h_files, h_connect, h_loop, h_done };
extern const Hooks *w_ui_hooks __attribute__((weak));
__attribute__((constructor)) static void drawn_hook(void) {
  if (&w_ui_hooks) { w_ui_hooks = &hooks; bell = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK); }
}

// 0 when the window is open, 1 without a display (or no --grant ui=window), 2 without OpenGL.
int32_t drawn_open(const char *title, double w, double h, Event event) {
  if (!dpy) return 1;
  pthread_mutex_lock(&mu);
  tell_ = event;
  ask.title = title; ask.w = w; ask.h = h; ask.wanted = 1;
  pthread_cond_broadcast(&cv);
  while (!ask.opened) pthread_cond_wait(&cv, &mu);
  int bad_ = ask.failed;
  pthread_mutex_unlock(&mu);
  return bad_ ? 2 : 0;
}
double drawn_scale(void) { return scale_; }

void drawn_present(const uint8_t *shapes, int64_t n, int64_t ground, int64_t more) {
  pthread_mutex_lock(&mu);
  if (n >= 0) {
    size_t bytes = (size_t)n * 64;
    if (ask.cap < bytes) { free(ask.shapes); ask.cap = bytes * 2; ask.shapes = malloc(ask.cap); if (!ask.shapes) abort(); }
    if (bytes) memcpy(ask.shapes, shapes, bytes);
    ask.n = n; ask.ground = ground; ask.frame = 1;
  }
  if (more) ask.tick = 1;
  pthread_mutex_unlock(&mu);
  ring();
}

// Which field has the keyboard, if any, and where its caret is. `on` is 2 for
// a password's, and `part` its name in the outline.
void drawn_editing(int64_t on, int64_t part, const char *text, int64_t from, int64_t to, int64_t caret, double x, double y, double tall) {
  ReaderField f = { (uint32_t)part, on != 0 && part >= 0, (int32_t)from, (int32_t)to, (int32_t)caret, (float)x, (float)y, (float)tall };
  to_reader(READER_FIELD, &f, sizeof f, text, f.on ? strlen(text) : 0);
  pthread_mutex_lock(&mu);
  ask.field = 1; ask.on = (int)on; ask.x = x; ask.y = y; ask.tall = tall;
  pthread_mutex_unlock(&mu);
  ring();
}
void drawn_copy(const char *text) {
  pthread_mutex_lock(&mu);
  free(ask.copy); ask.copy = strdup(text);
  pthread_mutex_unlock(&mu);
  ring();
}
void drawn_pointer(int64_t bar) {
  pthread_mutex_lock(&mu); ask.cursor = 1; ask.bar = bar != 0; pthread_mutex_unlock(&mu);
  ring();
}
void drawn_close(void) {}
void drawn_outline(const uint8_t *parts, int64_t len) { to_reader(READER_OUTLINE, parts, (size_t)len, NULL, 0); }

// The same frame drawn by the card into memory, RGBA: while a window is open.
int32_t drawn_gpu_snap(const uint8_t *shapes, int64_t n, int64_t w, int64_t h, double scale, int64_t ground, uint8_t *out) {
  Shot s = { shapes, n, w, h, ground, scale, out, 0 };
  pthread_mutex_lock(&mu);
  if (!ask.opened || ask.failed || ask.over) { pthread_mutex_unlock(&mu); return 2; }
  ask.shot = &s;
  ring();
  while (!s.done) pthread_cond_wait(&cv, &mu);
  pthread_mutex_unlock(&mu);
  return 0;
}
