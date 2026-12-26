// Linux's screen readers for drawn_linux.c: what AT-SPI, the desktop's way for
// them, asks of a program.
//
// A screen reader and the programs it reads meet on a D-Bus of their own.
// Everyone on it can read every other program's windows and press keys in
// them, so the program, which is about to enter its sandbox, must not have a
// connection to it. A process of its own has that, forked before the sandbox.
// It is told what the window shows, answers what is asked, and passes back
// only what a reader does: a click, a text put in a field, a part selected.
// It ends when the program does.
#define _GNU_SOURCE
#include "drawn_reader.h"
#include <dbus/dbus.h>
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

#define A11Y "org.a11y.atspi."
#define ROOT "/org/a11y/atspi/accessible/root"
#define WINDOW "/org/a11y/atspi/accessible/window"
#define PART "/org/a11y/atspi/accessible/part"
#define NOTHING "/org/a11y/atspi/null"

enum { P_LABEL, P_BUTTON, P_OFF, P_ON, P_ENTRY, P_PASSWORD, P_PICTURE, P_AREA };
// AT-SPI's numbers
enum { R_CHECK = 7, R_FRAME = 23, R_IMAGE = 27, R_LABEL = 29, R_PASSWORD = 40, R_BUTTON = 43, R_APP = 75, R_ENTRY = 79 };
enum { S_ACTIVE = 1, S_CHECKED = 4, S_EDITABLE = 7, S_ENABLED = 8, S_FOCUSABLE = 11, S_FOCUSED = 12, S_LINES = 17, S_RESIZABLE = 21, S_SENSITIVE = 24, S_SHOWING = 25, S_LINE = 26, S_VISIBLE = 30, S_SELECTABLE = 38, S_CHECKABLE = 41 };

typedef struct { uint32_t id, what, focused; float at[4]; char *name, *text; uint32_t *lines, lines_n; } Part;
static Part *parts; static int parts_n;
static DBusConnection *bus;
static int up;              // the program's end
static char *title, *app;
static ReaderWindow win;
#define NO_FIELD UINT32_MAX
static struct { uint32_t id; int32_t from, to, caret; float x, y, tall; } field = { .id = NO_FIELD };   // in letters
static uint8_t *field_told; static size_t field_len;   // what was told of it
static int32_t app_id;
static int asked;           // a reader is here
static char *desk_name, *desk_path;

static void *need(void *p) { if (!p) _exit(1); return p; }

// ---- to the program ----

static int send_all(int fd, const void *b, size_t n) {
  for (const char *p = b; n;) {
    ssize_t k = send(fd, p, n, MSG_NOSIGNAL);
    if (k < 0 && errno == EINTR) continue;
    if (k <= 0) return 0;
    p += k; n -= (size_t)k;
  }
  return 1;
}
static void did(int what, double x, double y, const char *s) {
  ReaderDid d = { what, (uint32_t)strlen(s), x, y };
  if (!send_all(up, &d, sizeof d) || !send_all(up, s, d.len)) _exit(0);
}
static void reading(void) { if (!asked) { asked = 1; did(READER_HERE, 0, 0, ""); } }

// ---- text ----

static int32_t letters(const char *s, size_t bytes) { int32_t n = 0; for (size_t i = 0; i < bytes && s[i]; i++) n += (s[i] & 0xc0) != 0x80; return n; }
static size_t byte_of(const char *s, int32_t letter) {
  size_t i = 0;
  while (s[i] && (letter > 0 || (s[i] & 0xc0) == 0x80)) { if ((s[i] & 0xc0) != 0x80 && letter-- <= 0) break; i++; }
  while ((s[i] & 0xc0) == 0x80) i++;
  return i;
}
static int typed_in(const Part *p) { return p->what == P_ENTRY || p->what == P_PASSWORD || p->what == P_AREA; }
static int wordy(char c) { return (c & 0x80) || (c >= '0' && c <= '9') || ((c | 32) >= 'a' && (c | 32) <= 'z') || c == '_'; }

// The letter, word, sentence, line or paragraph that byte `at` is in.
enum { T_LETTER, T_WORD, T_SENTENCE, T_LINE, T_PARAGRAPH };
static void around(const Part *p, int what, size_t at, size_t *a, size_t *b) {
  const char *s = p->text;
  size_t n = strlen(s);
  if (at > n) at = n;
  *a = *b = at;
  switch (what) {
    case T_LETTER: if (*b < n) { ++*b; while ((s[*b] & 0xc0) == 0x80) ++*b; } return;
    case T_WORD:
      // with what follows it, up to the next
      if (*a == n && n) --*a;
      while (*a > 0 && !wordy(s[*a])) --*a;
      while (*a > 0 && wordy(s[*a - 1])) --*a;
      while (*b < n && wordy(s[*b])) ++*b;
      while (*b < n && !wordy(s[*b])) ++*b;
      return;
    case T_LINE:
      if (p->lines_n) {
        *a = 0; *b = n;
        for (uint32_t i = 0; i < p->lines_n; i++) { if (p->lines[i] <= at) *a = p->lines[i]; else { *b = p->lines[i]; break; } }
        if (*a > n) *a = n;
        if (*b > n) *b = n;
        return;
      }
      if (p->what != P_AREA) { *a = 0; *b = n; return; }
      break;
    case T_SENTENCE:
      while (*a > 0 && !(s[*a - 1] == '\n' || (*a > 1 && s[*a - 1] == ' ' && strchr(".!?", s[*a - 2])))) --*a;
      while (*b < n && s[*b] != '\n' && !(*b > at && s[*b] == ' ' && strchr(".!?", s[*b - 1]))) ++*b;
      if (*b < n) ++*b;
      return;
  }
  while (*a > 0 && s[*a - 1] != '\n') --*a;
  while (*b < n && s[*b] != '\n') ++*b;
  if (*b < n) ++*b;
}

