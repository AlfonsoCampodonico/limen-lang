/* The std `ui` module's styled text, the part the backends share; it is
   pasted into each (selfhost/sources.lmn), after limen_ui_draw.h.

   How the text of an editor looks arrives as text, with a space after each
   number: the size of its letters and how wide its lines are, each 0 for the
   platform's; how many looks there are, and each:
     FROM TO COLOR SIZE FLAGS GROUND SHOWN    in bytes; SIZE is how many times
                               the editor's; FLAGS are 1 for bold, 2 for
                               italic, 4 for struck out and 8 for one that a
                               press on it is told of, added up; GROUND is a
                               COLOR, none when there is 0 of it
   where SHOWN is 0 for the text itself, 1 for nothing, and 2 for a picture
   in its place, followed by W H DROP len BYTES, DROP being how far under the
   line it goes; then how many blocks, and each:
     FROM TO BEFORE AFTER INSET HANG GROUND SIDE    room over and under it and
                               before its lines, of which the first starts
                               HANG earlier; SIDE is the COLOR of a line
                               beside it;
   then len HINT, what stands there while there is no text. */
typedef struct { long long from, to; double size, w, h, drop; UiMark ink, ground; int flags, shown; const char *drawn; size_t len; } UiLook;
typedef struct { long long from, to; double before, after, inset, hang; UiMark ground, side; } UiBlock;
typedef struct { double size, measure; int looks, blocks; UiLook *look; UiBlock *block; const char *hint; size_t len; } UiPage;

static UiMark ui_page_ink(const char **p, const char *end) {
  UiMark m;
  memset(&m, 0, sizeof m);
  m.color = (int)ui_sketch_num(p, end);
  m.much = ui_sketch_num(p, end);
  return m;
}
/* `drawn` and `hint` stay in the text it is given. Those that are not one after the
   other are left out. */
static UiPage ui_page(const char *p) {
  const char *end = p + strlen(p);
  UiPage g;
  memset(&g, 0, sizeof g);
  g.size = ui_sketch_num(&p, end);
  g.measure = ui_sketch_num(&p, end);
  int n = (int)ui_sketch_num(&p, end);
  if (n < 0 || n > end - p) n = 0;
  g.look = calloc((size_t)n + 1, sizeof *g.look);
  if (!g.look) abort();
  long long was = 0;
  for (int i = 0; i < n; i++) {
    UiLook *l = &g.look[g.looks];
    memset(l, 0, sizeof *l);
    l->from = (long long)ui_sketch_num(&p, end);
    l->to = (long long)ui_sketch_num(&p, end);
    l->ink = ui_page_ink(&p, end);
    l->size = ui_sketch_num(&p, end);
    l->flags = (int)ui_sketch_num(&p, end);
    l->ground = ui_page_ink(&p, end);
    l->shown = (int)ui_sketch_num(&p, end);
    if (l->shown == 2) {
      l->w = ui_sketch_num(&p, end);
      l->h = ui_sketch_num(&p, end);
      l->drop = ui_sketch_num(&p, end);
      l->len = (size_t)ui_sketch_num(&p, end);
      if (l->len > (size_t)(end - p)) l->len = (size_t)(end - p);
      l->drawn = p;
      p = p + l->len + 1 < end ? p + l->len + 1 : end;
    }
    if (l->from < was || l->to <= l->from) continue;
    was = l->to;
    g.looks++;
  }
  n = (int)ui_sketch_num(&p, end);
  if (n < 0 || n > end - p) n = 0;
  g.block = calloc((size_t)n + 1, sizeof *g.block);
  if (!g.block) abort();
  was = 0;
  for (int i = 0; i < n; i++) {
    UiBlock *b = &g.block[g.blocks];
    memset(b, 0, sizeof *b);
    b->from = (long long)ui_sketch_num(&p, end);
    b->to = (long long)ui_sketch_num(&p, end);
    b->before = ui_sketch_num(&p, end);
    b->after = ui_sketch_num(&p, end);
    b->inset = ui_sketch_num(&p, end);
    b->hang = ui_sketch_num(&p, end);
    b->ground = ui_page_ink(&p, end);
    b->side = ui_page_ink(&p, end);
    if (b->from < was || b->to < b->from) continue;
    was = b->to;
    g.blocks++;
  }
  g.len = (size_t)ui_sketch_num(&p, end);
  if (g.len > (size_t)(end - p)) g.len = (size_t)(end - p);
  g.hint = p;
  return g;
}
static void ui_page_free(UiPage *g) { free(g->look); free(g->block); }
