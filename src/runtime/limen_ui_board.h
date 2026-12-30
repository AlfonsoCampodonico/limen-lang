/* The std `ui` module's canvases, the part both backends share; it is pasted
   into limen_ui_gtk.c and limen_ui_mac.m (selfhost/sources.lmn), after
   ui_event.

   What a canvas hears goes to the program as an event of the widget whose
   value is one of these kinds, its text the rest: places and distances in
   thousandths of a point, and the keys held as one number.
     1 W H  its size     2 X Y TIMES HELD  the button went down
     3 X Y  moved        4 X Y  went up    5 X Y  the other button went down
     6 X Y  the wheel    7 HELD KEY  a key, or the text it types
     8 FROM TO TEXT      the field's text, and what is selected in bytes
     9 ID   a control was pressed           10 ID   a tab is to close
     11 X Y where the pointer is, before a 6 when that is another place
     12 X Y it moved with no button down   13  it is no longer over the canvas
     14 1   the platform's style is dark, or 14 0, light again
     15     a screen reader looks for what is on it, for the first time
     16 ID  a screen reader pressed one of its parts       17 ID   went to one
   The pointer and the wheel say more than a program can draw. So of 1, 3, 6
   and 12 there is one on its way at a time, with its number as the event's
   change; what comes meanwhile is kept, the last place and the sum of the
   wheel's, until the program has drawn what came of that one (the operation
   Y). 12 and 13 are for a board that hovers alone (the operation o). */
enum { UI_SIZED = 1, UI_DOWN, UI_MOVED, UI_UP, UI_ASIDE, UI_WHEEL, UI_PRESSED, UI_EDITED, UI_CLICKED, UI_CLOSED, UI_OVER, UI_HOVERED, UI_UNHOVERED, UI_DARK, UI_LISTENED, UI_REACHED, UI_SOUGHT };
enum { UI_SHIFT = 1, UI_ALT = 2, UI_COMMAND = 4 };
typedef struct { int id; int64_t sent, heard; int sized, moved, over, hovers, hovered, inside, dark; double width, height, x, y, dx, dy, ox, oy, hx, hy; } UiBoard;

static long long ui_mil(double x) { return x > -1e9 && x < 1e9 ? (long long)(x * 1000) : 0; }
static void ui_board_say(UiBoard *b, int what, int64_t nth, double x, double y) {
  char s[64];
  snprintf(s, sizeof s, "%lld %lld", ui_mil(x), ui_mil(y));
  ui_event(b->id, nth, what, s);
}
/* all that is kept */
static void ui_board_flush(UiBoard *b) {
  if (b->sized) { b->sized = 0; ui_board_say(b, UI_SIZED, ++b->sent, b->width, b->height); }
  if (ui_mil(b->dx) || ui_mil(b->dy)) {
    double x = b->dx, y = b->dy;
    b->dx = b->dy = 0;
    if (b->over) { b->over = 0; ui_board_say(b, UI_OVER, 0, b->ox, b->oy); }
    ui_board_say(b, UI_WHEEL, ++b->sent, x, y);
  }
  if (b->moved) { b->moved = 0; ui_board_say(b, UI_MOVED, ++b->sent, b->x, b->y); }
  if (b->hovered) { b->hovered = 0; ui_board_say(b, UI_HOVERED, ++b->sent, b->hx, b->hy); }
}
static void ui_board_next(UiBoard *b) { if (b->heard >= b->sent) ui_board_flush(b); }
static void ui_board_heard(UiBoard *b, int64_t nth) { b->heard = nth; ui_board_next(b); }
static void ui_board_size(UiBoard *b, double width, double height) {
  if (width <= 0 || height <= 0 || (width == b->width && height == b->height)) return;
  b->width = width;
  b->height = height;
  b->sized = 1;
  ui_board_next(b);
}
/* before the first size, so that a program can draw by it from the start; light
   is what it takes for granted */