// ---- messages ----

static void put(DBusMessageIter *i, int type, const void *v) { if (!dbus_message_iter_append_basic(i, type, v)) _exit(1); }
static void put_s(DBusMessageIter *i, const char *s) { put(i, DBUS_TYPE_STRING, &s); }
static void put_i(DBusMessageIter *i, int32_t v) { put(i, DBUS_TYPE_INT32, &v); }
static void put_u(DBusMessageIter *i, uint32_t v) { put(i, DBUS_TYPE_UINT32, &v); }
static void put_b(DBusMessageIter *i, int v) { dbus_bool_t b = v != 0; put(i, DBUS_TYPE_BOOLEAN, &b); }
static void into(DBusMessageIter *i, int type, const char *of, DBusMessageIter *in) { if (!dbus_message_iter_open_container(i, type, of, in)) _exit(1); }
static void done(DBusMessageIter *i, DBusMessageIter *in) { if (!dbus_message_iter_close_container(i, in)) _exit(1); }

static const char *mine(void) { return dbus_bus_get_unique_name(bus); }
static void put_at(DBusMessageIter *i, const char *name, const char *path) {
  DBusMessageIter in;
  into(i, DBUS_TYPE_STRUCT, NULL, &in);
  put_s(&in, name); put(&in, DBUS_TYPE_OBJECT_PATH, &path);
  done(i, &in);
}
static void put_none(DBusMessageIter *i) { put_at(i, "", NOTHING); }
static void part_path(const Part *p, char out[64]) { snprintf(out, 64, "%s%u", PART, p->id); }
static void put_part(DBusMessageIter *i, const Part *p) { char s[64]; part_path(p, s); put_at(i, mine(), s); }

// "si(iv)": something happened to an object.
static void event(const char *path, const char *kind, const char *what, const char *detail, int32_t a, int32_t b, const char *text, const Part *child) {
  char face[80];
  snprintf(face, sizeof face, A11Y "Event.%s", kind);
  DBusMessage *m = need(dbus_message_new_signal(path, face, what));
  DBusMessageIter i, v, d;
  dbus_message_iter_init_append(m, &i);
  put_s(&i, detail); put_i(&i, a); put_i(&i, b);
  if (child) { into(&i, DBUS_TYPE_VARIANT, "(so)", &v); put_part(&v, child); }
  else if (text) { into(&i, DBUS_TYPE_VARIANT, "s", &v); put_s(&v, text); }
  else { into(&i, DBUS_TYPE_VARIANT, "i", &v); put_i(&v, 0); }
  done(&i, &v);
  into(&i, DBUS_TYPE_ARRAY, "{sv}", &d);
  done(&i, &d);
  dbus_connection_send(bus, m, NULL);
  dbus_message_unref(m);
}
static void state(const Part *p, const char *what, int on) { char at[64]; part_path(p, at); event(at, "Object", "StateChanged", what, on, 0, NULL, NULL); }

// ---- what a reader asks ----

static Part *part_named(uint32_t id) { for (int k = 0; k < parts_n; k++) if (parts[k].id == id) return &parts[k]; return NULL; }
static int32_t place(double v, double from) { return (int32_t)(v * win.scale + from + 0.5); }

// An object's place: on the screen, or in its window.
static void extents(const Part *p, uint32_t in, int32_t out[4]) {
  double x = in == 0 ? win.x : 0, y = in == 0 ? win.y : 0;
  if (!p) { out[0] = (int32_t)x; out[1] = (int32_t)y; out[2] = win.w; out[3] = win.h; return; }
  out[0] = place(p->at[0], x); out[1] = place(p->at[1], y);
  out[2] = place(p->at[2], 0); out[3] = place(p->at[3], 0);
}
static int holds(const int32_t e[4], int32_t x, int32_t y) { return x >= e[0] && y >= e[1] && x < e[0] + e[2] && y < e[1] + e[3]; }
static int seen(const Part *p) { int32_t e[4]; extents(p, 1, e); return e[0] < win.w && e[1] < win.h && e[0] + e[2] > 0 && e[1] + e[3] > 0; }

static uint32_t role(const Part *p) {
  static const uint32_t all[] = { R_LABEL, R_BUTTON, R_CHECK, R_CHECK, R_ENTRY, R_PASSWORD, R_IMAGE, R_ENTRY };
  return p->what < 8 ? all[p->what] : R_LABEL;
}
static const char *role_name(uint32_t r) {
  switch (r) {
    case R_CHECK: return "check box";
    case R_FRAME: return "frame";
    case R_IMAGE: return "image";
    case R_PASSWORD: return "password text";
    case R_BUTTON: return "push button";
    case R_APP: return "application";
    case R_ENTRY: return "entry";
    default: return "label";
  }
}
static int pressed(const Part *p) { return p && (p->what == P_BUTTON || p->what == P_OFF || p->what == P_ON); }

typedef struct { DBusMessage *m; const char *face, *what; Part *p; int root; DBusMessageIter in; DBusMessageIter out; } Ask;

static const char *str(Ask *a) { const char *s = ""; if (dbus_message_iter_get_arg_type(&a->in) == DBUS_TYPE_STRING) { dbus_message_iter_get_basic(&a->in, &s); dbus_message_iter_next(&a->in); } return s; }
static int32_t num(Ask *a) {
  int32_t v = 0;
  int t = dbus_message_iter_get_arg_type(&a->in);
  if (t == DBUS_TYPE_INT32 || t == DBUS_TYPE_UINT32) { dbus_message_iter_get_basic(&a->in, &v); dbus_message_iter_next(&a->in); }
  return v;
}

static const char *const *faces(const Ask *a) {
  static const char *root[] = { A11Y "Accessible", A11Y "Application", NULL };
  static const char *window[] = { A11Y "Accessible", A11Y "Component", NULL };
  static const char *press[] = { A11Y "Accessible", A11Y "Component", A11Y "Action", NULL };
  static const char *type[] = { A11Y "Accessible", A11Y "Component", A11Y "Text", A11Y "EditableText", NULL };
  return a->root ? root : !a->p ? window : pressed(a->p) ? press : typed_in(a->p) ? type : window;
}

static int accessible(Ask *a) {
  Part *p = a->p;
  DBusMessageIter in, *o = &a->out;
#define IS(s) (!strcmp(a->what, s))
  if (IS("GetChildAtIndex")) {
    int32_t i = num(a);
    if (a->root) { if (i == 0) put_at(o, mine(), WINDOW); else put_none(o); return 1; }
    if (!p && i >= 0 && i < parts_n) put_part(o, &parts[i]); else put_none(o);
  } else if (IS("GetChildren")) {
    into(o, DBUS_TYPE_ARRAY, "(so)", &in);
    if (a->root) put_at(&in, mine(), WINDOW);
    else if (!p) for (int k = 0; k < parts_n; k++) put_part(&in, &parts[k]);
    done(o, &in);
  } else if (IS("GetIndexInParent")) put_i(o, p ? (int32_t)(p - parts) : a->root ? -1 : 0);
  else if (IS("GetRelationSet")) { into(o, DBUS_TYPE_ARRAY, "(ua(so))", &in); done(o, &in); }
  else if (IS("GetRole")) put_u(o, a->root ? R_APP : p ? role(p) : R_FRAME);
  else if (IS("GetRoleName") || IS("GetLocalizedRoleName")) put_s(o, role_name(a->root ? R_APP : p ? role(p) : R_FRAME));
  else if (IS("GetState")) {
    uint64_t s = 1ull << S_ENABLED | 1ull << S_SENSITIVE | 1ull << S_VISIBLE;
    if (p) {
      if (seen(p)) s |= 1ull << S_SHOWING;
      if (p->focused) s |= 1ull << S_FOCUSED;
      if (pressed(p) || typed_in(p)) s |= 1ull << S_FOCUSABLE;
      if (typed_in(p)) s |= 1ull << S_EDITABLE | 1ull << S_SELECTABLE | 1ull << (p->what == P_AREA ? S_LINES : S_LINE);
      if (p->what == P_OFF || p->what == P_ON) s |= 1ull << S_CHECKABLE;
      if (p->what == P_ON) s |= 1ull << S_CHECKED;
    } else {
      s |= 1ull << S_SHOWING;
      if (!a->root) s |= 1ull << S_RESIZABLE | (win.active ? 1ull << S_ACTIVE : 0);
    }
    into(o, DBUS_TYPE_ARRAY, "u", &in);
    put_u(&in, (uint32_t)s); put_u(&in, (uint32_t)(s >> 32));
    done(o, &in);
  } else if (IS("GetAttributes")) { into(o, DBUS_TYPE_ARRAY, "{ss}", &in); done(o, &in); }
  else if (IS("GetApplication")) put_at(o, mine(), ROOT);
  else if (IS("GetInterfaces")) {
    into(o, DBUS_TYPE_ARRAY, "s", &in);
    for (const char *const *f = faces(a); *f; f++) put_s(&in, *f);
    done(o, &in);
  } else return 0;
  return 1;
}