static void ui_board_style(UiBoard *b, int dark) {
  if (dark == b->dark) return;
  b->dark = dark;
  ui_board_flush(b);
  ui_event(b->id, 0, UI_DARK, dark ? "1" : "0");
}
static void ui_board_move(UiBoard *b, double x, double y) { b->x = x; b->y = y; b->moved = 1; ui_board_next(b); }
/* where the wheel that comes next turns */
static void ui_board_over(UiBoard *b, double x, double y) { if (x != b->ox || y != b->oy) { b->ox = x; b->oy = y; b->over = 1; } }
static void ui_board_wheel(UiBoard *b, double dx, double dy) { b->dx += dx; b->dy += dy; ui_board_next(b); }
/* the others go at once, after what came before them */
static void ui_board_down(UiBoard *b, double x, double y, int times, int held) {
  char s[96];
  ui_board_flush(b);
  snprintf(s, sizeof s, "%lld %lld %d %d", ui_mil(x), ui_mil(y), times > 1 && times % 2 == 0 ? 2 : 1, held);
  ui_event(b->id, 0, UI_DOWN, s);
}
static void ui_board_at(UiBoard *b, int what, double x, double y) { ui_board_flush(b); ui_board_say(b, what, 0, x, y); }
/* the pointer with no button down, over the drawing, or no longer */
static void ui_board_hover(UiBoard *b, double x, double y) {
  if (!b->hovers || (b->inside && x == b->hx && y == b->hy)) return;
  b->hx = x;
  b->hy = y;
  b->inside = b->hovered = 1;
  ui_board_next(b);
}
static void ui_board_unhover(UiBoard *b) {
  if (!b->inside) return;
  b->inside = b->hovered = 0;
  ui_board_flush(b);
  ui_event(b->id, 0, UI_UNHOVERED, "");
}
static void ui_board_hovers(UiBoard *b, int on) { b->hovers = on; if (!on) b->inside = b->hovered = 0; }
static void ui_board_control(UiBoard *b, int what, int which) {
  char s[24];
  ui_board_flush(b);
  snprintf(s, sizeof s, "%d", which);
  ui_event(b->id, 0, what, s);
}
/* The controls come as so many texts each: its id, x, y, width, height, style
   (p, m, q, t or f), text, icon, 1 when on, 2 when off and 4 for both text
   and icon, and hint. */
#define UI_CONTROL 10
/* What a screen reader finds on it: its id, x, y, width, height, what it is
   (p text, h heading, l link, b button, t box to tick, f field, i picture),
   text, and what it holds: a field's text, or 1 for a box that is ticked. */
#define UI_SPOKEN 8
/* numbers, a space, and a text */
static void ui_board_text(UiBoard *b, int what, int64_t seq, long long one, long long two, const char *text) {
  size_t n = strlen(text) + 64;
  char *s = malloc(n);
  if (!s) abort();
  if (what == UI_EDITED) snprintf(s, n, "%lld %lld %s", one, two, text);
  else snprintf(s, n, "%lld %s", one, text);
  ui_board_flush(b);
  ui_event(b->id, seq, what, s);
  free(s);
}
#ifdef __OBJC__
/* How far into a text so many bytes of its UTF-8 are, and the other way. */
static NSUInteger ui_units(NSString *s, NSInteger bytes) {
  NSUInteger i = 0;
  while (i < s.length && bytes > 0) {
    unichar c = [s characterAtIndex:i];
    BOOL pair = CFStringIsSurrogateHighCharacter(c) && i + 1 < s.length;
    bytes -= c < 0x80 ? 1 : c < 0x800 ? 2 : pair ? 4 : 3;
    i += pair ? 2 : 1;
  }
  return i;
}
static long long ui_bytes(NSString *s, NSUInteger units) {
  long long n = 0;
  for (NSUInteger i = 0; i < units && i < s.length; i++) {
    unichar c = [s characterAtIndex:i];
    BOOL pair = CFStringIsSurrogateHighCharacter(c) && i + 1 < s.length;
    n += c < 0x80 ? 1 : c < 0x800 ? 2 : pair ? 4 : 3;
    if (pair) i++;
  }
  return n;
}
/* What of `old` is not in `new`, whose part in its place is *with. */
static NSRange ui_differs(NSString *old, NSString *new, NSRange *with) {
  NSUInteger a = old.length, z = new.length, head = 0, tail = 0;
  while (head < a && head < z && [old characterAtIndex:head] == [new characterAtIndex:head]) head++;
  if (head && CFStringIsSurrogateHighCharacter([old characterAtIndex:head - 1])) head--;
  while (tail < a - head && tail < z - head && [old characterAtIndex:a - 1 - tail] == [new characterAtIndex:z - 1 - tail]) tail++;
  if (tail && CFStringIsSurrogateLowCharacter([old characterAtIndex:a - tail])) tail--;
  *with = NSMakeRange(head, z - head - tail);
  return NSMakeRange(head, a - head - tail);
}
/* An editor's text and what is selected in it, for the program; `texts` is
   how many texts it has had. */
static void ui_wrote(int ident, int64_t seq, int texts, NSString *s, NSRange at) {
  ui_event(ident, seq, texts, [NSString stringWithFormat:@"%lld %lld %@", ui_bytes(s, at.location), ui_bytes(s, NSMaxRange(at)), s].UTF8String);
}
#endif