static int component(Ask *a) {
  int32_t e[4];
  DBusMessageIter in, *o = &a->out;
  if (IS("GetExtents") || IS("GetPosition")) {
    extents(a->p, (uint32_t)num(a), e);
    if (IS("GetPosition")) { put_i(o, e[0]); put_i(o, e[1]); return 1; }
    into(o, DBUS_TYPE_STRUCT, NULL, &in);
    for (int k = 0; k < 4; k++) put_i(&in, e[k]);
    done(o, &in);
  } else if (IS("GetSize")) { extents(a->p, 0, e); put_i(o, e[2]); put_i(o, e[3]); }
  else if (IS("Contains") || IS("GetAccessibleAtPoint")) {
    int32_t x = num(a), y = num(a); uint32_t kind = (uint32_t)num(a);
    extents(a->p, kind, e);
    int in_it = holds(e, x, y);
    if (IS("Contains")) { put_b(o, in_it); return 1; }
    if (a->p) { if (in_it) put_part(o, a->p); else put_none(o); return 1; }
    for (int k = parts_n; k-- > 0;) { extents(&parts[k], kind, e); if (holds(e, x, y)) { put_part(o, &parts[k]); return 1; } }
    if (in_it) put_at(o, mine(), WINDOW); else put_none(o);
  } else if (IS("GetLayer")) put_u(o, a->p ? 3 : 7);   // a widget, a window
  else if (IS("GetMDIZOrder")) { int16_t z = 0; put(o, DBUS_TYPE_INT16, &z); }
  else if (IS("GetAlpha")) { double one = 1; put(o, DBUS_TYPE_DOUBLE, &one); }
  else if (IS("GrabFocus")) {
    // (a click on what is typed in only gives it the keyboard)
    int can = a->p && typed_in(a->p);
    if (can) did(READER_CLICK, a->p->id, 0, "");
    put_b(o, can);
  } else if (IS("ScrollTo") || IS("ScrollToPoint")) { if (a->p) did(READER_SHOW, a->p->id, 0, ""); put_b(o, a->p != NULL); }
  else if (IS("SetExtents") || IS("SetPosition") || IS("SetSize")) put_b(o, 0);
  else return 0;
  return 1;
}

static int action(Ask *a) {
  DBusMessageIter in, one, *o = &a->out;
  const char *name = a->p->what == P_BUTTON ? "click" : "toggle";
  int32_t i = IS("GetActions") ? 0 : num(a);
  if (IS("GetName") || IS("GetLocalizedName")) put_s(o, i == 0 ? name : "");
  else if (IS("GetDescription") || IS("GetKeyBinding")) put_s(o, "");
  else if (IS("GetActions")) {
    into(o, DBUS_TYPE_ARRAY, "(sss)", &in);
    into(&in, DBUS_TYPE_STRUCT, NULL, &one); put_s(&one, name); put_s(&one, ""); put_s(&one, ""); done(&in, &one);
    done(o, &in);
  } else if (IS("DoAction")) { if (i == 0) did(READER_CLICK, a->p->id, 0, ""); put_b(o, i == 0); }
  else return 0;
  return 1;
}

static void put_text(DBusMessageIter *o, const char *s, size_t a, size_t b) {
  char *t = need(strndup(s + a, b > a ? b - a : 0));
  put_s(o, t);
  free(t);
}
static int has_field(const Part *p) { return p->focused && field.id == p->id; }
static void select_(const Part *p, int32_t from, int32_t to) { did(READER_PART, (double)byte_of(p->text, from), (double)byte_of(p->text, to), ""); }

static int text(Ask *a) {
  Part *p = a->p;
  const char *s = p->text;
  size_t len = strlen(s);
  int32_t n = letters(s, len);
  DBusMessageIter in, *o = &a->out;
  int chosen = has_field(p) && field.from != field.to;
  if (IS("GetText")) {
    int32_t from = num(a), to = num(a);
    if (to < 0 || to > n) to = n;
    if (from < 0) from = 0;
    put_text(o, s, byte_of(s, from), byte_of(s, to));
  } else if (IS("GetStringAtOffset") || IS("GetTextAtOffset") || IS("GetTextBeforeOffset") || IS("GetTextAfterOffset")) {
    int32_t at = num(a); uint32_t kind = (uint32_t)num(a);
    // the older ones count letters, words' and sentences' and lines' starts and ends
    static const int old[] = { T_LETTER, T_WORD, T_WORD, T_SENTENCE, T_SENTENCE, T_LINE, T_LINE };
    int what = IS("GetStringAtOffset") ? (int)(kind < 5 ? kind : 0) : old[kind < 7 ? kind : 0];
    size_t from, to;
    around(p, what, byte_of(s, at < 0 ? 0 : at), &from, &to);
    if (IS("GetTextBeforeOffset")) { size_t end = from; if (from) { around(p, what, byte_of(s, letters(s, from) - 1), &from, &to); to = end; } else to = 0; }
    if (IS("GetTextAfterOffset")) { if (to < len) around(p, what, to, &from, &to); else from = to = len; }
    put_text(o, s, from, to);
    put_i(o, letters(s, from)); put_i(o, letters(s, to));
  } else if (IS("GetCharacterAtOffset")) {
    int32_t at = num(a);
    size_t b = byte_of(s, at < 0 ? 0 : at);
    uint32_t c = (uint8_t)s[b];
    int more = c >= 0xf0 ? 3 : c >= 0xe0 ? 2 : c >= 0xc0 ? 1 : 0;
    if (more) c &= 0x3f >> more;
    for (int k = 1; k <= more && s[b + (size_t)k]; k++) c = c << 6 | (s[b + (size_t)k] & 63);
    put_i(o, at >= 0 && at < n ? (int32_t)c : 0);
  } else if (IS("SetCaretOffset")) { int32_t at = num(a); if (has_field(p)) select_(p, at, at); put_b(o, has_field(p)); }
  else if (IS("GetNSelections")) put_i(o, chosen);
  else if (IS("GetSelection")) { put_i(o, chosen ? field.from : 0); put_i(o, chosen ? field.to : 0); }
  else if (IS("AddSelection") || IS("SetSelection")) {
    if (IS("SetSelection")) num(a);
    int32_t from = num(a), to = num(a);
    if (has_field(p)) select_(p, from, to);
    put_b(o, has_field(p));
  } else if (IS("RemoveSelection")) { if (chosen) select_(p, field.caret, field.caret); put_b(o, chosen); }
  else if (IS("GetCharacterExtents") || IS("GetRangeExtents")) {
    int32_t at = num(a), e[4];
    if (IS("GetRangeExtents")) num(a);
    uint32_t kind = (uint32_t)num(a);
    // the caret's place is known, and else that of all of it
    extents(p, kind, e);
    if (has_field(p) && at == field.caret) { e[0] = place(field.x, kind ? 0 : win.x); e[1] = place(field.y, kind ? 0 : win.y); e[2] = place(field.tall / 2, 0); e[3] = place(field.tall, 0); }
    for (int k = 0; k < 4; k++) put_i(o, e[k]);
  } else if (IS("GetOffsetAtPoint")) put_i(o, -1);
  else if (IS("GetAttributeValue")) put_s(o, "");
  else if (IS("GetAttributes") || IS("GetAttributeRun") || IS("GetDefaultAttributes") || IS("GetDefaultAttributeSet")) {
    into(o, DBUS_TYPE_ARRAY, "{ss}", &in); done(o, &in);
    if (IS("GetAttributes") || IS("GetAttributeRun")) { put_i(o, 0); put_i(o, n); }
  } else if (IS("ScrollSubstringTo") || IS("ScrollSubstringToPoint")) { did(READER_SHOW, p->id, 0, ""); put_b(o, 1); }
  else return 0;
  return 1;
}

static int editable(Ask *a) {
  Part *p = a->p;
  int can = 0;
  if (IS("SetTextContents")) { did(READER_SAY, p->id, 0, str(a)); can = 1; }
  else if (IS("InsertText")) {
    int32_t at = num(a);
    const char *s = str(a);
    can = has_field(p);
    if (can) { select_(p, at, at); did(READER_TYPED, 0, 0, s); }
  } else if (IS("DeleteText")) {
    int32_t from = num(a), to = num(a);
    can = has_field(p) && from != to;
    if (can) { select_(p, from, to); did(READER_ERASE, 0, 0, ""); }
  } else if (!IS("CutText") && !IS("CopyText") && !IS("PasteText")) return 0;
  if (!IS("CopyText")) put_b(&a->out, can);
  return 1;
}

// A property's value, in a variant. 0 where there is no such.
static int property(Ask *a, const char *face, const char *name, DBusMessageIter *o) {
  DBusMessageIter v;
  Part *p = a->p;
#define ASKED(f, n) (!strcmp(face, A11Y f) && !strcmp(name, n))
#define TEXT_(s) { into(o, DBUS_TYPE_VARIANT, "s", &v); put_s(&v, s); done(o, &v); return 1; }
#define NUMBER(n) { into(o, DBUS_TYPE_VARIANT, "i", &v); put_i(&v, n); done(o, &v); return 1; }
#define VERSION { into(o, DBUS_TYPE_VARIANT, "u", &v); put_u(&v, 1); done(o, &v); return 1; }
  if (!strcmp(name, "version")) VERSION
  if (ASKED("Accessible", "Name")) TEXT_(a->root ? app : p ? p->name : title)
  if (ASKED("Accessible", "Description") || ASKED("Accessible", "HelpText") || ASKED("Accessible", "AccessibleId")) TEXT_("")
  if (ASKED("Accessible", "Locale")) TEXT_("")
  if (ASKED("Accessible", "ChildCount")) NUMBER(a->root ? 1 : p ? 0 : parts_n)
  if (ASKED("Accessible", "Parent")) {
    into(o, DBUS_TYPE_VARIANT, "(so)", &v);
    if (a->root) put_at(&v, desk_name ? desk_name : "", desk_path ? desk_path : NOTHING);
    else put_at(&v, mine(), p ? WINDOW : ROOT);
    done(o, &v);
    return 1;
  }
  if (a->root) {
    if (ASKED("Application", "ToolkitName")) TEXT_("drawn")
    if (ASKED("Application", "Version") || ASKED("Application", "ToolkitVersion")) TEXT_("1")
    if (ASKED("Application", "AtspiVersion")) TEXT_("2.1")
    if (ASKED("Application", "Id")) NUMBER(app_id)
  }
  if (p && typed_in(p)) {
    if (ASKED("Text", "CharacterCount")) NUMBER(letters(p->text, strlen(p->text)))
    if (ASKED("Text", "CaretOffset")) NUMBER(has_field(p) ? field.caret : 0)
  }
  if (pressed(p) && ASKED("Action", "NActions")) NUMBER(1)
  return 0;
}
static int properties(Ask *a) {
  const char *face = str(a);
  if (IS("Get")) return property(a, face, str(a), &a->out);
  if (IS("Set")) {
    // the registry numbers its programs
    DBusMessageIter v;
    if (!a->root || strcmp(str(a), "Id") || dbus_message_iter_get_arg_type(&a->in) != DBUS_TYPE_VARIANT) return 0;
    dbus_message_iter_recurse(&a->in, &v);
    if (dbus_message_iter_get_arg_type(&v) == DBUS_TYPE_INT32) dbus_message_iter_get_basic(&v, &app_id);
    return 1;
  }
  if (!IS("GetAll")) return 0;
  static const char *all[] = { "Name", "Description", "HelpText", "AccessibleId", "Locale", "ChildCount", "Parent", "ToolkitName", "Version", "ToolkitVersion", "AtspiVersion", "Id", "CharacterCount", "CaretOffset", "NActions" };
  DBusMessageIter d, e;
  into(&a->out, DBUS_TYPE_ARRAY, "{sv}", &d);
  for (size_t k = 0; k < sizeof all / sizeof *all; k++) {
    if (!dbus_message_iter_open_container(&d, DBUS_TYPE_DICT_ENTRY, NULL, &e)) _exit(1);
    put_s(&e, all[k]);
    if (property(a, face, all[k], &e)) done(&d, &e); else dbus_message_iter_abandon_container(&d, &e);
  }
  done(&a->out, &d);
  return 1;
}

static DBusHandlerResult asks(DBusConnection *c, DBusMessage *m, void *data) {
  (void)data;
  if (dbus_message_is_signal(m, DBUS_INTERFACE_LOCAL, "Disconnected")) _exit(0);
  if (dbus_message_get_type(m) != DBUS_MESSAGE_TYPE_METHOD_CALL) return DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
  const char *path = dbus_message_get_path(m), *face = dbus_message_get_interface(m);
  if (!path || !face) return DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
  Ask it = { .m = m, .face = face, .what = dbus_message_get_member(m), .root = !strcmp(path, ROOT) }, *a = &it;
  int cache = !strcmp(path, "/org/a11y/atspi/cache"), known = it.root || cache || !strcmp(path, WINDOW);
  if (!strncmp(path, PART, strlen(PART))) known = (a->p = part_named((uint32_t)strtoul(path + strlen(PART), NULL, 10))) != NULL;
  DBusMessage *r;
  if (!known) r = need(dbus_message_new_error(m, DBUS_ERROR_UNKNOWN_OBJECT, "there is no such thing in the window"));
  else {
    // whoever asks about the window is to know what is in it
    if (!a->root && !cache) reading();
    r = need(dbus_message_new_method_return(m));
    dbus_message_iter_init(m, &it.in);
    dbus_message_iter_init_append(r, &it.out);
    int ok = 0;
#define FACE(s) (!strcmp(face, A11Y s))
    if (cache) {
      // (what is asked one by one is never old)
      DBusMessageIter in;
      if (FACE("Cache") && IS("GetItems")) { into(&it.out, DBUS_TYPE_ARRAY, "((so)(so)(so)iiassusau)", &in); done(&it.out, &in); ok = 1; }
    } else if (!strcmp(face, DBUS_INTERFACE_PROPERTIES)) ok = properties(a);
    else if (FACE("Accessible")) ok = accessible(a);
    else if (FACE("Component") && !a->root) ok = component(a);
    else if (FACE("Action") && pressed(a->p)) ok = action(a);
    else if (FACE("Text") && a->p && typed_in(a->p)) ok = text(a);
    else if (FACE("EditableText") && a->p && typed_in(a->p)) ok = editable(a);
    else if (FACE("Application") && a->root && IS("GetLocale")) { put_s(&it.out, "C"); ok = 1; }
    if (!ok) { dbus_message_unref(r); r = need(dbus_message_new_error(m, DBUS_ERROR_UNKNOWN_METHOD, "not for this one")); }
  }
  if (!dbus_message_get_no_reply(m)) dbus_connection_send(c, r, NULL);
  dbus_message_unref(r);
  return DBUS_HANDLER_RESULT_HANDLED;
}

// ---- what the program tells ----

// D-Bus takes no text that isn't one.
static char *clean(const uint8_t *b, size_t n) {
  char *s = need(malloc(n + 1));
  memcpy(s, b, n);
  s[n] = 0;
  for (size_t i = 0; i < n; i++) if (!s[i]) s[i] = '?';
  if (!dbus_validate_utf8(s, NULL)) for (size_t i = 0; i < n; i++) if (s[i] & 0x80) s[i] = '?';
  return s;
}

// A field has another text: what went, and what came in its place.
static void retext(Part *p, char *now) {
  char *was = p->text, at[64];
  p->text = now;
  if (!strcmp(was, now)) { free(was); return; }
  size_t n = strlen(was), m = strlen(now), a = 0, b = 0;
  while (a < n && a < m && was[a] == now[a]) a++;
  while (a && ((was[a] & 0xc0) == 0x80 || (now[a] & 0xc0) == 0x80)) a--;
  while (b < n - a && b < m - a && was[n - 1 - b] == now[m - 1 - b]) b++;
  while (b && (was[n - b] & 0xc0) == 0x80) b--;
  part_path(p, at);
  int32_t from = letters(now, a);
  if (n - b > a) { was[n - b] = 0; event(at, "Object", "TextChanged", "delete", from, letters(was + a, n), was + a, NULL); }
  if (m - b > a) { char *s = need(strndup(now + a, m - b - a)); event(at, "Object", "TextChanged", "insert", from, letters(s, m), s, NULL); free(s); }
  free(was);
}

static void told_field(const uint8_t *b, size_t len);
static void outline(const uint8_t *b, size_t len) {
  Part *was = parts, *now = NULL, *focus = NULL;
  int was_n = parts_n, n = 0;
  const uint8_t *p = b, *end = b + len;
  char at[64];
  while (end - p >= 40) {
    uint32_t h[3], l[3];
    Part k = { 0 };
    memcpy(h, p, 12); memcpy(k.at, p + 12, 16); memcpy(l, p + 28, 12);
    p += 40;
    if ((uint64_t)(end - p) < (uint64_t)l[0] + l[1] + (uint64_t)l[2] * 4) break;
    k.id = h[0]; k.what = h[1]; k.focused = h[2];
    k.name = clean(p, l[0]); k.text = clean(p + l[0], l[1]);
    k.lines = need(malloc((size_t)l[2] * 4 + 4)); k.lines_n = l[2];
    memcpy(k.lines, p + l[0] + l[1], (size_t)l[2] * 4);
    p += (size_t)l[0] + l[1] + (size_t)l[2] * 4;
    now = need(realloc(now, (size_t)(n + 1) * sizeof *now));
    now[n++] = k;
  }
  // what has gone, before what is new takes its place
  for (int k = was_n; k-- > 0;) {
    int stays = 0;
    for (int j = 0; j < n; j++) stays |= now[j].id == was[k].id;
    if (!stays) event(WINDOW, "Object", "ChildrenChanged", "remove", k, 0, NULL, &was[k]);
  }
  parts = now; parts_n = n;
  for (int k = 0; k < n; k++) {
    Part *q = &now[k], *o = NULL;
    for (int j = 0; j < was_n; j++) if (was[j].id == q->id) o = &was[j];
    if (q->focused && (!o || !o->focused)) focus = q;
    if (!o) { event(WINDOW, "Object", "ChildrenChanged", "add", k, 0, NULL, q); continue; }
    part_path(q, at);
    if (o->focused && !q->focused) state(q, "focused", 0);
    if (strcmp(o->name, q->name)) event(at, "Object", "PropertyChange", "accessible-name", 0, 0, q->name, NULL);
    if ((o->what == P_ON) != (q->what == P_ON)) state(q, "checked", q->what == P_ON);
    if (typed_in(q) && o->text) { char *to = q->text; q->text = o->text; o->text = NULL; retext(q, to); }
  }
  if (focus) state(focus, "focused", 1);
  if (field_told && field.id == NO_FIELD) told_field(field_told, field_len);
  for (int k = 0; k < was_n; k++) { free(was[k].name); free(was[k].text); free(was[k].lines); }
  free(was);
}

static void told_field(const uint8_t *b, size_t len) {
  ReaderField f;
  if (len < sizeof f) return;
  memcpy(&f, b, sizeof f);
  Part *p = f.on ? part_named(f.id) : NULL;
  // (one that is new, or new to the keyboard, comes with the next outline)
  if (!p || !typed_in(p) || !p->focused) { field.id = NO_FIELD; return; }
  retext(p, clean(b + sizeof f, len - sizeof f));
  int32_t from = letters(p->text, f.from), to = letters(p->text, f.to), caret = letters(p->text, f.caret);
  int same = field.id == f.id, moved = !same || caret != field.caret, chosen = same && (from != field.from || to != field.to) && (from != to || field.from != field.to);
  field.id = f.id; field.from = from; field.to = to; field.caret = caret;
  field.x = f.x; field.y = f.y; field.tall = f.tall;
  char at[64];
  part_path(p, at);
  if (moved) event(at, "Object", "TextCaretMoved", "", caret, 0, NULL, NULL);
  if (chosen) event(at, "Object", "TextSelectionChanged", "", 0, 0, NULL, NULL);
}

static DBusMessage *call(DBusConnection *c, const char *to, const char *path, const char *face, const char *what, int own) {
  DBusMessage *m = need(dbus_message_new_method_call(to, path, face, what));
  if (own) { DBusMessageIter i; dbus_message_iter_init_append(m, &i); put_at(&i, mine(), ROOT); }
  DBusMessage *r = dbus_connection_send_with_reply_and_block(c, m, 5000, NULL);
  dbus_message_unref(m);
  return r;
}

static void told_window(const uint8_t *b, size_t len) {
  int first = !win.scale, was = win.active;
  if (len < sizeof win) return;
  memcpy(&win, b, sizeof win);
  if (first) {
    // the program is there now: the registry gets to know it
    DBusMessage *r = call(bus, A11Y "Registry", ROOT, A11Y "Socket", "Embed", 1);
    DBusMessageIter i, in;
    if (!r) _exit(0);
    if (dbus_message_iter_init(r, &i) && dbus_message_iter_get_arg_type(&i) == DBUS_TYPE_STRUCT) {
      const char *n = "", *p = NOTHING;
      dbus_message_iter_recurse(&i, &in);
      if (dbus_message_iter_get_arg_type(&in) == DBUS_TYPE_STRING) { dbus_message_iter_get_basic(&in, &n); dbus_message_iter_next(&in); }
      if (dbus_message_iter_get_arg_type(&in) == DBUS_TYPE_OBJECT_PATH) dbus_message_iter_get_basic(&in, &p);
      desk_name = need(strdup(n)); desk_path = need(strdup(p));
    }
    dbus_message_unref(r);
    event(WINDOW, "Window", "Create", "", 0, 0, title, NULL);
  }
  if (win.active == was) return;
  event(WINDOW, "Window", win.active ? "Activate" : "Deactivate", "", 0, 0, title, NULL);
  event(WINDOW, "Object", "StateChanged", "active", win.active, 0, NULL, NULL);
  for (int k = 0; win.active && k < parts_n; k++) if (parts[k].focused) state(&parts[k], "focused", 1);
}

static void told(uint32_t what, const uint8_t *b, size_t len) {
  switch (what) {
    case READER_NAMES: {
      size_t n = strnlen((const char *)b, len);
      free(app); free(title);
      app = clean(b, n);
      title = clean(b + (n < len ? n + 1 : n), n < len ? len - n - 1 : 0);
      break;
    }
    case READER_WINDOW: told_window(b, len); break;
    case READER_OUTLINE: outline(b, len); break;
    case READER_FIELD:
      free(field_told);
      field_told = need(malloc(len + 1)); field_len = len;
      memcpy(field_told, b, len);
      told_field(b, len);
      break;
  }
}

// ---- the process ----

// The readers' bus: the desktop's own knows where it is.
static DBusConnection *find_bus(void) {
  const char *at = getenv("AT_SPI_BUS_ADDRESS"), *run = getenv("XDG_RUNTIME_DIR"), *desk = getenv("DBUS_SESSION_BUS_ADDRESS");
  char *where = at && *at ? strdup(at) : NULL, sock[256];
  if (!where) {
    // (without either, D-Bus would start a desktop's bus of its own)
    snprintf(sock, sizeof sock, "%s/bus", run ? run : "");
    if (!(desk && *desk) && access(sock, F_OK)) return NULL;
    DBusConnection *c = dbus_bus_get_private(DBUS_BUS_SESSION, NULL);
    if (!c) return NULL;
    dbus_connection_set_exit_on_disconnect(c, FALSE);
    DBusMessage *r = call(c, "org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus", "GetAddress", 0);
    const char *s = NULL;
    if (r && dbus_message_get_args(r, NULL, DBUS_TYPE_STRING, &s, DBUS_TYPE_INVALID) && *s) where = strdup(s);
    if (r) dbus_message_unref(r);
    dbus_connection_close(c);
    dbus_connection_unref(c);
  }
  if (!where) return NULL;
  DBusConnection *c = dbus_connection_open_private(where, NULL);
  free(where);
  if (!c || !dbus_bus_register(c, NULL)) return NULL;
  dbus_connection_set_exit_on_disconnect(c, FALSE);
  return c;
}

static void serve(void) {
  static uint8_t *in; static size_t have, room;
  bus = find_bus();
  if (!bus || !dbus_connection_add_filter(bus, asks, NULL, NULL)) _exit(0);
  app = need(strdup("")); title = need(strdup(""));
  int fd = -1;
  if (!dbus_connection_get_unix_fd(bus, &fd)) _exit(0);
  for (;;) {
    while (dbus_connection_dispatch(bus) == DBUS_DISPATCH_DATA_REMAINS) {}
    dbus_connection_flush(bus);
    struct pollfd p[2] = { { up, POLLIN, 0 }, { fd, POLLIN, 0 } };
    if (poll(p, 2, -1) < 0 && errno != EINTR) _exit(0);
    if (p[1].revents && !dbus_connection_read_write(bus, 0)) _exit(0);
    if (!p[0].revents) continue;
    if (room - have < 65536) { room = room * 2 + 65536; in = need(realloc(in, room)); }
    ssize_t n = read(up, in + have, room - have);
    if (n == 0 || (n < 0 && errno != EINTR && errno != EAGAIN)) _exit(0);
    if (n > 0) have += (size_t)n;
    size_t at = 0;
    while (have - at >= 8) {
      uint32_t h[2];
      memcpy(h, in + at, 8);
      if (have - at - 8 < h[1]) break;
      told(h[0], in + at + 8, h[1]);
      at += 8 + h[1];
    }
    memmove(in, in + at, have - at);
    have -= at;
  }
}

int drawn_reader(void) {
  const char *no = getenv("NO_AT_BRIDGE");
  int s[2];
  if ((no && *no && strcmp(no, "0")) || socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, s)) return -1;
  pid_t pid = fork();
  if (pid < 0) { close(s[0]); close(s[1]); return -1; }
  if (pid) { close(s[1]); while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {} return s[0]; }
  // (one further off, so that nobody has to wait for it to end)
  if (fork()) _exit(0);
  // nothing else of the program's
  up = dup2(s[1], 3);
  if (up != 3) _exit(1);
  close_range(4, ~0u, 0);
  prctl(PR_SET_NAME, "drawn-reader");
  // (Ctrl+C in a terminal is for the program, and it is gone with that)
  signal(SIGINT, SIG_IGN);
  serve();
  _exit(0);
}
