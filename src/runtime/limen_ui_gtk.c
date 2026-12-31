/* The std `ui` module's windows on Linux: GTK 4, under Wayland. Compiled
   only for programs that use the module (selfhost/native.lmn, ui_flags),
   apart from the program and the runtime, and linked with it.

   GTK is used on the process's first thread alone. Limen's tasks run on
   others: they call limen_ui_open and limen_ui_apply, which leave work for
   the first thread, and hear of what the user does through the callback
   that limen_ui_open was given, a channel (SPEC.md, Kept callbacks).

   An event is (widget, change, value, text): widget 0 is a window's close
   button, and value the window's number, 0 for the first; -1 says that a batch of operations is done and the next may come,
   -2 that there is no window, and why. Otherwise it is a widget's number,
   how many changes the user has made to it, and what it holds now. -3 is
   Enter in a field, value the window's number, and -4 a line of the menus:
   change is the window's number, value the line's, and its text. -5 is the
   same for the toolbar, and -6 for the sidebar, and -7, with the canvas's
   number, for its own menu, and -8 the text in the field over the sidebar,
   change being the window's number, value 1 for the one in the toolbar. -23
   asks for the colours of editor `change` again, since those that came were
   for a text that the user had changed by then. A
   canvas says more (limen_ui_board.h), and -18 and -19 are of the menus and
   buttons of a widget (limen_ui_ask.h).

   A batch is operations one after the other, each a count of fields, then
   each field's length and bytes: "3:1:N1:74:text". Widgets have numbers the
   program chose. The operations, with limen_ui_mac.m's the same:
     N id kind               a new widget
     T id change text        its text, V id change value  its value: what the user
                             changes too, a field's text and any value, is left
                             alone if they have changed it since `change`
     A id text               more text at the end
     H id text               the hint of an empty field; for an editor, that
                             it has another text from here on
     P id data               a picture: a PNG or JPEG file's bytes, as they are,
                             or a drawing's shapes (limen_ui_draw.h)
     R id at gone rows...    replace rows; a list's may be an icon, a title
                             and a note, with a unit separator between
     E id 0|1                usable, G id 0|1  takes the space left
     I parent id at          put it in a container, D parent id  destroy it
     K id change (x y width height from to face text keys...)
                             a canvas's field, or none: what is selected is in
                             bytes, face as in limen_ui_draw.h, and keys those
                             that go to the program and not to the field; what
                             the user has changed since `change` stays. For an
                             editor (e) its text and what is selected; what it
                             says has how many texts it has had as its value
     g id (x y width height)...
                             what a finger takes hold of on a canvas, and
     j id text...            the buttons over the phone's keyboard while it has
                             a field: both for iOS alone, passed over elsewhere
     J id seq (from to colour much)...
                             an editor's colours, in one text; late when the
                             user has typed since seq
     Y id nth                a canvas's events have been taken in up to that one
     U id (kind text keys state)...
                             show a canvas's menu, where it was asked for
     m id what               what to ask for: "m" its menu, "r" those of its
                             rows, "s" the buttons beside a row drawn aside,
                             which here are in the row's menu
     B win (kind icon text state)...
                             its toolbar, whole: a button each, of kind "a",
                             "m" for one of a group of which one is on ("t"),
                             or room, "-", or the field to search with, "f",
                             whose text is its hint; icon is SF Symbols' name and the
                             icon theme's, or a sign after "="; state has "u"
                             when it can be used
     S win at (icon text count)...
                             its sidebar, whole, and the place it is at; a
                             place without an icon has its last text under it,
                             after which come its buttons (std's `line`),
                             and a tab before its text is a step in
     Q win (text hint)       the field over the sidebar, or none
     b win (at (icon text)...)
                             the row at the sidebar's top to go from one list to
                             another, or none: -21 has the one pressed
     c win (text hint times (kind icon text state)...)
                             some lines to write over the sidebar, with buttons
                             as the toolbar's under them, or none: -20 has the
                             text with value -1, or a button's line and text
     q win (text times)      what the one in the toolbar holds: it has the keys
                             when times is another
     L win (at name)         the place whose name is written where it stands,
                             or none; -9 says that it is over, value 1 with
                             the name and 0 without
     W win title (under)     a window beside the first, or its new title
     X win                   and its end
     o win kind...           the endings of the files that its editors take when
                             they are pasted or dropped: -15 has them, by number
     h win (from to fold)... the parts of its editors' text that are taken by
                             hand, in bytes, fold "1" when one is folded, "0"
                             when it is not and "" when it can't be: -16 has
                             the first byte of one that is moved or folded
     C win id                a window's content
     M win (kind text keys state)...
                             its menus, whole: a line each, of kind "<" for a
                             menu and ">" for its end, "i" an item, "k" one
                             that can be ticked, "-" a line between; state has
                             "u" when it can be used and "t" when it is ticked */
#define _GNU_SOURCE
#include <gtk/gtk.h>
#include <glib-unix.h>
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

typedef struct { void (*help)(const char *name, void (*allow)(const char *dir)); void (*files)(const char *(*picked)(const char *token, const char *dir), int far, bool recent); void (*connect)(int sandboxed); void (*loop)(void); void (*done)(void); char **(*args)(int *argc, char **argv); } WUiHooks;
extern const WUiHooks *w_ui_hooks;
#include "limen_ui_files.h"
#include "limen_ui_clip.h"
#include "limen_ui_draw.h"
#include "limen_ui_page.h"
#include "limen_ui_ink.h"
#include "limen_ui_reader.h"
#include "limen_ui_style.h"
#include "limen_ui_look.h"
typedef void (*UiEvent)(int64_t id, int64_t seq, int64_t value, const char *text);

static UiEvent ui_event;
static char ui_code[256];   /* the family of the program's own font for code, and what stands in for it */
static const char *ui_code_family(void) { return *ui_code ? ui_code : "monospace"; }
/* the same as CSS has it, where a name is quoted */
static const char *ui_code_css(void) {
  static char css[300];
  char *end = strrchr(ui_code, ',');
  if (!end) return "monospace";
  snprintf(css, sizeof css, "\"%.*s\"%s", (int)(end - ui_code), ui_code, end);
  return css;
}
#include "limen_ui_board.h"
#include "limen_ui_ask.h"

/* a widget: what stands in the window, and the part that holds the text or
   the rows, inside a scrolled window for some kinds; def is for the button
   Enter presses */
typedef struct { int id; char kind, asks[4]; gboolean grow, end, def, fresh, moved; int texts, kids; double at, tall; guint later; int64_t seq, typed; GtkWidget *outer, *inner; } Ui;

static pthread_mutex_t ui_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t ui_cv = PTHREAD_COND_INITIALIZER;
static gboolean ui_wanted, ui_over, ui_isopen;   /* under ui_mu */
static gboolean ui_failed, ui_applying;
/* a window: the bar, when there are menus, is over the middle in the page;
   there the sidebar, when there is one, is beside the content in its hold;
   and the window holds the menus' lines */
typedef struct { int id; GtkWidget *window, *head, *page, *bar, *middle, *side, *search, *words, *deeds, *switcher, *foot, *seeker, *hold, *namer, *strip; GtkEventController *keys; GActionGroup *acts; char **marks, **offers, **kinds; GArray *parts; int marks_n, offers_n, offer, sought, wrote, seeks, at; } Win;
static GtkWidget *ui_window;   /* the first, number 0 */
static GHashTable *ui_all, *ui_wins;
static GMainLoop *ui_loop;
static gint64 ui_acked;   /* when, and the timer of the next */
static guint ui_waiting;

static Win *ui_win(int id) { return ui_wins ? g_hash_table_lookup(ui_wins, GINT_TO_POINTER(id)) : NULL; }
static Win *ui_win_of(GtkWidget *x) {
  GtkRoot *r = gtk_widget_get_root(x);
  return r ? g_object_get_data(G_OBJECT(r), "limen-win") : NULL;
}

/* ---------- what the user does ---------- */

static void ui_did(Ui *u, int64_t value, const char *text) {
  if (ui_applying) return;
  if (!strchr("bad", u->kind)) u->seq++;   /* a click changes nothing */
  ui_event(u->id, u->seq, value, text);
}
static void on_click(GtkButton *b, gpointer u) { (void)b; ui_did(u, 0, ""); }
static void on_type(GtkEditable *e, gpointer u) { ui_did(u, 0, gtk_editable_get_text(e)); }
/* not through the button's own activation, which shows it pressed for a
   quarter of a second first, while the user types on; and whether it can be
   used is the program's to say, since what was just typed may change that */
static void on_enter(GtkEntry *e, gpointer d) {
  (void)d;
  Win *w = ui_win_of(GTK_WIDGET(e));
  if (w) ui_event(-3, 0, w->id, "");
}
static void on_check(GtkCheckButton *b, gpointer u) { ui_did(u, gtk_check_button_get_active(b), ""); }
static void on_choice(GObject *d, GParamSpec *p, gpointer u) {
  (void)p;
  guint i = gtk_drop_down_get_selected(GTK_DROP_DOWN(d));
  ui_did(u, i == GTK_INVALID_LIST_POSITION ? -1 : (int64_t)i, "");
}
static void on_row(GtkSelectionModel *m, guint at, guint n, gpointer u) {
  (void)at; (void)n;
  guint i = gtk_single_selection_get_selected(GTK_SINGLE_SELECTION(m));
  ui_did(u, i == GTK_INVALID_LIST_POSITION ? -1 : (int64_t)i, "");
}
static gboolean on_close(GtkWindow *x, gpointer d) {
  (void)x;
  Win *w = d;
  ui_event(0, 0, w->id, "");
  return TRUE;   /* the program closes it */
}

/* ---------- widgets ---------- */

/* The second of an icon's two names is the theme's. */
static const char *ui_icon(const char *names) {
  const char *s = strchr(names, ' ');
  return s ? s + 1 : names;
}
/* the picture on a button: a name of the theme's, or a sign */
static void ui_pictured(GtkButton *b, const char *names) {
  const char *s = ui_icon(names);
  if (*s != '=') { gtk_button_set_icon_name(b, s); return; }
  gtk_button_set_label(b, s + 1);
  gtk_widget_add_css_class(GTK_WIDGET(b), "image-button");
}
/* what a button that is a picture does, in words */
static void ui_worded(GtkWidget *b, const char *s) {
  gtk_widget_set_tooltip_text(b, s);
  gtk_accessible_update_property(GTK_ACCESSIBLE(b), GTK_ACCESSIBLE_PROPERTY_LABEL, s, -1);
}

/* A line of a list or of the sidebar: an icon, a title and a note at its end,
   or, without an icon, the note under the title. */
static GtkWidget *place_new(void) {
  GtkWidget *b = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, UI_NEAR), *title = gtk_label_new(""), *note = gtk_label_new(""), *aside = gtk_label_new("");
  gtk_widget_add_css_class(b, "limen-line");
  GtkWidget *arrow = gtk_image_new();
  gtk_image_set_pixel_size(GTK_IMAGE(arrow), 10);
  gtk_widget_set_visible(arrow, FALSE);
  gtk_box_append(GTK_BOX(b), arrow);
  gtk_box_append(GTK_BOX(b), gtk_image_new());
  gtk_label_set_xalign(GTK_LABEL(title), 0);
  gtk_label_set_ellipsize(GTK_LABEL(title), PANGO_ELLIPSIZE_END);
  gtk_widget_set_hexpand(title, TRUE);
  gtk_box_append(GTK_BOX(b), title);
  gtk_widget_add_css_class(note, "limen-note");
  gtk_label_set_xalign(GTK_LABEL(note), 0);
  gtk_box_append(GTK_BOX(b), note);
  gtk_widget_add_css_class(aside, "limen-note");
  gtk_label_set_xalign(GTK_LABEL(aside), 0);
  gtk_label_set_ellipsize(GTK_LABEL(aside), PANGO_ELLIPSIZE_END);
  gtk_widget_set_hexpand(aside, TRUE);
  gtk_box_insert_child_after(GTK_BOX(b), aside, title);
  return b;
}
static void place_ink(GtkWidget *image, const UiMark *m);
static GtkWidget *place_title(GtkWidget *b) { return gtk_widget_get_next_sibling(gtk_widget_get_next_sibling(gtk_widget_get_first_child(b))); }
static void place_set(GtkWidget *b, const char *icon, const char *text, const char *said) {
  GtkWidget *arrow = gtk_widget_get_first_child(b), *image = gtk_widget_get_next_sibling(arrow), *title = gtk_widget_get_next_sibling(image), *aside = gtk_widget_get_next_sibling(title), *note = gtk_widget_get_next_sibling(aside);
  /* before the title a tab is a step in, 2 says that it is a section, and 3
     and 4 that others are under it, shown and not, and 5 that it has a menu;
     after an icon's names and \x1d is its ink */
  /* the buttons after the note are not shown here: its menu has the same */
  char *plain = g_strndup(said, strcspn(said, "\x1d"));
  said = plain;
  /* one line without an icon: its end, what is after the title, and its ink */
  char *after = strchr(plain, '\x1c'), *tint = after ? strchr(after + 1, '\x1c') : NULL;
  if (after) *after++ = 0;
  if (tint) *tint++ = 0;
  int steps = 0, is = 0;
  gboolean over = FALSE;
  for (; *text && strchr("\t\2\3\4\5\6", *text); text++) if (*text == '\t') steps++; else if (*text == 2) over = TRUE; else if (*text < 5) is = *text;
  char *names = g_strdup(icon), *ink = strchr(names, '\x1d');
  if (ink) *ink++ = 0;
  icon = names;
  gtk_widget_set_visible(arrow, is >= 3);
  if (is >= 3) gtk_image_set_from_icon_name(GTK_IMAGE(arrow), is == 3 ? "pan-down-symbolic" : "pan-end-symbolic");
  if (over) gtk_widget_add_css_class(b, "limen-over"); else gtk_widget_remove_css_class(b, "limen-over");
  gboolean bare = !*icon, under = bare && !after;
  gtk_widget_set_visible(aside, after != NULL);
  gtk_label_set_text(GTK_LABEL(aside), after ? after : "");
  gtk_widget_set_hexpand(title, !after);
  gtk_label_set_ellipsize(GTK_LABEL(title), after && *after ? PANGO_ELLIPSIZE_NONE : PANGO_ELLIPSIZE_END);
  gtk_widget_set_visible(image, !bare);
  gtk_widget_set_visible(note, *said != 0);
  gtk_orientable_set_orientation(GTK_ORIENTABLE(b), under && !over ? GTK_ORIENTATION_VERTICAL : GTK_ORIENTATION_HORIZONTAL);
  gtk_box_set_spacing(GTK_BOX(b), under && !over ? 1 : UI_NEAR);
  gtk_widget_set_valign(b, GTK_ALIGN_CENTER);
  if (under && *said) gtk_widget_add_css_class(b, "limen-two"); else gtk_widget_remove_css_class(b, "limen-two");
  gtk_label_set_ellipsize(GTK_LABEL(note), under ? PANGO_ELLIPSIZE_END : PANGO_ELLIPSIZE_NONE);
  if (!bare) gtk_image_set_from_icon_name(GTK_IMAGE(image), strchr(icon, '=') ? "accessories-calculator-symbolic" : ui_icon(icon));
  UiMark end = { 0 };
  place_ink(note, tint && sscanf(tint, "%d %lf", &end.color, &end.much) == 2 ? &end : NULL);
  UiMark m = { 0 };
  gboolean own = ink && !bare && sscanf(ink, "%d %lf", &m.color, &m.much) == 2;
  place_ink(image, own ? &m : NULL);
  place_ink(title, own && m.color == UI_FAINT && !over ? &m : NULL);   /* a faint icon's title is as faint */
  gtk_widget_set_margin_start(b, MAX(14 * steps - (is >= 3 ? 10 + UI_NEAR : 0), 0));
  gtk_label_set_text(GTK_LABEL(title), text);
  gtk_label_set_text(GTK_LABEL(note), said);
  g_free(plain);
  g_free(names);
}
static void row_setup(GtkListItemFactory *f, GtkListItem *it, gpointer d) {
  (void)f; (void)d;
  gtk_list_item_set_child(it, place_new());
  g_object_set_data(G_OBJECT(gtk_list_item_get_child(it)), "limen-item", it);
}
static void row_bind(GtkListItemFactory *f, GtkListItem *it, gpointer d) {
  (void)f; (void)d;
  char **p = g_strsplit(gtk_string_object_get_string(GTK_STRING_OBJECT(gtk_list_item_get_item(it))), "\x1f", 3);
  gboolean parts = g_strv_length(p) == 3;
  place_set(gtk_list_item_get_child(it), parts ? p[0] : "", parts ? p[1] : gtk_string_object_get_string(GTK_STRING_OBJECT(gtk_list_item_get_item(it))), parts ? p[2] : "");
  g_strfreev(p);
}
/* A text stays at its end as it grows, unless the user has scrolled up: the
   view moves it too, but only as it finds out how tall the text is. */
static double text_end(GtkAdjustment *a) { return gtk_adjustment_get_upper(a) - gtk_adjustment_get_page_size(a); }
static gboolean text_follow(gpointer p) {
  Ui *u = p;
  GtkAdjustment *a = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(u->outer));
  u->later = 0;
  if (u->end) gtk_adjustment_set_value(a, text_end(a));
  return G_SOURCE_REMOVE;
}
/* not at once: the view is still working out where it is */
static void text_grew(GtkAdjustment *a, gpointer p) {
  (void)a;
  Ui *u = p;
  if (u->end && !u->later) u->later = g_idle_add_full(G_PRIORITY_HIGH_IDLE, text_follow, u, NULL);
}
static void text_moved(GtkAdjustment *a, gpointer p) {
  Ui *u = p;
  double at = gtk_adjustment_get_value(a), tall = gtk_adjustment_get_upper(a);
  if (at >= text_end(a) - 24) u->end = TRUE;
  else if (at < u->at && tall == u->tall) u->end = FALSE;
  u->at = at;
  u->tall = tall;
}
static GtkWidget *scrolled(GtkWidget *x, int least) {
  GtkWidget *s = gtk_scrolled_window_new();
  gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(s), x);
  if (least) {
    gtk_scrolled_window_set_min_content_height(GTK_SCROLLED_WINDOW(s), least);
    gtk_scrolled_window_set_min_content_width(GTK_SCROLLED_WINDOW(s), least);
    gtk_widget_add_css_class(s, "limen-ground");
    gtk_widget_set_overflow(s, GTK_OVERFLOW_HIDDEN);   /* round, with all that is in it */
  }
  return s;
}
static GtkStringList *rows_of(Ui *u) {
  if (u->kind == 'o') return GTK_STRING_LIST(gtk_drop_down_get_model(GTK_DROP_DOWN(u->inner)));
  GtkSelectionModel *m = gtk_list_view_get_model(GTK_LIST_VIEW(u->inner));
  return GTK_STRING_LIST(gtk_single_selection_get_model(GTK_SINGLE_SELECTION(m)));
}

/* A row's layout. A GtkBox gives each child the width it wants for the
   height of the row, so beside something tall a text that wraps is squeezed
   into a narrow column, and a picture shrinks to a line's height, with room
   to spare. Here each has the width it wants, or its share of less, those
   that grow share what is left, and the heights follow from that. */
typedef struct { GtkLayoutManager parent; int gap; gboolean least; } LimenRow;   /* least: not a Row's, and see row_widths */
typedef struct { GtkLayoutManagerClass parent; } LimenRowClass;
G_DEFINE_TYPE(LimenRow, limen_row, GTK_TYPE_LAYOUT_MANAGER)
/* the children's widths in a row so wide, or the widest they want (-1) */
static GtkRequestedSize *row_widths(GtkWidget *w, int width, int *count) {
  LimenRow *r = (LimenRow *)gtk_widget_get_layout_manager(w);
  int n = 0, grow = 0, gap = r->gap;
  gboolean least = width >= 0 && r->least;
  for (GtkWidget *k = gtk_widget_get_first_child(w); k; k = gtk_widget_get_next_sibling(k)) n++;
  GtkRequestedSize *s = g_new0(GtkRequestedSize, n + 1);
  n = 0;
  for (GtkWidget *k = gtk_widget_get_first_child(w); k; k = gtk_widget_get_next_sibling(k)) {
    if (!gtk_widget_should_layout(k)) continue;
    s[n].data = k;
    gtk_widget_measure(k, GTK_ORIENTATION_HORIZONTAL, -1, &s[n].minimum_size, &s[n].natural_size, NULL, NULL);
    /* what a Row has no width left for counts as wide as it wants to be, so a
       window opens wide enough for it; other rows are as narrow as they can be */
    if (width >= 0 || least) width -= s[n].minimum_size + (n ? gap : 0);
    else s[n].minimum_size = s[n].natural_size;
    grow += gtk_widget_get_hexpand(k);
    n++;
  }
  *count = n;
  if (width <= 0 || !n) return s;
  width = gtk_distribute_natural_allocation(width, (guint)n, s);
  for (int i = 0; i < n && grow; i++)
    if (gtk_widget_get_hexpand(s[i].data)) {
      int more = width / grow--;
      s[i].minimum_size += more;
      width -= more;
    }
  return s;
}
/* a text that has the width it wants is a line tall, which it knows by now:
   asked for any width of its own it would be laid out again */
static int row_across(const GtkRequestedSize *s) { return GTK_IS_LABEL(s->data) && s->minimum_size >= s->natural_size ? -1 : s->minimum_size; }
static GtkSizeRequestMode row_mode(GtkLayoutManager *m, GtkWidget *w) { (void)m; (void)w; return GTK_SIZE_REQUEST_HEIGHT_FOR_WIDTH; }
static void row_measure(GtkLayoutManager *m, GtkWidget *w, GtkOrientation o, int across, int *least, int *natural, int *b, int *c) {
  int n, low = 0, want = 0, gap = ((LimenRow *)m)->gap;
  if (o == GTK_ORIENTATION_HORIZONTAL) {
    GtkRequestedSize *s = row_widths(w, 0, &n);   /* as narrow as they can be */
    for (int i = 0; i < n; i++) {
      low += s[i].minimum_size + (i ? gap : 0);
      /* the words of a check on several lines are only as wide as so many
         lines need, which takes a search; a place less than two lines tall
         has one, as wide as it is */
      int line, own = s[i].natural_size;
      if (((LimenRow *)m)->least && across >= 0 && GTK_IS_LABEL(s[i].data)) {
        gtk_widget_measure(s[i].data, GTK_ORIENTATION_VERTICAL, -1, NULL, &line, NULL, NULL);
        if (across >= 2 * line - 1) gtk_widget_measure(s[i].data, o, across, NULL, &own, NULL, NULL);
      }
      want += own + (i ? gap : 0);
    }
    g_free(s);
  } else {
    GtkRequestedSize *s = row_widths(w, across, &n);
    for (int i = 0; i < n; i++) {
      int a, e;
      gtk_widget_measure(s[i].data, o, row_across(&s[i]), &a, &e, NULL, NULL);
      low = MAX(low, a);
      want = MAX(want, e);
    }
    g_free(s);
  }
  *least = low;
  *natural = want;
  *b = *c = -1;
}
static void row_allocate(GtkLayoutManager *m, GtkWidget *w, int width, int height, int baseline) {
  (void)baseline;
  int n, x = 0, gap = ((LimenRow *)m)->gap;
  gboolean back = gtk_widget_get_direction(w) == GTK_TEXT_DIR_RTL;
  GtkRequestedSize *s = row_widths(w, width, &n);
  for (int i = 0; i < n; i++) {
    int own = s[i].minimum_size, tall = height;
    /* in the middle, by us: GTK's own way tries a dozen widths for each text */
    if (g_object_get_data(s[i].data, "limen-middle")) {
      gtk_widget_measure(s[i].data, GTK_ORIENTATION_VERTICAL, row_across(&s[i]), NULL, &tall, NULL, NULL);
      tall = MIN(tall, height);
    }
    gtk_widget_size_allocate(s[i].data, &(GtkAllocation){ back ? width - x - own : x, (height - tall) / 2, own, tall }, -1);
    x += own + gap;
  }
  g_free(s);
}
static void limen_row_init(LimenRow *r) { (void)r; }
static void limen_row_class_init(LimenRowClass *c) {
  GtkLayoutManagerClass *l = GTK_LAYOUT_MANAGER_CLASS(c);
  l->get_request_mode = row_mode;
  l->measure = row_measure;
  l->allocate = row_allocate;
}

/* A picture or a drawing, as large as it is, or smaller, in its shape, where
   there is less room; a drawing that grows gets larger too. A GtkPicture asks for the height it would have as wide as its place,
   however small it is. */
typedef struct { GtkWidget parent; GdkTexture *t; UiSketch *s; gboolean grows, hears; } LimenImage;
typedef struct { GtkWidgetClass parent; } LimenImageClass;
G_DEFINE_TYPE(LimenImage, limen_image, GTK_TYPE_WIDGET)
static GtkSizeRequestMode image_mode(GtkWidget *w) { (void)w; return GTK_SIZE_REQUEST_HEIGHT_FOR_WIDTH; }
static void image_measure(GtkWidget *w, GtkOrientation o, int across, int *least, int *natural, int *b, int *c) {
  GdkTexture *t = ((LimenImage *)w)->t;
  UiSketch *s = ((LimenImage *)w)->s;
  gboolean wide = o == GTK_ORIENTATION_HORIZONTAL;
  int width = t ? gdk_texture_get_width(t) : s ? (int)CLAMP(s->width, 0, 16000) : 0;
  int height = t ? gdk_texture_get_height(t) : s ? (int)CLAMP(s->height, 0, 16000) : 0;
  int size = wide ? width : height, other = wide ? height : width;
  *natural = across >= 0 && across < other ? (int)((gint64)size * across / other) : size;
  *least = MIN(*natural, 32);   /* never quite gone from a window that is full */
  /* The least height is the same at every width, which is what it is at the least width: GTK warns of a widget that is less high
     when it is less wide (4.22), or whose least with no width said is not that of a wide place (4.14). */
  if (!wide && width > 32) *least = MIN((int)((gint64)height * 32 / width), 32);
  *b = *c = -1;
}
static int ui_is_dark(GtkWidget *w) {
  gboolean dark = FALSE;
  g_object_get(gtk_widget_get_settings(w), "gtk-application-prefer-dark-theme", &dark, NULL);
  return dark ? 1 : 0;
}
G_GNUC_BEGIN_IGNORE_DEPRECATIONS   /* gtk_widget_get_color takes GTK 4.10, and the theme's other colours have no other way */
static GdkRGBA sketch_color(GtkWidget *w, const UiMark *m) {
  static const guint32 own[] = { 0xe01b24, 0xff7800, 0xe5a50a, 0x2ec27e, 0x3584e4, 0x9141ac, 0x9a9996, 0xffffff, 0xd56199, 0x2190a4 };   /* UI_RED and on, GNOME's */
  GtkStyleContext *c = gtk_widget_get_style_context(w);
  GdkRGBA it;
  guint32 rgb = m->color >= 0 ? (guint32)m->color : m->color <= UI_RED && m->color >= UI_TEAL ? own[UI_RED - m->color] : own[4];
  it = (GdkRGBA){ (float)(rgb >> 16 & 255) / 255, (float)(rgb >> 8 & 255) / 255, (float)(rgb & 255) / 255, 1 };
  if (ui_has_ink(m->color)) {
    rgb = uk_own[-m->color][ui_is_dark(w)];
    it = (GdkRGBA){ (float)(rgb >> 16 & 255) / 255, (float)(rgb >> 8 & 255) / 255, (float)(rgb & 255) / 255, 1 };
  } else if (m->color == UI_PLAIN || m->color == UI_FAINT) {
    gtk_style_context_get_color(c, &it);
    if (m->color == UI_FAINT) it.alpha *= 0.55f;
  } else if (m->color == UI_ACCENT && !gtk_style_context_lookup_color(c, "accent_bg_color", &it)) gtk_style_context_lookup_color(c, "theme_selected_bg_color", &it);
  else if (m->color == UI_PAPER) gtk_style_context_lookup_color(c, "theme_base_color", &it);
  it.alpha *= (float)CLAMP(m->much, 0, 1);
  return it;
}
/* The colour of a place's icon, or the usual one. */
static void place_ink(GtkWidget *image, const UiMark *m) {
  GtkCssProvider *had = g_object_get_data(G_OBJECT(image), "limen-ink");
  if (!had && !m) return;
  G_GNUC_BEGIN_IGNORE_DEPRECATIONS
  if (!had) {
    had = gtk_css_provider_new();
    gtk_style_context_add_provider(gtk_widget_get_style_context(image), GTK_STYLE_PROVIDER(had), GTK_STYLE_PROVIDER_PRIORITY_USER);
    g_object_set_data_full(G_OBJECT(image), "limen-ink", had, g_object_unref);
  }
  GdkRGBA c = { 0 };
  GtkWidget *around = gtk_widget_get_parent(image);   /* whose colour is not the one given here before: a faint one would fade each time */
  if (m) c = sketch_color(around ? around : image, m);
  char *said = gdk_rgba_to_string(&c), *css = m ? g_strdup_printf("image, label { color: %s; }", said) : g_strdup("");
  gtk_css_provider_load_from_data(had, css, -1);
  g_free(css);
  g_free(said);
  G_GNUC_END_IGNORE_DEPRECATIONS
}
G_GNUC_END_IGNORE_DEPRECATIONS
/* Photos (limen_ui_draw.h) are surfaces. */
static void *ui_photo_hold(void *is) { return cairo_surface_reference(is); }
static void ui_photo_drop(void *is) { cairo_surface_destroy(is); }
int64_t limen_ui_photo(const char *data, int64_t n) {
  GBytes *b = g_bytes_new(data, (gsize)n);
  GdkTexture *t = gdk_texture_new_from_bytes(b, NULL);
  g_bytes_unref(b);
  if (!t) return -1;
  int w = gdk_texture_get_width(t), h = gdk_texture_get_height(t);
  cairo_surface_t *is = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, w, h);
  gboolean ok = cairo_surface_status(is) == CAIRO_STATUS_SUCCESS;
  if (ok) {
    cairo_surface_flush(is);
    gdk_texture_download(t, cairo_image_surface_get_data(is), (gsize)cairo_image_surface_get_stride(is));
    cairo_surface_mark_dirty(is);
  }
  g_object_unref(t);
  if (!ok) { cairo_surface_destroy(is); return -1; }
  return ui_photo_keep(is, w, h);
}
/* Letters as wide as their font has them, not whole points: a program that puts
   words of several colours in one line counts on it */
static void sketch_exact(GtkWidget *w) {
  PangoContext *p = gtk_widget_get_pango_context(w);
  const cairo_font_options_t *had = pango_cairo_context_get_font_options(p);
  if (had && cairo_font_options_get_hint_metrics(had) == CAIRO_HINT_METRICS_OFF && !pango_context_get_round_glyph_positions(p)) return;
  cairo_font_options_t *o = had ? cairo_font_options_copy(had) : cairo_font_options_create();
  cairo_font_options_set_hint_metrics(o, CAIRO_HINT_METRICS_OFF);
  pango_cairo_context_set_font_options(p, o);
  pango_context_set_round_glyph_positions(p, FALSE);
  cairo_font_options_destroy(o);
}
/* No sound nor film here yet: nothing makes a picture for one. */
static void ui_film_shown(int64_t id) { (void)id; }
int64_t limen_ui_speaker(int64_t rate, int64_t channels) { return -1; }
int64_t limen_ui_speaker_play(int64_t id, const char *data, int64_t n) { return 0; }
int64_t limen_ui_speaker_heard(int64_t id) { return 0; }
void limen_ui_speaker_hold(int64_t id, int64_t yes) {}
void limen_ui_speaker_loud(int64_t id, int64_t thousandths) {}
void limen_ui_speaker_hush(int64_t id) {}
void limen_ui_speaker_close(int64_t id) {}
int64_t limen_ui_film_decoder(const char *codec, const char *setup, int64_t n, int64_t width, int64_t height) { return -1; }
int64_t limen_ui_sound_decoder(const char *codec, const char *setup, int64_t n, int64_t rate, int64_t channels) { return -1; }
int64_t limen_ui_sound_says(int64_t id, int64_t what) { return 0; }
int64_t limen_ui_decode_film(int64_t id, const char *data, int64_t n) { return -1; }
int64_t limen_ui_decode_sound(int64_t id, const char *data, int64_t n) { return -1; }
void limen_ui_decoded(int64_t id, char *to, int64_t n) {}
void limen_ui_decoder_reset(int64_t id) {}
void limen_ui_decoder_close(int64_t id) {}
static void sketch_marks(GtkWidget *w, const UiSketch *k, cairo_t *c) {
  sketch_exact(w);
  gboolean off = !gtk_widget_is_sensitive(w);
  int deep = 0;
  double left, top, right, bottom;
  cairo_clip_extents(c, &left, &top, &right, &bottom);
  for (int i = 0; i < k->n; i++) {
    UiMark *m = &k->marks[i];
    if (m->kind == 'p') {
      cairo_save(c);
      cairo_new_path(c);
      cairo_rectangle(c, m->x, m->y, m->w, m->h);
      cairo_clip(c);
      cairo_translate(c, m->x, m->y);
      sketch_marks(w, ui_sketch_inner(m), c);
      cairo_restore(c);
      continue;
    }
    if (m->kind == 'i') {
      cairo_surface_t *is = ui_photo_get(m->n);
      if (!is) continue;
      cairo_save(c);
      cairo_translate(c, m->x, m->y);
      cairo_scale(c, m->w / cairo_image_surface_get_width(is), m->h / cairo_image_surface_get_height(is));
      cairo_set_source_surface(c, is, 0, 0);
      if (off) cairo_paint_with_alpha(c, 0.5); else cairo_paint(c);
      cairo_restore(c);
      ui_photo_drop(is);
      continue;
    }
    if (m->kind == '(') { cairo_save(c); cairo_new_path(c); cairo_rectangle(c, m->x, m->y, m->w, m->h); cairo_clip(c); deep++; continue; }
    if (m->kind == ')') { if (deep) { cairo_restore(c); deep--; } continue; }
    GdkRGBA color = sketch_color(w, m);
    if (off) color.alpha *= 0.5f;
    gdk_cairo_set_source_rgba(c, &color);
    cairo_new_path(c);
    switch (m->kind) {
      case 's': case 'f':
        for (int j = 0; j < m->n; j++) cairo_line_to(c, m->at[j * 2], m->at[j * 2 + 1]);
        if (m->kind == 'f') { cairo_fill(c); break; }
        cairo_set_line_width(c, m->size);
        cairo_stroke(c);
        break;
      case 'b': cairo_rectangle(c, m->x, m->y, m->w, m->h); cairo_fill(c); break;
      case 'd': cairo_arc(c, m->x, m->y, MAX(m->w, 0), 0, 2 * G_PI); cairo_fill(c); break;
      case 'o': cairo_arc(c, m->x, m->y, MAX(m->w, 0), 0, 2 * G_PI); cairo_set_line_width(c, m->size); cairo_stroke(c); break;
      case 'w': {
        if (m->w <= 0) break;
        /* a line out of sight, as most of a picture can be */
        if (!strchr(m->text, '\n') && (m->y + m->w * 2 < top || m->y - m->w * 2 > bottom)) break;
        char *text = g_utf8_make_valid(m->text, -1);
        PangoLayout *l = gtk_widget_create_pango_layout(w, text);
        PangoFontDescription *f = pango_font_description_copy(pango_context_get_font_description(pango_layout_get_context(l)));
        pango_font_description_set_absolute_size(f, m->w * PANGO_SCALE);
        if (m->face & 4) pango_font_description_set_family(f, ui_code_family());
        if (m->face & 1) pango_font_description_set_weight(f, PANGO_WEIGHT_BOLD);
        if (m->face & 2) pango_font_description_set_style(f, PANGO_STYLE_ITALIC);
        pango_layout_set_font_description(l, f);
        int tw, th;
        pango_layout_get_size(l, &tw, &th);
        cairo_move_to(c, m->x - (double)tw / PANGO_SCALE * m->side / 2, m->y - (double)th / PANGO_SCALE / 2);
        pango_cairo_show_layout(c, l);
        pango_font_description_free(f);
        g_object_unref(l);
        g_free(text);
        break;
      }
    }
  }
}
static void sketch_draw(GtkWidget *w, const UiSketch *k, GtkSnapshot *snap) {
  double x = 0, y = 0, ww = gtk_widget_get_width(w), wh = gtk_widget_get_height(w);
  double by = ui_sketch_fit(k, ww, wh, ((LimenImage *)w)->grows, &x, &y);
  if (by <= 0) return;
  cairo_t *c = gtk_snapshot_append_cairo(snap, &GRAPHENE_RECT_INIT((float)x, (float)y, (float)(k->width * by), (float)(k->height * by)));
  cairo_translate(c, x, y);
  cairo_scale(c, by, by);
  cairo_set_line_cap(c, CAIRO_LINE_CAP_ROUND);
  cairo_set_line_join(c, CAIRO_LINE_JOIN_ROUND);
  sketch_marks(w, k, c);
  cairo_destroy(c);
}
static void image_draw(GtkWidget *w, GtkSnapshot *s) {
  GdkTexture *t = ((LimenImage *)w)->t;
  if (((LimenImage *)w)->s) sketch_draw(w, ((LimenImage *)w)->s, s);
  if (!t) return;
  double tw = gdk_texture_get_width(t), th = gdk_texture_get_height(t), ww = gtk_widget_get_width(w), wh = gtk_widget_get_height(w);
  if (ww <= 0 || wh <= 0) return;   /* GTK cannot draw to no size, and drops the rest with it */
  double by = MIN(1.0, MIN(ww / tw, wh / th));
  gtk_snapshot_append_texture(s, t, &GRAPHENE_RECT_INIT((float)((ww - tw * by) / 2), (float)((wh - th * by) / 2), (float)(tw * by), (float)(th * by)));
}
static void image_gone(GObject *o) {
  g_clear_object(&((LimenImage *)o)->t);
  ui_sketch_free(((LimenImage *)o)->s);
  G_OBJECT_CLASS(limen_image_parent_class)->finalize(o);
}
static void limen_image_init(LimenImage *i) { (void)i; }
static void limen_image_class_init(LimenImageClass *c) {
  GtkWidgetClass *w = GTK_WIDGET_CLASS(c);
  w->get_request_mode = image_mode;
  w->measure = image_measure;
  w->snapshot = image_draw;
  G_OBJECT_CLASS(c)->finalize = image_gone;
  gtk_widget_class_set_accessible_role(w, GTK_ACCESSIBLE_ROLE_IMG);
}
/* a file's bytes, or the words for it when they are not a picture */
static void ui_picture(Ui *u, const char *data, size_t len) {
  GBytes *b = g_bytes_new(data, len);
  GdkTexture *t = gdk_texture_new_from_bytes(b, NULL);
  g_clear_object(&((LimenImage *)u->inner)->t);
  ((LimenImage *)u->inner)->t = t;
  gtk_widget_queue_resize(u->inner);
  gtk_widget_set_visible(u->inner, t != NULL);
  gtk_widget_set_visible(gtk_widget_get_next_sibling(u->inner), !t);
  g_bytes_unref(b);
}
static void ui_draw(Ui *u, const char *data, size_t len) {
  LimenImage *i = (LimenImage *)u->inner;
  double w = i->s ? i->s->width : 0, h = i->s ? i->s->height : 0;
  ui_sketch_free(i->s);
  i->s = ui_sketch(data, len);
  if (i->s->width != w || i->s->height != h) gtk_widget_queue_resize(u->inner);
  else gtk_widget_queue_draw(u->inner);
}
static void on_spot(GtkGestureClick *g, int times, double x, double y, gpointer p) {
  (void)g; (void)times;
  Ui *u = p;
  LimenImage *i = (LimenImage *)u->inner;
  char at[64];
  if (i->hears && i->s && ui_sketch_hit(i->s, gtk_widget_get_width(u->inner), gtk_widget_get_height(u->inner), i->grows, x, y, at, sizeof at)) ui_did(u, 0, at);
}

/* ---------- canvases ---------- */

/* A drawing that takes the room it is given, with a field over it at times.
   What it hears goes through limen_ui_board.h. */
typedef struct {
  GtkWidget parent;
  Ui *u;
  UiBoard board;
  UiSketch *s;
  GtkWidget *text, *menu;                   /* the field and the menu, while there */
  GPtrArray *controls;                      /* its buttons and tabs, a Control each */
  gboolean bezel;                           /* the field has an edge */
  char **takes;                             /* the keys the program wants of the field's */
  double x, y, width, height;               /* where the field is */
  double lastx, lasty, askx, asky;          /* the pointer, and where the menu goes */
  gboolean seen, changed, composing, down, unmet;   /* unmet: to have the keys once it is in a window */
  guint telling, held, glide;
  double vx, vy;                            /* how fast it still goes */
  gint64 moved, pressed, glided;
  int times;
  double over_x, over_y;   /* where the pointer is */
} LimenCanvas;
typedef struct { GtkWidgetClass parent; } LimenCanvasClass;
G_DEFINE_TYPE(LimenCanvas, limen_canvas, GTK_TYPE_WIDGET)
typedef struct { GtkWidget *w, *go; int id; char style; double x, y, width, height; gboolean kept; } Control;
static int ui_held(GdkModifierType s) { return (s & GDK_SHIFT_MASK ? UI_SHIFT : 0) | (s & GDK_ALT_MASK ? UI_ALT : 0) | (s & GDK_CONTROL_MASK ? UI_COMMAND : 0); }
/* a key by the name the program knows it by, or NULL for one that types */
static const char *ui_key(guint k) {
  static const char *const f[] = { "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12" };
  if (k >= GDK_KEY_F1 && k <= GDK_KEY_F12) return f[k - GDK_KEY_F1];
  switch (k) {
    case GDK_KEY_Left: case GDK_KEY_KP_Left: return "Left";
    case GDK_KEY_Right: case GDK_KEY_KP_Right: return "Right";
    case GDK_KEY_Up: case GDK_KEY_KP_Up: return "Up";
    case GDK_KEY_Down: case GDK_KEY_KP_Down: return "Down";
    case GDK_KEY_Home: case GDK_KEY_KP_Home: return "Home";
    case GDK_KEY_End: case GDK_KEY_KP_End: return "End";
    case GDK_KEY_Page_Up: case GDK_KEY_KP_Page_Up: return "PageUp";
    case GDK_KEY_Page_Down: case GDK_KEY_KP_Page_Down: return "PageDown";
    case GDK_KEY_Delete: case GDK_KEY_KP_Delete: return "Delete";
    case GDK_KEY_BackSpace: return "Backspace";
    case GDK_KEY_Return: case GDK_KEY_KP_Enter: case GDK_KEY_ISO_Enter: return "Enter";
    case GDK_KEY_Tab: case GDK_KEY_ISO_Left_Tab: case GDK_KEY_KP_Tab: return "Tab";
    case GDK_KEY_Escape: return "Escape";
  }
  return NULL;
}
static void canvas_focus(LimenCanvas *c) {
  c->unmet = !gtk_widget_get_mapped(GTK_WIDGET(c));
  if (c->unmet) return;
  if (c->text) gtk_text_grab_focus_without_selecting(GTK_TEXT(c->text)); else gtk_widget_grab_focus(GTK_WIDGET(c));
}
/* what the user did to the field, once: the text and the caret change one
   after the other */
static void canvas_tell(LimenCanvas *c) {
  if (c->telling) g_source_remove(c->telling);
  c->telling = 0;
  if (!c->changed || !c->text) return;
  c->changed = FALSE;
  const char *t = gtk_editable_get_text(GTK_EDITABLE(c->text));
  int at = gtk_editable_get_position(GTK_EDITABLE(c->text)), a = at, b = at;
  gtk_editable_get_selection_bounds(GTK_EDITABLE(c->text), &a, &b);
  int from = a == at ? b : a;
  ui_board_text(&c->board, UI_EDITED, c->u->seq, g_utf8_offset_to_pointer(t, from) - t, g_utf8_offset_to_pointer(t, at) - t, t);
}
static gboolean canvas_later(gpointer p) { ((LimenCanvas *)p)->telling = 0; canvas_tell(p); return G_SOURCE_REMOVE; }
static void on_edited(LimenCanvas *c) {
  if (ui_applying) return;
  c->u->seq++;
  c->changed = TRUE;
  if (!c->telling) c->telling = g_idle_add_full(G_PRIORITY_HIGH, canvas_later, c, NULL);
}
static void canvas_pressed(LimenCanvas *c, const char *key, GdkModifierType s) {
  canvas_tell(c);
  ui_board_text(&c->board, UI_PRESSED, 0, ui_held(s), 0, key);
}
static gboolean on_key(GtkEventControllerKey *k, guint key, guint code, GdkModifierType s, gpointer p) {
  (void)k; (void)code;
  const char *name = ui_key(key);
  if (name) canvas_pressed(p, name, s);
  return name != NULL;
}
static void on_typed(GtkIMContext *im, const char *text, gpointer p) { (void)im; canvas_pressed(p, text, 0); }
/* a key pressed in the field, before the field has it */
static gboolean on_field_key(GtkEventControllerKey *k, guint key, guint code, GdkModifierType s, gpointer p) {
  (void)k; (void)code;
  LimenCanvas *c = p;
  char typed[8] = "";
  const char *name = ui_key(key);
  if (!name && (s & (GDK_CONTROL_MASK | GDK_ALT_MASK | GDK_SHIFT_MASK)) == GDK_CONTROL_MASK) {
    /* one with Control is the character that terminals make of it, as macOS
       has it: Control-C is 3 */
    gunichar u = g_unichar_toupper(gdk_keyval_to_unicode(key));
    if (u > '@' && u <= '_') { typed[0] = (char)(u & 31); name = typed; s &= ~GDK_CONTROL_MASK; }
  }
  if (!name && !(s & (GDK_CONTROL_MASK | GDK_ALT_MASK))) { typed[g_unichar_to_utf8(gdk_keyval_to_unicode(key), typed)] = 0; name = typed; }
  if (!name || !*name || c->composing || !c->takes || !g_strv_contains((const char *const *)c->takes, name)) return FALSE;
  canvas_pressed(c, name, s);
  return TRUE;
}
static void on_composing(GtkText *t, const char *text, gpointer p) { (void)t; ((LimenCanvas *)p)->composing = *text != 0; }

static void canvas_rest(LimenCanvas *c) {
  if (c->glide) g_source_remove(c->glide);
  c->glide = 0;
}
static void canvas_down(LimenCanvas *c, double x, double y, GdkModifierType s) {
  int within, apart;
  g_object_get(gtk_widget_get_settings(GTK_WIDGET(c)), "gtk-double-click-time", &within, "gtk-double-click-distance", &apart, NULL);
  gint64 now = g_get_monotonic_time();
  c->times = now - c->pressed < within * 1000 && fabs(x - c->lastx) <= apart && fabs(y - c->lasty) <= apart ? c->times + 1 : 1;
  c->pressed = c->moved = now;
  c->lastx = x;
  c->lasty = y;
  c->down = TRUE;
  canvas_rest(c);
  canvas_focus(c);
  canvas_tell(c);
  ui_board_down(&c->board, x, y, c->times, ui_held(s));
}
static void canvas_move(LimenCanvas *c, double x, double y) {
  c->lastx = x;
  c->lasty = y;
  c->moved = g_get_monotonic_time();
  ui_board_move(&c->board, x, y);
}
static gboolean canvas_within(LimenCanvas *c) { return c->lastx >= 0 && c->lasty >= 0 && c->lastx < gtk_widget_get_width(GTK_WIDGET(c)) && c->lasty < gtk_widget_get_height(GTK_WIDGET(c)); }
static void canvas_up(LimenCanvas *c) {
  if (c->held) g_source_remove(c->held);
  c->held = 0;
  if (c->down) ui_board_at(&c->board, UI_UP, c->lastx, c->lasty);
  c->down = FALSE;
  /* let go outside, where nothing says that it left */
  if (!canvas_within(c)) ui_board_unhover(&c->board);
}
/* held still outside, it says where it is again and again */
static gboolean canvas_held(gpointer p) {
  LimenCanvas *c = p;
  if (!canvas_within(c) && g_get_monotonic_time() - c->moved > 30000) ui_board_move(&c->board, c->lastx, c->lasty);
  return G_SOURCE_CONTINUE;
}
/* on one of its buttons or tabs, one that cannot be pressed too */
static gboolean on_control_at(LimenCanvas *c, double x, double y) {
  for (guint i = 0; c->controls && i < c->controls->len; i++) {
    Control *k = c->controls->pdata[i];
    graphene_rect_t r;
    if (gtk_widget_compute_bounds(k->w, GTK_WIDGET(c), &r) && graphene_rect_contains_point(&r, &GRAPHENE_POINT_INIT((float)x, (float)y))) return TRUE;
  }
  return FALSE;
}
static void on_down(GtkGestureDrag *g, double x, double y, gpointer p) {
  LimenCanvas *c = p;
  if (on_control_at(c, x, y)) { gtk_gesture_set_state(GTK_GESTURE(g), GTK_EVENT_SEQUENCE_DENIED); return; }
  canvas_down(c, x, y, gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(g)));
  if (!c->held) c->held = g_timeout_add(40, canvas_held, c);
}
static void on_drag(GtkGestureDrag *g, double dx, double dy, gpointer p) {
  double x, y;
  if (gtk_gesture_drag_get_start_point(g, &x, &y)) canvas_move(p, x + dx, y + dy);
}
static void on_up(GtkGestureDrag *g, double dx, double dy, gpointer p) { (void)g; (void)dx; (void)dy; canvas_up(p); }
static void canvas_aside(LimenCanvas *c, double x, double y) {
  c->askx = x;
  c->asky = y;
  canvas_focus(c);
  canvas_tell(c);
  ui_board_at(&c->board, UI_ASIDE, x, y);
}
static void on_aside(GtkGestureClick *g, int times, double x, double y, gpointer p) { (void)g; (void)times; canvas_aside(p, x, y); }
static void on_over(GtkEventControllerMotion *g, double x, double y, gpointer p) {
  (void)g;
  LimenCanvas *c = p;
  c->over_x = x;
  c->over_y = y;
  if (c->down) return;   /* which on_drag says */
  if (on_control_at(c, x, y)) ui_board_unhover(&c->board); else ui_board_hover(&c->board, x, y);
}
static void on_leave(GtkEventControllerMotion *g, gpointer p) { (void)g; if (!((LimenCanvas *)p)->down) ui_board_unhover(&((LimenCanvas *)p)->board); }
static gboolean on_wheel(GtkEventControllerScroll *g, double dx, double dy, gpointer p) {
  /* as far as GTK's own lists go for a step of the wheel, or for a trackpad */
  double by = pow(MAX(gtk_widget_get_height(p), 1), 2.0 / 3);
#if GTK_CHECK_VERSION(4, 8, 0)
  if (gtk_event_controller_scroll_get_unit(g) == GDK_SCROLL_UNIT_SURFACE) by = 2.5;
#endif
  if (gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(g)) & GDK_SHIFT_MASK && !dx) { dx = dy; dy = 0; }
  LimenCanvas *c = p;
  canvas_rest(c);
  ui_board_over(&c->board, c->over_x, c->over_y);
  ui_board_wheel(&c->board, dx * by, dy * by);
  return TRUE;
}
/* A trackpad that was let go in passing: it goes on for a while, as GTK's own
   lists do. The speeds are in points a second. */
static gboolean canvas_glides(gpointer p) {
  LimenCanvas *c = p;
  gint64 now = g_get_monotonic_time();
  double t = (double)(now - c->glided) / 1e6, left = exp(-4 * t);
  c->glided = now;
  ui_board_wheel(&c->board, c->vx * (1 - left) / 4, c->vy * (1 - left) / 4);
  c->vx *= left;
  c->vy *= left;
  if (hypot(c->vx, c->vy) > 20) return G_SOURCE_CONTINUE;
  c->glide = 0;
  return G_SOURCE_REMOVE;
}
static void on_glide(GtkEventControllerScroll *g, double vx, double vy, gpointer p) {
  (void)g;
  LimenCanvas *c = p;
  canvas_rest(c);
  double by = 1;
#if GTK_CHECK_VERSION(4, 8, 0)
  if (g && gtk_event_controller_scroll_get_unit(g) == GDK_SCROLL_UNIT_SURFACE) by = 2.5;
#endif
  c->vx = vx * by;
  c->vy = vy * by;
  c->glided = g_get_monotonic_time();
  if (hypot(c->vx, c->vy) > 20) c->glide = g_timeout_add(16, canvas_glides, c);
}

/* the field, as the operation K has it: n is how many there are of f */
static void canvas_place(LimenCanvas *c, char **f, int n, gboolean late) {
  if (n < 9) {
    if (!c->text) return;
    GtkWidget *t = c->text, *has = NULL;
    GtkRoot *root = gtk_widget_get_root(GTK_WIDGET(c));
    if (root) has = gtk_root_get_focus(root);
    c->text = NULL;
    c->changed = c->composing = FALSE;
    if (!has || has == t) canvas_focus(c);
    gtk_widget_unparent(t);
    return;
  }
  gboolean bezel = (atoi(f[6]) & 8) != 0;
  if (c->text && c->bezel != bezel) canvas_place(c, NULL, 0, FALSE);
  c->bezel = bezel;
  gboolean new = !c->text;
  if (new) {
    static GtkCssProvider *css;
    if (!css) {
      css = gtk_css_provider_new();
      gtk_css_provider_load_from_data(css, "text.limen-edit { background: @theme_base_color; color: @theme_text_color; padding: 0 2px; min-height: 0; } text.limen-bezel { padding: 0 7px; border-radius: 6px; border: 1px solid alpha(@theme_text_color, 0.2); } text.limen-bezel:focus-within { outline: 2px solid alpha(@theme_selected_bg_color, 0.6); outline-offset: -1px; } text.limen-edit > placeholder { opacity: 0.5; }", -1);
      gtk_style_context_add_provider_for_display(gdk_display_get_default(), GTK_STYLE_PROVIDER(css), GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    }
    c->text = gtk_text_new();
    gtk_widget_add_css_class(c->text, "limen-edit");
    if (bezel) gtk_widget_add_css_class(c->text, "limen-bezel");
    gtk_editable_set_width_chars(GTK_EDITABLE(c->text), 0);
    GtkEventController *k = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(k, GTK_PHASE_CAPTURE);
    g_signal_connect(k, "key-pressed", G_CALLBACK(on_field_key), c);
    gtk_widget_add_controller(c->text, k);
    g_signal_connect(c->text, "preedit-changed", G_CALLBACK(on_composing), c);
    g_signal_connect_swapped(c->text, "changed", G_CALLBACK(on_edited), c);
    g_signal_connect_swapped(c->text, "notify::cursor-position", G_CALLBACK(on_edited), c);
    g_signal_connect_swapped(c->text, "notify::selection-bound", G_CALLBACK(on_edited), c);
    gtk_widget_set_parent(c->text, GTK_WIDGET(c));
  }
  c->x = g_ascii_strtod(f[0], NULL);
  c->y = g_ascii_strtod(f[1], NULL);
  c->width = g_ascii_strtod(f[2], NULL);
  c->height = g_ascii_strtod(f[3], NULL);
  int face = atoi(f[6]);
  PangoAttrList *as = pango_attr_list_new();
  pango_attr_list_insert(as, pango_attr_size_new_absolute(13 * PANGO_SCALE));
  if (face & 1) pango_attr_list_insert(as, pango_attr_weight_new(PANGO_WEIGHT_BOLD));
  if (face & 2) pango_attr_list_insert(as, pango_attr_style_new(PANGO_STYLE_ITALIC));
  if (face & 4) pango_attr_list_insert(as, pango_attr_family_new(ui_code_family()));
  gtk_text_set_attributes(GTK_TEXT(c->text), as);
  pango_attr_list_unref(as);
  gtk_text_set_placeholder_text(GTK_TEXT(c->text), f[8]);
  g_strfreev(c->takes);
  c->takes = g_strdupv(f + 9);
  if (new || !late) {
    GtkEditable *e = GTK_EDITABLE(c->text);
    if (strcmp(gtk_editable_get_text(e), f[7]) != 0) gtk_editable_set_text(e, f[7]);
    const char *t = gtk_editable_get_text(e);
    int len = (int)strlen(t), from = CLAMP(atoi(f[4]), 0, len), to = CLAMP(atoi(f[5]), 0, len);
    if (new) canvas_focus(c);
    gtk_editable_select_region(e, (int)g_utf8_pointer_to_offset(t, t + from), (int)g_utf8_pointer_to_offset(t, t + to));
    c->changed = FALSE;
  }
  gtk_widget_queue_allocate(GTK_WIDGET(c));
}

/* its buttons and tabs, which stay from one view to the next by their ids */
static void on_control(GtkButton *b, gpointer p) {
  LimenCanvas *c = p;
  /* the second press of a double one, whose first was for another */
  if (g_get_monotonic_time() - *(gint64 *)g_object_get_data(G_OBJECT(b), "limen-made") < 250000) return;
  canvas_tell(c);
  ui_board_control(&c->board, g_object_get_data(G_OBJECT(b), "limen-shuts") ? UI_CLOSED : UI_CLICKED, GPOINTER_TO_INT(g_object_get_data(G_OBJECT(b), "limen-id")));
}
static GtkWidget *control_button(LimenCanvas *c, int id, gboolean shuts) {
  GtkWidget *b = gtk_button_new();
  gtk_widget_add_css_class(b, "limen-control");
  gtk_widget_set_focusable(b, FALSE);
  gtk_widget_set_focus_on_click(b, FALSE);
  g_object_set_data(G_OBJECT(b), "limen-id", GINT_TO_POINTER(id));
  if (shuts) g_object_set_data(G_OBJECT(b), "limen-shuts", b);
  gint64 made = g_get_monotonic_time();
  g_object_set_data_full(G_OBJECT(b), "limen-made", g_memdup2(&made, sizeof made), g_free);
  g_signal_connect(b, "clicked", G_CALLBACK(on_control), c);
  return b;
}
static void control_free(gpointer p) { gtk_widget_unparent(((Control *)p)->w); g_free(p); }
static void canvas_controls(LimenCanvas *c, char **f, int n) {
  static GtkCssProvider *css;
  if (!css) {
    css = gtk_css_provider_new();
    gtk_css_provider_load_from_data(css, "button.limen-control { min-height: 0; min-width: 0; padding: 0 8px; font-size: 12px; } button.limen-control.image-button { padding: 0 4px; } button.limen-control.limen-field { background: @theme_base_color; color: @theme_text_color; font-size: 13px; font-weight: normal; padding: 0 7px; border-radius: 6px; border: 1px solid alpha(@theme_text_color, 0.2); } button.limen-control.flat:checked { background: alpha(@theme_text_color, 0.1); }", -1);
    gtk_style_context_add_provider_for_display(gdk_display_get_default(), GTK_STYLE_PROVIDER(css), GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
  }
  if (!c->controls) c->controls = g_ptr_array_new_with_free_func(control_free);
  for (guint i = 0; i < c->controls->len; i++) ((Control *)c->controls->pdata[i])->kept = FALSE;
  for (; n >= UI_CONTROL; f += UI_CONTROL, n -= UI_CONTROL) {
    int id = atoi(f[0]), flags = atoi(f[8]);
    Control *k = NULL;
    for (guint i = 0; i < c->controls->len && !k; i++) {
      Control *x = c->controls->pdata[i];
      if (x->id == id && x->style == f[5][0] && !x->kept) k = x;
    }
    if (!k) {
      k = g_new0(Control, 1);
      k->id = id;
      k->style = f[5][0];
      k->w = k->go = control_button(c, id, FALSE);
      if (k->style == 'm') gtk_widget_add_css_class(k->go, "limen-default");
      if (k->style == 'f') gtk_widget_add_css_class(k->go, "limen-field");
      if (k->style == 'q' || k->style == 't') gtk_widget_add_css_class(k->go, "flat");
      if (k->style == 't') {
        GtkWidget *shut = control_button(c, id, TRUE);
        gtk_button_set_icon_name(GTK_BUTTON(shut), "window-close-symbolic");
        gtk_widget_add_css_class(shut, "flat");
        gtk_widget_set_tooltip_text(shut, "Close Tab");
        k->w = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
        gtk_widget_set_hexpand(k->go, TRUE);
        gtk_box_append(GTK_BOX(k->w), k->go);
        gtk_box_append(GTK_BOX(k->w), shut);
      }
      gtk_widget_set_parent(k->w, GTK_WIDGET(c));
      g_ptr_array_add(c->controls, k);
    }
    k->kept = TRUE;
    k->x = g_ascii_strtod(f[1], NULL);
    k->y = g_ascii_strtod(f[2], NULL);
    k->width = g_ascii_strtod(f[3], NULL);
    k->height = g_ascii_strtod(f[4], NULL);
    gboolean words = !*f[7] || flags & 4;
    if (!words) {
      ui_pictured(GTK_BUTTON(k->go), f[7]);
      gtk_widget_set_tooltip_text(k->go, f[6]);
      gtk_accessible_update_property(GTK_ACCESSIBLE(k->go), GTK_ACCESSIBLE_PROPERTY_LABEL, f[6], -1);
    } else {
      GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4), *l = gtk_label_new(k->style == 'f' && !*f[6] ? f[9] : f[6]);
      if (k->style == 'f' && !*f[6]) gtk_widget_add_css_class(l, "dim-label");
      if (*f[7] && *ui_icon(f[7]) != '=') gtk_box_append(GTK_BOX(row), gtk_image_new_from_icon_name(ui_icon(f[7])));
      gtk_label_set_ellipsize(GTK_LABEL(l), PANGO_ELLIPSIZE_END);
      gtk_box_append(GTK_BOX(row), l);
      gtk_widget_set_halign(row, k->style == 'f' ? GTK_ALIGN_START : GTK_ALIGN_CENTER);
      gtk_button_set_child(GTK_BUTTON(k->go), row);
    }
    if (flags & 1) gtk_widget_set_state_flags(k->go, GTK_STATE_FLAG_CHECKED, FALSE);
    else gtk_widget_unset_state_flags(k->go, GTK_STATE_FLAG_CHECKED);
    gtk_widget_set_sensitive(k->w, !(flags & 2));
  }
  for (guint i = c->controls->len; i-- > 0;)
    if (!((Control *)c->controls->pdata[i])->kept) g_ptr_array_remove_index(c->controls, i);
  gtk_widget_queue_allocate(GTK_WIDGET(c));
}

static void canvas_measure(GtkWidget *w, GtkOrientation o, int across, int *least, int *natural, int *b, int *c) {
  (void)across;
  LimenCanvas *v = (LimenCanvas *)w;
  int a, e;
  if (v->text) gtk_widget_measure(v->text, o, -1, &a, &e, NULL, NULL);   /* GTK wants it asked */
  for (guint i = 0; v->controls && i < v->controls->len; i++) gtk_widget_measure(((Control *)v->controls->pdata[i])->w, o, -1, &a, &e, NULL, NULL);
  *least = *natural = o == GTK_ORIENTATION_HORIZONTAL ? 120 : 80;
  *b = *c = -1;
}
static void canvas_styled(LimenCanvas *c) { ui_board_style(&c->board, ui_is_dark(GTK_WIDGET(c))); }
static void canvas_allocate(GtkWidget *w, int width, int height, int baseline) {
  (void)baseline;
  LimenCanvas *c = (LimenCanvas *)w;
  if (c->text) {
    int wide, tall;
    gtk_widget_measure(c->text, GTK_ORIENTATION_HORIZONTAL, -1, &wide, NULL, NULL, NULL);
    gtk_widget_measure(c->text, GTK_ORIENTATION_VERTICAL, -1, &tall, NULL, NULL, NULL);
    gtk_widget_size_allocate(c->text, &(GtkAllocation){ (int)c->x, (int)c->y, MAX((int)c->width, wide), MAX((int)c->height, tall) }, -1);
  }
  for (guint i = 0; c->controls && i < c->controls->len; i++) {
    Control *k = c->controls->pdata[i];
    int wide, tall;
    gtk_widget_measure(k->w, GTK_ORIENTATION_HORIZONTAL, -1, &wide, NULL, NULL, NULL);
    gtk_widget_measure(k->w, GTK_ORIENTATION_VERTICAL, -1, &tall, NULL, NULL, NULL);
    gtk_widget_size_allocate(k->w, &(GtkAllocation){ (int)k->x, (int)k->y, MAX((int)k->width, wide), MAX((int)k->height, tall) }, -1);
  }
  if (c->menu) gtk_popover_present(GTK_POPOVER(c->menu));
  canvas_styled(c);
  ui_board_size(&c->board, width, height);
}
static void canvas_draw(GtkWidget *w, GtkSnapshot *snap) {
  LimenCanvas *c = (LimenCanvas *)w;
  int width = gtk_widget_get_width(w), height = gtk_widget_get_height(w);
  if (c->s && width > 0 && height > 0) {
    cairo_t *k = gtk_snapshot_append_cairo(snap, &GRAPHENE_RECT_INIT(0, 0, (float)width, (float)height));
    cairo_set_line_cap(k, CAIRO_LINE_CAP_ROUND);
    cairo_set_line_join(k, CAIRO_LINE_JOIN_ROUND);
    sketch_marks(w, c->s, k);
    cairo_destroy(k);
  }
  for (guint i = 0; c->controls && i < c->controls->len; i++) gtk_widget_snapshot_child(w, ((Control *)c->controls->pdata[i])->w, snap);
  if (c->text) gtk_widget_snapshot_child(w, c->text, snap);
}
static void canvas_map(GtkWidget *w) {
  GTK_WIDGET_CLASS(limen_canvas_parent_class)->map(w);
  if (((LimenCanvas *)w)->unmet) canvas_focus((LimenCanvas *)w);
}
static void canvas_menu_gone(LimenCanvas *c) {
  if (c->menu) gtk_widget_unparent(c->menu);
  c->menu = NULL;
}
static void canvas_dispose(GObject *o) {
  LimenCanvas *c = (LimenCanvas *)o;
  if (c->telling) g_source_remove(c->telling);
  if (c->held) g_source_remove(c->held);
  c->telling = c->held = 0;
  canvas_rest(c);
  canvas_menu_gone(c);
  g_clear_pointer(&c->text, gtk_widget_unparent);
  g_clear_pointer(&c->controls, g_ptr_array_unref);
  G_OBJECT_CLASS(limen_canvas_parent_class)->dispose(o);
}
static void canvas_finalize(GObject *o) {
  LimenCanvas *c = (LimenCanvas *)o;
  ui_sketch_free(c->s);
  g_strfreev(c->takes);
  G_OBJECT_CLASS(limen_canvas_parent_class)->finalize(o);
}
static void limen_canvas_init(LimenCanvas *c) {
  GtkWidget *w = GTK_WIDGET(c);
  g_signal_connect_object(gtk_widget_get_settings(w), "notify::gtk-application-prefer-dark-theme", G_CALLBACK(canvas_styled), c, G_CONNECT_SWAPPED);
  gtk_widget_set_focusable(w, TRUE);
  gtk_widget_set_overflow(w, GTK_OVERFLOW_HIDDEN);
  GtkEventController *k = gtk_event_controller_key_new();
  GtkIMContext *im = gtk_im_multicontext_new();
  gtk_im_context_set_client_widget(im, w);
  gtk_event_controller_key_set_im_context(GTK_EVENT_CONTROLLER_KEY(k), im);
  g_signal_connect(im, "commit", G_CALLBACK(on_typed), c);
  g_object_unref(im);
  g_signal_connect(k, "key-pressed", G_CALLBACK(on_key), c);
  gtk_widget_add_controller(w, k);
  GtkGesture *g = gtk_gesture_drag_new();
  g_signal_connect(g, "drag-begin", G_CALLBACK(on_down), c);
  g_signal_connect(g, "drag-update", G_CALLBACK(on_drag), c);
  g_signal_connect(g, "drag-end", G_CALLBACK(on_up), c);
  gtk_widget_add_controller(w, GTK_EVENT_CONTROLLER(g));
  g = gtk_gesture_click_new();
  gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(g), GDK_BUTTON_SECONDARY);
  g_signal_connect(g, "pressed", G_CALLBACK(on_aside), c);
  gtk_widget_add_controller(w, GTK_EVENT_CONTROLLER(g));
  GtkEventController *s = gtk_event_controller_scroll_new(GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES | GTK_EVENT_CONTROLLER_SCROLL_KINETIC);
  g_signal_connect(s, "scroll", G_CALLBACK(on_wheel), c);
  g_signal_connect(s, "decelerate", G_CALLBACK(on_glide), c);
  gtk_widget_add_controller(w, s);
  s = gtk_event_controller_motion_new();
  g_signal_connect(s, "enter", G_CALLBACK(on_over), c);
  g_signal_connect(s, "motion", G_CALLBACK(on_over), c);
  g_signal_connect(s, "leave", G_CALLBACK(on_leave), c);
  gtk_widget_add_controller(w, s);
}
static void limen_canvas_class_init(LimenCanvasClass *k) {
  GtkWidgetClass *w = GTK_WIDGET_CLASS(k);
  w->measure = canvas_measure;
  w->map = canvas_map;
  w->size_allocate = canvas_allocate;
  w->snapshot = canvas_draw;
  G_OBJECT_CLASS(k)->dispose = canvas_dispose;
  G_OBJECT_CLASS(k)->finalize = canvas_finalize;
  gtk_widget_class_set_accessible_role(w, GTK_ACCESSIBLE_ROLE_GROUP);
}
/* ---------- an editor ---------- */

/* What it holds and what is selected, in bytes, once for the several signals
   that one change gives. */
static void on_selected(Ui *u);
static void on_offers(Ui *u);
static gboolean on_offer_key(GtkEventControllerKey *c, guint key, guint code, GdkModifierType with, gpointer d);
/* once the text is laid out and where it scrolls to: u may be gone by then */
static gboolean on_settled(gpointer id) {
  Ui *u = g_hash_table_lookup(ui_all, id);
  if (u && u->kind == 'e') { on_selected(u); on_offers(u); }
  return G_SOURCE_REMOVE;
}
static void write_settles(Ui *u) {
  g_timeout_add(60, on_settled, GINT_TO_POINTER(u->id));
  g_timeout_add(350, on_settled, GINT_TO_POINTER(u->id));   /* scrolling glides */
}
static gboolean write_tell(gpointer p) {
  Ui *u = p;
  u->later = 0;
  write_settles(u);
  GtkTextBuffer *b = gtk_text_view_get_buffer(GTK_TEXT_VIEW(u->inner));
  GtkTextIter start, end, from, to;
  gtk_text_buffer_get_bounds(b, &start, &end);
  gtk_text_buffer_get_selection_bounds(b, &from, &to);
  char *text = gtk_text_buffer_get_text(b, &start, &end, TRUE);
  glong a = g_utf8_offset_to_pointer(text, gtk_text_iter_get_offset(&from)) - text, z = g_utf8_offset_to_pointer(text, gtk_text_iter_get_offset(&to)) - text;
  size_t n = strlen(text) + 64;
  char *s = g_malloc(n);
  snprintf(s, n, "%ld %ld %s", a, z, text);
  ui_event(u->id, u->seq, u->texts, s);
  g_free(s);
  g_free(text);
  return G_SOURCE_REMOVE;
}
static void text_changed(GtkWidget *t);
static void write_changed(Ui *u) {
  if (ui_applying) return;
  u->seq++;
  if (!u->later) u->later = g_idle_add_full(G_PRIORITY_HIGH, write_tell, u, NULL);
}
static void on_wrote(GtkTextBuffer *b, gpointer u) {
  (void)b;
  text_changed(((Ui *)u)->inner);
  write_changed(u);
  if (!ui_applying) ((Ui *)u)->typed = ((Ui *)u)->seq;
}
static void on_mark(GtkTextBuffer *b, GtkTextIter *at, GtkTextMark *m, gpointer u) {
  (void)at;
  if (m == gtk_text_buffer_get_insert(b) || m == gtk_text_buffer_get_selection_bound(b)) write_changed(u);
}
/* The text, of which only what differs changes, so that the rest stays where
   it is and the change can be undone, and what is selected: f as for K. */
static void write_place(Ui *u, char **f, gboolean late) {
  if (late && !u->fresh) return;
  GtkTextView *t = GTK_TEXT_VIEW(u->inner);
  GtkTextBuffer *b = gtk_text_view_get_buffer(t);
  const char *new = f[7];
  GtkTextIter from, to;
  gboolean fresh = u->fresh, changed = fresh;
  if (fresh) {
    if (u->later) g_source_remove(u->later);
    u->later = 0;
    u->fresh = FALSE;
    gtk_text_buffer_set_text(b, new, -1);   /* and nothing to undo */
  } else {
    gtk_text_buffer_get_bounds(b, &from, &to);
    char *old = gtk_text_buffer_get_text(b, &from, &to, TRUE);
    size_t a = strlen(old), z = strlen(new), head = 0, tail = 0;
    if (a != z || memcmp(old, new, a)) {
      changed = TRUE;
      while (head < a && head < z && old[head] == new[head]) head++;
      while (head && ((unsigned char)old[head] & 0xc0) == 0x80) head--;
      while (head && ((unsigned char)new[head] & 0xc0) == 0x80) head--;
      while (tail < a - head && tail < z - head && old[a - 1 - tail] == new[z - 1 - tail]) tail++;
      while (tail && ((unsigned char)new[z - tail] & 0xc0) == 0x80) tail--;
      gtk_text_buffer_get_iter_at_offset(b, &from, (int)g_utf8_pointer_to_offset(old, old + head));
      gtk_text_buffer_get_iter_at_offset(b, &to, (int)g_utf8_pointer_to_offset(old, old + a - tail));
      gtk_text_buffer_begin_user_action(b);
      gtk_text_buffer_delete(b, &from, &to);
      gtk_text_buffer_insert(b, &from, new + head, (int)(z - head - tail));
      gtk_text_buffer_end_user_action(b);
    }
    g_free(old);
  }
  size_t n = strlen(new);
  gtk_text_buffer_get_iter_at_offset(b, &from, (int)g_utf8_pointer_to_offset(new, new + CLAMP(atoll(f[4]), 0, (gint64)n)));
  gtk_text_buffer_get_iter_at_offset(b, &to, (int)g_utf8_pointer_to_offset(new, new + CLAMP(atoll(f[5]), 0, (gint64)n)));
  GtkTextIter had_from, had_to;
  gtk_text_buffer_get_selection_bounds(b, &had_from, &had_to);
  if (!changed && !(gtk_text_iter_equal(&from, &had_from) && gtk_text_iter_equal(&to, &had_to))) changed = TRUE;
  gtk_text_buffer_select_range(b, &to, &from);
  if (changed) {   /* what is in sight already stays where it is */
    GdkRectangle at, seen;
    gtk_text_buffer_get_iter_at_mark(b, &from, gtk_text_buffer_get_insert(b));
    gtk_text_view_get_iter_location(t, &from, &at);
    gtk_text_view_get_visible_rect(t, &seen);
    if (seen.height > 0 && (at.y < seen.y || at.y + at.height > seen.y + seen.height))
      gtk_text_view_scroll_to_mark(t, gtk_text_buffer_get_insert(b), 0.02, FALSE, 0, 0);
  }
  write_settles(u);
}

/* The view of an editor: with pictures in place of parts of its text, a line
   along some paragraphs, and its lines no wider than they should be. */
typedef struct { int at; double w, h, drop, left; UiSketch *s; } LimenShown;   /* `left` is where its line starts, when it does so */
typedef struct { int from, to; GdkRGBA color; } LimenSide;
typedef struct { GtkTextView parent; Ui *of; GArray *shown, *sides; double measure, size; int margin; char *hint;
  GArray *spans; gboolean spanned;   /* where its parts are, in letters */
  int grip, to, line_x, line_y, zone;   /* the part whose grip is there, or -1; and, while it is moved, what it goes before */
  double at_x, at_y;   /* the pointer, in the view */
  gboolean held, moved; guint pulls; } LimenText;
typedef struct { GtkTextViewClass parent; } LimenTextClass;
G_DEFINE_TYPE(LimenText, limen_text, GTK_TYPE_TEXT_VIEW)
enum { UI_GRIPS = 46 };   /* the room beside the text for a grip and an arrow */
/* the letters of a line, from its baseline up and down */
static void text_tall(GtkWidget *w, double size, double *up, double *down, double *wide) {
  PangoLayout *l = gtk_widget_create_pango_layout(w, "x");
  PangoFontDescription *f = pango_font_description_copy(pango_context_get_font_description(pango_layout_get_context(l)));
  pango_font_description_set_family(f, ui_code_family());
  if (size > 0) pango_font_description_set_absolute_size(f, size * PANGO_SCALE);
  pango_layout_set_font_description(l, f);
  int tw, th, base = pango_layout_get_baseline(l);
  pango_layout_get_size(l, &tw, &th);
  *up = (double)base / PANGO_SCALE;
  *down = (double)(th - base) / PANGO_SCALE;
  *wide = (double)tw / PANGO_SCALE;
  pango_font_description_free(f);
  g_object_unref(l);
}
static void grip_draw(LimenText *x, GtkSnapshot *snap);
static void grip_new(LimenText *x);
static void grip_away(LimenText *x);
static void given_new(LimenText *x);
static void given_paste(GtkTextView *t);
static void text_layer(GtkTextView *t, GtkTextViewLayer layer, GtkSnapshot *snap) {
  LimenText *x = (LimenText *)t;
  GtkTextBuffer *b = gtk_text_view_get_buffer(t);
  GtkTextIter i;
  GdkRectangle r, seen;
  gtk_text_view_get_visible_rect(t, &seen);
  if (layer == GTK_TEXT_VIEW_LAYER_BELOW_TEXT) {
    for (guint k = 0; k < x->sides->len; k++) {
      LimenSide *e = &g_array_index(x->sides, LimenSide, k);
      int y, h;
      gtk_text_buffer_get_iter_at_offset(b, &i, e->from);
      gtk_text_view_get_line_yrange(t, &i, &y, &h);
      int top = y;
      gtk_text_buffer_get_iter_at_offset(b, &i, e->to);
      gtk_text_view_get_line_yrange(t, &i, &y, &h);
      gtk_snapshot_append_color(snap, &e->color, &GRAPHENE_RECT_INIT((float)x->margin, (float)top, 3, (float)(y + h - top)));
    }
    if (x->hint && *x->hint && !gtk_text_buffer_get_char_count(b)) {
      PangoLayout *l = gtk_widget_create_pango_layout(GTK_WIDGET(t), x->hint);
      PangoFontDescription *f = pango_font_description_copy(pango_context_get_font_description(pango_layout_get_context(l)));
      pango_font_description_set_family(f, ui_code_family());
      if (x->size > 0) pango_font_description_set_absolute_size(f, x->size * PANGO_SCALE);
      pango_layout_set_font_description(l, f);
      pango_font_description_free(f);
      pango_layout_set_width(l, MAX(gtk_widget_get_width(GTK_WIDGET(t)) - 2 * x->margin, 1) * PANGO_SCALE);
      GdkRGBA c;
      gtk_widget_get_color(GTK_WIDGET(t), &c);
      c.alpha *= 0.45f;
      gtk_text_buffer_get_start_iter(b, &i);
      gtk_text_view_get_iter_location(t, &i, &r);
      gtk_snapshot_save(snap);
      gtk_snapshot_translate(snap, &GRAPHENE_POINT_INIT((float)x->margin, (float)r.y));
      gtk_snapshot_append_layout(snap, l, &c);
      gtk_snapshot_restore(snap);
      g_object_unref(l);
    }
    return;
  }
  for (guint k = 0; k < x->shown->len; k++) {
    LimenShown *e = &g_array_index(x->shown, LimenShown, k);
    gtk_text_buffer_get_iter_at_offset(b, &i, e->at);
    gtk_text_view_get_iter_location(t, &i, &r);
    if (r.y > seen.y + seen.height + e->h || r.y + r.height + e->h < seen.y) continue;
    if (e->left >= 0) r.x = x->margin + (int)e->left;   /* GTK is wrong about it after what is not seen */
    double up, down, wide;
    text_tall(GTK_WIDGET(t), 0, &up, &down, &wide);
    if (!r.height) r.height = (int)(up + down);
    double y = r.y + (r.height - up - down) + up - (e->h - e->drop);
    if (r.height > up + down + 1) y = r.y + r.height * up / (up + down) - (e->h - e->drop);
    cairo_t *c = gtk_snapshot_append_cairo(snap, &GRAPHENE_RECT_INIT((float)r.x, (float)y, (float)e->w, (float)e->h));
    cairo_translate(c, r.x, y);
    cairo_set_line_cap(c, CAIRO_LINE_CAP_ROUND);
    cairo_set_line_join(c, CAIRO_LINE_JOIN_ROUND);
    sketch_marks(GTK_WIDGET(t), e->s, c);
    cairo_destroy(c);
  }
  grip_draw(x, snap);
}
static void text_margins(LimenText *x, int width) {
  Win *w = ui_win_of(GTK_WIDGET(x));
  int least = w && w->parts && w->parts->len ? UI_GRIPS : UI_CARD_SIDE;
  int m = x->measure > 0 ? MAX((int)((width - x->measure) / 2), least) : least;
  if (m == x->margin) return;
  x->margin = m;
  gtk_text_view_set_left_margin(GTK_TEXT_VIEW(x), m);
  gtk_text_view_set_right_margin(GTK_TEXT_VIEW(x), m);
}
static void text_allocate(GtkWidget *w, int width, int height, int baseline) {
  text_margins((LimenText *)w, width);
  GTK_WIDGET_CLASS(limen_text_parent_class)->size_allocate(w, width, height, baseline);
}
static void text_empty(LimenText *x) {
  for (guint k = 0; k < x->shown->len; k++) ui_sketch_free(g_array_index(x->shown, LimenShown, k).s);
  g_array_set_size(x->shown, 0);
  g_array_set_size(x->sides, 0);
}
static void text_gone(GObject *o) {
  LimenText *x = (LimenText *)o;
  text_empty(x);
  g_array_unref(x->shown);
  g_array_unref(x->sides);
  g_array_unref(x->spans);
  if (x->pulls) g_source_remove(x->pulls);
  g_free(x->hint);
  G_OBJECT_CLASS(limen_text_parent_class)->finalize(o);
}
/* A press on a look that leads somewhere is the program's. */
static void text_pressed(GtkGestureClick *g, int n, double px, double py, gpointer w) {
  (void)n;
  LimenText *x = w;
  GtkTextView *t = w;
  int bx, by, trailing;
  GtkTextIter i;
  gtk_text_view_window_to_buffer_coords(t, GTK_TEXT_WINDOW_WIDGET, (int)px, (int)py, &bx, &by);
  if (!gtk_text_view_get_iter_at_position(t, &i, &trailing, bx, by)) return;
  GtkTextTag *leads = gtk_text_tag_table_lookup(gtk_text_buffer_get_tag_table(gtk_text_view_get_buffer(t)), "leads");
  if (!leads || !gtk_text_iter_has_tag(&i, leads) || !x->of) return;
  gtk_gesture_set_state(GTK_GESTURE(g), GTK_EVENT_SEQUENCE_CLAIMED);
  if (!gtk_text_iter_starts_tag(&i, leads)) gtk_text_iter_backward_to_tag_toggle(&i, leads);
  GtkTextIter start;
  gtk_text_buffer_get_start_iter(gtk_text_view_get_buffer(t), &start);
  char *before = gtk_text_buffer_get_text(gtk_text_view_get_buffer(t), &start, &i, TRUE), at[24];
  snprintf(at, sizeof at, "%zu", strlen(before));
  g_free(before);
  ui_event(x->of->id, x->of->seq, -1 - x->of->texts, at);
}
static void limen_text_init(LimenText *x) {
  x->shown = g_array_new(FALSE, TRUE, sizeof(LimenShown));
  x->sides = g_array_new(FALSE, TRUE, sizeof(LimenSide));
  GtkGesture *g = gtk_gesture_click_new();
  gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(g), GTK_PHASE_CAPTURE);
  g_signal_connect(g, "pressed", G_CALLBACK(text_pressed), x);
  gtk_widget_add_controller(GTK_WIDGET(x), GTK_EVENT_CONTROLLER(g));
  grip_new(x);
  given_new(x);
}
static void limen_text_class_init(LimenTextClass *c) {
  GTK_TEXT_VIEW_CLASS(c)->paste_clipboard = given_paste;
  GTK_TEXT_VIEW_CLASS(c)->snapshot_layer = text_layer;
  GTK_WIDGET_CLASS(c)->size_allocate = text_allocate;
  G_OBJECT_CLASS(c)->finalize = text_gone;
}

/* ---------- the parts of a text, by hand ---------- */

/* Beside the part that the pointer is over, in the margin: a grip to take it
   by, and an arrow for one that folds. One that is folded has its arrow
   always. All of it is drawn with the text, at its left. */
typedef struct { gint64 from, to; char fold; } Part;   /* fold: '+' for one that is open, '-' for one that is not */
typedef struct { int a, z; } Span;
static Part *part_of(LimenText *x, int i) {
  Win *w = ui_win_of(GTK_WIDGET(x));
  return w && w->parts && i >= 0 && i < (int)w->parts->len ? &g_array_index(w->parts, Part, i) : NULL;
}
/* The letters of part i, or FALSE when the text is another by now. All are
   found at once, until the text or its parts change. */
static gboolean part_span(LimenText *x, int i, Span *is) {
  Win *w = ui_win_of(GTK_WIDGET(x));
  if (!part_of(x, i)) return FALSE;
  if (!x->spanned) {
    GtkTextBuffer *b = gtk_text_view_get_buffer(GTK_TEXT_VIEW(x));
    GtkTextIter from, to;
    gtk_text_buffer_get_bounds(b, &from, &to);
    char *text = gtk_text_buffer_get_text(b, &from, &to, TRUE);
    gint64 n = (gint64)strlen(text);
    int *at = g_new(int, n + 1), k = 0;
    for (gint64 j = 0; j <= n; j++) {
      at[j] = k;
      if (j < n && ((unsigned char)text[j + 1] & 0xc0) != 0x80) k++;
    }
    g_array_set_size(x->spans, 0);
    for (guint j = 0; j < w->parts->len; j++) {
      Part *p = &g_array_index(w->parts, Part, j);
      Span s = { -1, -1 };
      if (p->from >= 0 && p->to >= p->from && p->from <= n) s = (Span){ at[p->from], at[MIN(p->to, n)] };
      g_array_append_val(x->spans, s);
    }
    g_free(at);
    g_free(text);
    x->spanned = TRUE;
  }
  *is = g_array_index(x->spans, Span, i);
  return is->a >= 0;
}
/* Where it is: its top and bottom, the middle of its first line's letters, and
   where they start. */
static void part_box(LimenText *x, Span s, int *top, int *bottom, int *middle, int *left) {
  GtkTextView *t = GTK_TEXT_VIEW(x);
  GtkTextBuffer *b = gtk_text_view_get_buffer(t);
  GtkTextTag *unseen = gtk_text_tag_table_lookup(gtk_text_buffer_get_tag_table(b), "unseen");
  GtkTextIter i;
  GdkRectangle r;
  int y, h;
  gtk_text_buffer_get_iter_at_offset(b, &i, s.a);
  gtk_text_view_get_line_yrange(t, &i, &y, &h);
  /* the letters that are seen first, past a sign that is not */
  while (unseen && gtk_text_iter_get_offset(&i) < s.z && gtk_text_iter_has_tag(&i, unseen)) gtk_text_iter_forward_char(&i);
  gtk_text_view_get_iter_location(t, &i, &r);
  *middle = r.y + r.height / 2;
  for (guint k = 0; k < x->shown->len; k++) {
    LimenShown *e = &g_array_index(x->shown, LimenShown, k);
    if (e->at == gtk_text_iter_get_offset(&i) && e->h - e->drop > 40) *middle = MAX(y + 14, r.y + r.height - (int)(e->h - e->drop) + 8);
  }
  *left = MAX(r.x, x->margin);
  *top = MAX(y, *middle - 14);
  gtk_text_buffer_get_iter_at_offset(b, &i, s.z);
  gtk_text_view_get_line_yrange(t, &i, &y, &h);
  *bottom = MAX(y + h, *top + 1);
}
/* the innermost part at that height, or -1 */
static int part_at(LimenText *x, int by) {
  int is = -1, top, bottom, middle, left;
  Span s;
  for (int i = 0; part_span(x, i, &s); i++) {
    part_box(x, s, &top, &bottom, &middle, &left);
    if (top > by) break;
    if (by < bottom) is = i;
  }
  return is;
}
static void grip_chevron(cairo_t *c, double x, double y, gboolean down) {
  if (down) { cairo_move_to(c, x - 3.5, y - 1.8); cairo_line_to(c, x, y + 1.8); cairo_line_to(c, x + 3.5, y - 1.8); }
  else { cairo_move_to(c, x - 1.8, y - 3.5); cairo_line_to(c, x + 1.8, y); cairo_line_to(c, x - 1.8, y + 3.5); }
  cairo_set_line_width(c, 1.5);
  cairo_stroke(c);
}
static cairo_t *grip_ink(LimenText *x, GtkSnapshot *snap, int left, int middle, int wide) {
  UiMark m = { 0 };
  m.color = UI_FAINT;
  m.much = 1;
  GdkRGBA ink = sketch_color(GTK_WIDGET(x), &m);
  cairo_t *c = gtk_snapshot_append_cairo(snap, &GRAPHENE_RECT_INIT((float)left, (float)middle - 11, (float)wide, 22));
  gdk_cairo_set_source_rgba(c, &ink);
  cairo_set_line_cap(c, CAIRO_LINE_CAP_ROUND);
  cairo_set_line_join(c, CAIRO_LINE_JOIN_ROUND);
  return c;
}
static void grip_draw(LimenText *x, GtkSnapshot *snap) {
  GtkTextView *t = GTK_TEXT_VIEW(x);
  Part *p;
  Span s;
  GdkRectangle seen;
  int top, bottom, middle, left;
  if (!part_of(x, 0)) return;
  gtk_text_view_get_visible_rect(t, &seen);
  for (int i = 0; (p = part_of(x, i)); i++) {
    if (p->fold != '-' || !part_span(x, i, &s)) continue;
    part_box(x, s, &top, &bottom, &middle, &left);
    if (middle + 11 < seen.y) continue;
    if (middle - 11 > seen.y + seen.height) break;
    cairo_t *c = grip_ink(x, snap, x->margin - 20, middle, 18);
    grip_chevron(c, x->margin - 12, middle, FALSE);
    cairo_destroy(c);
  }
  if (!(p = part_of(x, x->grip)) || !part_span(x, x->grip, &s)) return;
  part_box(x, s, &top, &bottom, &middle, &left);
  if (x->moved) {
    int bx, by, wide = gtk_widget_get_width(GTK_WIDGET(x)) - 2 * x->margin;
    UiMark m = { 0 };
    m.color = UI_PAPER;
    m.much = 0.6;
    GdkRGBA veil = sketch_color(GTK_WIDGET(x), &m);
    m.color = UI_ACCENT;
    m.much = 1;
    GdkRGBA line = sketch_color(GTK_WIDGET(x), &m);
    gtk_snapshot_append_color(snap, &veil, &GRAPHENE_RECT_INIT((float)x->margin, (float)top, (float)MAX(wide, 1), (float)(bottom - top)));
    gtk_snapshot_append_color(snap, &line, &GRAPHENE_RECT_INIT((float)x->line_x, (float)x->line_y - 1.5f, (float)MAX(x->margin + wide - x->line_x, 20), 3));
    gtk_text_view_window_to_buffer_coords(t, GTK_TEXT_WINDOW_WIDGET, (int)x->at_x, (int)x->at_y, &bx, &by);
    middle = by;
  }
  cairo_t *c = grip_ink(x, snap, x->margin - 42, middle, 40);
  for (int i = 0; i < 6; i++) { cairo_arc(c, x->margin - 32.8 + 5 * (i % 2), middle - 4.8 + 5 * (i / 2), 1.2, 0, 2 * G_PI); cairo_fill(c); }
  if (p->fold == '+') grip_chevron(c, x->margin - 12, middle, TRUE);
  cairo_destroy(c);
}
/* the pointer's shape: over the text, a grip and an arrow, and with one held */
static void grip_shape(LimenText *x, int zone) {
  static const char *const names[] = { "text", "grab", "default", "grabbing" };
  if (zone == x->zone) return;
  x->zone = zone;
  gtk_widget_set_cursor_from_name(GTK_WIDGET(x), names[zone]);
}
static void grip_away(LimenText *x) {
  if (x->pulls) g_source_remove(x->pulls);
  x->pulls = 0;
  x->held = x->moved = FALSE;
  x->grip = -1;
  grip_shape(x, 0);
  gtk_widget_queue_draw(GTK_WIDGET(x));
}
static void text_changed(GtkWidget *t) {
  LimenText *x = (LimenText *)t;
  x->spanned = FALSE;
  if (x->grip >= 0) grip_away(x);
}
static void grip_over(LimenText *x, double px, double py) {
  x->at_x = px;
  x->at_y = py;
  if (x->held || !part_of(x, 0)) return;
  int bx, by;
  gtk_text_view_window_to_buffer_coords(GTK_TEXT_VIEW(x), GTK_TEXT_WINDOW_WIDGET, (int)px, (int)py, &bx, &by);
  int is = part_at(x, by);
  if (is != x->grip) gtk_widget_queue_draw(GTK_WIDGET(x));
  x->grip = is;
  grip_shape(x, is < 0 || bx < x->margin - 42 || bx >= x->margin - 2 ? 0 : bx < x->margin - 21 ? 1 : 2);
}
static void on_grip_over(GtkEventControllerMotion *g, double px, double py, gpointer x) { (void)g; grip_over(x, px, py); }
static void on_grip_left(GtkEventControllerMotion *g, gpointer p) { (void)g; LimenText *x = p; if (!x->held && x->grip >= 0) grip_away(x); }
/* where what is held would go: before each part but those in it, and after them all */
static void grip_pull(LimenText *x) {
  Span own, s;
  int bx, by, near = G_MAXINT, end = 0, top, bottom, middle, left;
  if (!part_span(x, x->grip, &own)) { grip_away(x); return; }
  gtk_text_view_window_to_buffer_coords(GTK_TEXT_VIEW(x), GTK_TEXT_WINDOW_WIDGET, (int)x->at_x, (int)x->at_y, &bx, &by);
  x->to = -1;
  for (int i = 0; part_span(x, i, &s); i++) {
    part_box(x, s, &top, &bottom, &middle, &left);
    end = MAX(end, bottom);
    if ((s.a > own.a && s.a < own.z) || ABS(top - by) >= near) continue;
    near = ABS(top - by);
    x->to = i;
    x->line_y = top;
    x->line_x = left;
  }
  if (ABS(end - by) < near || by > end) { x->to = -1; x->line_y = end; x->line_x = x->margin; }
  gtk_widget_queue_draw(GTK_WIDGET(x));
}
/* held over an edge, the text comes along */
static gboolean grip_pulls(gpointer p) {
  LimenText *x = p;
  if (!x->moved) return G_SOURCE_CONTINUE;
  GtkAdjustment *a = gtk_scrollable_get_vadjustment(GTK_SCROLLABLE(x));
  double high = gtk_widget_get_height(GTK_WIDGET(x)), over = x->at_y < 20 ? x->at_y - 20 : x->at_y > high - 20 ? x->at_y - high + 20 : 0;
  if (over) {
    gtk_adjustment_set_value(a, gtk_adjustment_get_value(a) + CLAMP(over, -30, 30));
    grip_pull(x);
  }
  if (x->held) return G_SOURCE_CONTINUE;
  x->pulls = 0;
  return G_SOURCE_REMOVE;
}
static void on_grip_down(GtkGestureDrag *g, double px, double py, gpointer p) {
  LimenText *x = p;
  grip_over(x, px, py);
  Part *is = part_of(x, x->grip);
  if (!is || !x->zone || (x->zone == 2 && is->fold != '+' && is->fold != '-')) {
    gtk_gesture_set_state(GTK_GESTURE(g), GTK_EVENT_SEQUENCE_DENIED);
    return;
  }
  gtk_gesture_set_state(GTK_GESTURE(g), GTK_EVENT_SEQUENCE_CLAIMED);
  if (x->zone == 2) { ui_event(-16, ui_win_of(GTK_WIDGET(x))->id, is->from, "fold"); return; }
  x->held = TRUE;
  x->moved = FALSE;
  if (!x->pulls) x->pulls = g_timeout_add(40, grip_pulls, x);
}
static void on_grip_pulled(GtkGestureDrag *g, double dx, double dy, gpointer p) {
  LimenText *x = p;
  double px, py;
  if (!x->held || !gtk_gesture_drag_get_start_point(g, &px, &py) || (!x->moved && hypot(dx, dy) < 4)) return;
  x->at_x = px + dx;
  x->at_y = py + dy;
  x->moved = TRUE;
  grip_shape(x, 3);
  grip_pull(x);
}
static void on_grip_up(GtkGestureDrag *g, double dx, double dy, gpointer p) {
  (void)g; (void)dx; (void)dy;
  LimenText *x = p;
  if (!x->held) return;
  gboolean moved = x->moved;
  Part *is = part_of(x, x->grip), *to = part_of(x, x->to);
  Span own;
  if (is && moved) {
    char what[40];
    snprintf(what, sizeof what, "move %lld", to ? (long long)to->from : -1LL);
    if (!to || to->from != is->from) ui_event(-16, ui_win_of(GTK_WIDGET(x))->id, is->from, what);
  } else if (is && part_span(x, x->grip, &own)) {   /* pressed alone it selects its part */
    GtkTextBuffer *b = gtk_text_view_get_buffer(GTK_TEXT_VIEW(x));
    GtkTextIter a, z;
    gtk_text_buffer_get_iter_at_offset(b, &a, own.a);
    gtk_text_buffer_get_iter_at_offset(b, &z, own.z);
    gtk_widget_grab_focus(GTK_WIDGET(x));
    gtk_text_buffer_select_range(b, &z, &a);
  }
  grip_away(x);
}
static void on_grip_lost(GtkGesture *g, GdkEventSequence *q, gpointer p) { (void)g; (void)q; if (((LimenText *)p)->held) grip_away(p); }
static void grip_new(LimenText *x) {
  x->spans = g_array_new(FALSE, FALSE, sizeof(Span));
  x->grip = -1;
  GtkEventController *over = gtk_event_controller_motion_new();
  g_signal_connect(over, "enter", G_CALLBACK(on_grip_over), x);
  g_signal_connect(over, "motion", G_CALLBACK(on_grip_over), x);
  g_signal_connect(over, "leave", G_CALLBACK(on_grip_left), x);
  gtk_widget_add_controller(GTK_WIDGET(x), over);
  GtkGesture *g = gtk_gesture_drag_new();
  gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(g), GTK_PHASE_CAPTURE);
  g_signal_connect(g, "drag-begin", G_CALLBACK(on_grip_down), x);
  g_signal_connect(g, "drag-update", G_CALLBACK(on_grip_pulled), x);
  g_signal_connect(g, "drag-end", G_CALLBACK(on_grip_up), x);
  g_signal_connect(g, "cancel", G_CALLBACK(on_grip_lost), x);
  gtk_widget_add_controller(GTK_WIDGET(x), GTK_EVENT_CONTROLLER(g));
}
static void ui_parts(Win *w, char **f, int n) {
  if (!w->parts) w->parts = g_array_new(FALSE, FALSE, sizeof(Part));
  g_array_set_size(w->parts, 0);
  for (int i = 0; i < n; i++) {
    Part p = { atoll(f[i * 3]), atoll(f[i * 3 + 1]), f[i * 3 + 2][0] };
    g_array_append_val(w->parts, p);
  }
  GHashTableIter it;
  gpointer v;
  g_hash_table_iter_init(&it, ui_all);
  while (g_hash_table_iter_next(&it, NULL, &v)) {
    Ui *u = v;
    if (u->kind != 'e' || ui_win_of(u->outer) != w) continue;
    ((LimenText *)u->inner)->spanned = FALSE;
    grip_away((LimenText *)u->inner);
    text_margins((LimenText *)u->inner, gtk_widget_get_width(u->inner));
  }
}

/* ---------- files that are dropped or pasted ---------- */

static Win *given_win(gpointer x) {
  Win *w = ui_win_of(GTK_WIDGET(x));
  return w && w->kinds && gtk_text_view_get_editable(GTK_TEXT_VIEW(x)) ? w : NULL;
}
/* Whether there are files, all of which end as the program says. */
static gboolean given_fits(Win *w, const GValue *v) {
  if (!G_VALUE_HOLDS(v, GDK_TYPE_FILE_LIST)) return G_VALUE_HOLDS(v, GDK_TYPE_TEXTURE) && g_value_get_object(v);
  GSList *all = g_value_get_boxed(v);
  for (GSList *l = all; l; l = l->next) {
    char *path = g_file_get_path(l->data), *end = path ? strrchr(path, '.') : NULL;
    char *low = end && !strchr(end, '/') ? g_ascii_strdown(end + 1, -1) : NULL;
    gboolean fits = low && g_strv_contains((const char *const *)w->kinds, low) && !strchr(path, '\n');
    g_free(low);
    g_free(path);
    if (!fits) return FALSE;
  }
  return all != NULL;
}
typedef struct { int win; GString *ids, *out; } Give;
static gboolean given_said(gpointer data) {
  Give *g = data;
  if (g->ids->len) ui_event(-15, g->win, 0, g->ids->str);
  else if (ui_window) gtk_widget_error_bell(ui_window);
  g_string_free(g->ids, TRUE);
  g_string_free(g->out, TRUE);
  g_free(g);
  return G_SOURCE_REMOVE;
}
/* those outside the sandbox, which the helper asks the user about */
static gpointer given_asks(gpointer data) {
  Give *g = data;
  for (const char *kind = "g";; kind = "h") {
    int64_t id = limen_ui_pick(kind, "", g->out->str, "");
    if (*limen_ui_file_kind(id) != 'f') break;
    g_string_append_printf(g->ids, " %lld", (long long)id);
  }
  g_idle_add(given_said, g);
  return NULL;
}
/* Says which they are, after what the text says of its caret. */
static void given_take(Win *w, const GValue *v) {
  Give *g = g_new0(Give, 1);
  g->win = w->id;
  g->ids = g_string_new("");
  g->out = g_string_new("");
  if (G_VALUE_HOLDS(v, GDK_TYPE_TEXTURE)) {
    GBytes *b = gdk_texture_save_to_png_bytes(g_value_get_object(v));
    gsize n;
    const void *bytes = g_bytes_get_data(b, &n);
    char *own = malloc(n);
    if (!own) abort();
    memcpy(own, bytes, n);
    g_bytes_unref(b);
    int id = ui_files_keep('f', -1, strdup("picture.png"));
    pthread_mutex_lock(&uf_mu);
    uf_files[id].data = own;
    uf_files[id].size = (int64_t)n;
    pthread_mutex_unlock(&uf_mu);
    g_string_append_printf(g->ids, "%d", id);
  } else for (GSList *l = g_value_get_boxed(v); l; l = l->next) {
    char *path = g_file_get_path(l->data), *name = g_path_get_basename(path);
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY);
    struct stat st;
    if (fd >= 0 && (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode))) { close(fd); fd = -1; }
    if (fd < 0) g_string_append_printf(g->out, "%s%s", g->out->len ? "\n" : "", path);
    else {
      fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK);
      g_string_append_printf(g->ids, " %d", ui_files_keep('f', fd, strdup(name)));
    }
    g_free(name);
    g_free(path);
  }
  if (g->out->len) g_thread_unref(g_thread_new("limen-ui-given", given_asks, g));
  else g_idle_add(given_said, g);
}
static gboolean given_has(Win *w, GdkContentFormats *f, gboolean *text) {
  f = gdk_content_formats_union_deserialize_gtypes(gdk_content_formats_ref(f));
  gboolean files = gdk_content_formats_contain_gtype(f, GDK_TYPE_FILE_LIST);
  gboolean picture = !files && gdk_content_formats_contain_gtype(f, GDK_TYPE_TEXTURE) && g_strv_contains((const char *const *)w->kinds, "png");
  *text = gdk_content_formats_contain_gtype(f, G_TYPE_STRING);
  gdk_content_formats_unref(f);
  return files || picture;
}
static gboolean on_given_near(GtkDropTarget *d, GdkDrop *drop, gpointer x) {
  (void)d;
  Win *w = given_win(x);
  gboolean text;
  return w && given_has(w, gdk_drop_get_formats(drop), &text) && (!text || gdk_content_formats_contain_gtype(gdk_drop_get_formats(drop), GDK_TYPE_FILE_LIST) || gdk_content_formats_contain_mime_type(gdk_drop_get_formats(drop), "text/uri-list"));
}
/* what it is comes while it is over the text, which then has it for itself */
static void on_given_known(GtkDropTarget *d, GParamSpec *s, gpointer x) {
  (void)s;
  const GValue *v = gtk_drop_target_get_value(d);
  Win *w = given_win(x);
  if (v && (!w || !given_fits(w, v))) gtk_drop_target_reject(d);
}
static gboolean on_given(GtkDropTarget *d, const GValue *v, double px, double py, gpointer x) {
  (void)d;
  Win *w = given_win(x);
  if (!w || !given_fits(w, v)) return FALSE;
  int bx, by;
  GtkTextIter i;
  gtk_text_view_window_to_buffer_coords(x, GTK_TEXT_WINDOW_WIDGET, (int)px, (int)py, &bx, &by);
  gtk_text_view_get_iter_at_location(x, &i, bx, by);
  gtk_text_buffer_place_cursor(gtk_text_view_get_buffer(x), &i);
  gtk_widget_grab_focus(x);
  given_take(w, v);
  return TRUE;
}
static void given_new(LimenText *x) {
  GtkDropTarget *d = gtk_drop_target_new(G_TYPE_INVALID, GDK_ACTION_COPY);
  gtk_drop_target_set_gtypes(d, (GType[]){ GDK_TYPE_FILE_LIST, GDK_TYPE_TEXTURE }, 2);
  gtk_drop_target_set_preload(d, TRUE);
  gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(d), GTK_PHASE_CAPTURE);   /* before the text's own */
  g_signal_connect(d, "accept", G_CALLBACK(on_given_near), x);
  g_signal_connect(d, "notify::value", G_CALLBACK(on_given_known), x);
  g_signal_connect(d, "drop", G_CALLBACK(on_given), x);
  gtk_widget_add_controller(GTK_WIDGET(x), GTK_EVENT_CONTROLLER(d));
}
static void given_text(GtkTextView *t) { GTK_TEXT_VIEW_CLASS(limen_text_parent_class)->paste_clipboard(t); }
static void given_pasted(GObject *o, GAsyncResult *r, gpointer x) {
  const GValue *v = gdk_clipboard_read_value_finish(GDK_CLIPBOARD(o), r, NULL);
  Win *w = given_win(x);
  if (w && v && given_fits(w, v)) given_take(w, v); else if (w) given_text(x);
  g_object_unref(x);
}
/* A picture with text beside it: a table copied from another program has both,
   and a browser's picture only its address. */
static void given_worded(GObject *o, GAsyncResult *r, gpointer x) {
  char *s = gdk_clipboard_read_text_finish(GDK_CLIPBOARD(o), r, NULL);
  if (s) g_strstrip(s);
  if (given_win(x) && (!s || !*s || ((g_str_has_prefix(s, "http://") || g_str_has_prefix(s, "https://")) && !strpbrk(s, " \t\n")))) gdk_clipboard_read_value_async(GDK_CLIPBOARD(o), GDK_TYPE_TEXTURE, G_PRIORITY_DEFAULT, NULL, given_pasted, g_object_ref(x));
  else if (given_win(x)) given_text(x);
  g_free(s);
  g_object_unref(x);
}
static void given_paste(GtkTextView *t) {
  Win *w = given_win(t);
  GdkClipboard *b = gtk_widget_get_clipboard(GTK_WIDGET(t));
  gboolean text = FALSE;
  if (!w || !given_has(w, gdk_clipboard_get_formats(b), &text)) { given_text(t); return; }
  GdkContentFormats *f = gdk_content_formats_union_deserialize_gtypes(gdk_content_formats_ref(gdk_clipboard_get_formats(b)));
  gboolean files = gdk_content_formats_contain_gtype(f, GDK_TYPE_FILE_LIST);
  gdk_content_formats_unref(f);
  if (!files && text) gdk_clipboard_read_text_async(b, NULL, given_worded, g_object_ref(t));
  else gdk_clipboard_read_value_async(b, files ? GDK_TYPE_FILE_LIST : GDK_TYPE_TEXTURE, G_PRIORITY_DEFAULT, NULL, given_pasted, g_object_ref(t));
}

/* A tag of that name, made when there is none yet. */
static GtkTextTag *write_tag(GtkTextBuffer *b, const char *name, gboolean *is_new) {
  GtkTextTag *tag = gtk_text_tag_table_lookup(gtk_text_buffer_get_tag_table(b), name);
  *is_new = !tag;
  return tag ? tag : gtk_text_buffer_create_tag(b, name, NULL);
}
/* How the text looks, by limen_ui_page.h. */
static void write_tint(Ui *u, const char *s, gboolean late) {
  if (late) { ui_event(-23, u->id, 0, ""); return; }
  LimenText *x = (LimenText *)u->inner;
  GtkTextBuffer *b = gtk_text_view_get_buffer(GTK_TEXT_VIEW(u->inner));
  GtkTextIter from, to, next;
  gboolean is_new;
  gtk_text_buffer_get_bounds(b, &from, &to);
  gtk_text_buffer_remove_all_tags(b, &from, &to);
  text_empty(x);
  UiPage g = ui_page(s);
  x->measure = g.measure;
  x->size = g.size;
  g_free(x->hint);
  x->hint = g_strndup(g.hint, g.len);
  gtk_widget_queue_draw(u->inner);
  text_margins(x, gtk_widget_get_width(u->inner));
  char *text = gtk_text_buffer_get_text(b, &from, &to, TRUE);
  gint64 n = (gint64)strlen(text), was = 0;
  int at = 0;
  if (g.size > 0) {   /* made first, so that every other goes over it */
    GtkTextTag *all = write_tag(b, "all", &is_new);
    g_object_set(all, "size-points", g.size * 0.75, NULL);
    gtk_text_buffer_apply_tag(b, all, &from, &to);
  }
  double up, down, wide;
  text_tall(u->inner, g.size, &up, &down, &wide);
  for (int k = 0; k < g.blocks; k++) {
    UiBlock *e = &g.block[k];
    if (e->to > n) continue;
    char *name = g_strdup_printf("block %g %g %d %g", e->inset, e->hang, e->ground.color, e->ground.much);
    GtkTextTag *tag = write_tag(b, name, &is_new);
    g_free(name);
    g_object_set(tag, "indent", (int)-e->hang, "accumulative-margin", TRUE, "left-margin", (int)(e->inset - e->hang), NULL);
    if (e->ground.much > 0) {
      GdkRGBA c = sketch_color(u->inner, &e->ground);
      g_object_set(tag, "paragraph-background-rgba", &c, NULL);
    }
    int a = (int)g_utf8_pointer_to_offset(text, text + e->from), z = (int)g_utf8_pointer_to_offset(text, text + e->to);
    gtk_text_buffer_get_iter_at_offset(b, &from, a);
    gtk_text_buffer_get_iter_at_offset(b, &to, z);
    gtk_text_iter_forward_char(&to);
    gtk_text_buffer_apply_tag(b, tag, &from, &to);
    if (e->before > 0) {
      name = g_strdup_printf("over %g", e->before);
      g_object_set(tag = write_tag(b, name, &is_new), "pixels-above-lines", (int)e->before, NULL);
      g_free(name);
      next = from;
      gtk_text_iter_forward_char(&next);
      gtk_text_buffer_apply_tag(b, tag, &from, &next);
    }
    if (e->after > 0) {
      name = g_strdup_printf("under %g", e->after);
      g_object_set(tag = write_tag(b, name, &is_new), "pixels-below-lines", (int)e->after + 3, NULL);
      g_free(name);
      gtk_text_buffer_get_iter_at_offset(b, &next, z);
      gtk_text_iter_set_line_offset(&next, 0);
      gtk_text_buffer_apply_tag(b, tag, &next, &to);
    }
    if (e->side.much > 0) {
      LimenSide d = { a, z, sketch_color(u->inner, &e->side) };
      g_array_append_val(x->sides, d);
    }
  }
  for (int k = 0, in = 0; k < g.looks; k++) {
    UiLook *l = &g.look[k];
    if (l->to > n) break;
    at += (int)g_utf8_pointer_to_offset(text + was, text + l->from);
    gtk_text_buffer_get_iter_at_offset(b, &from, at);
    int first = at;
    at += (int)g_utf8_pointer_to_offset(text + l->from, text + l->to);
    gtk_text_buffer_get_iter_at_offset(b, &to, at);
    was = l->to;
    if (l->flags & 8) gtk_text_buffer_apply_tag(b, write_tag(b, "leads", &is_new), &from, &to);
    if (l->shown == 2) {   /* the first letter, unseen, has the room of the picture */
      LimenShown d = { first, l->w, l->h, l->drop, -1, ui_sketch_shapes(l->drawn, l->drawn + l->len) };
      /* nothing of it is seen on the ground, and half the space beside a
         line's first letter is left out */
      UiMark ground = { 0 };
      ground.color = UI_PAPER;
      ground.much = 1;
      GdkRGBA none = sketch_color(u->inner, &ground);
      gint64 j = l->from;   /* past the space that is not seen */
      while (j > 0 && (text[j - 1] == ' ' || text[j - 1] == '\t')) j--;
      int edge = j == 0 || text[j - 1] == '\n';
      if (edge) d.left = 0;
      while (edge && in < g.blocks && g.block[in].to < l->from) in++;
      if (edge && in < g.blocks && g.block[in].from <= l->from) d.left = g.block[in].inset - g.block[in].hang;
      g_array_append_val(x->shown, d);
      char *name = g_strdup_printf("room %g %d", l->w, edge);
      GtkTextTag *tag = write_tag(b, name, &is_new);
      g_free(name);
      g_object_set(tag, "foreground-rgba", &none, "letter-spacing", (int)(MAX(l->w - wide, 0) * (edge ? 2 : 1) * PANGO_SCALE), NULL);
      next = from;
      gtk_text_iter_forward_char(&next);
      gtk_text_buffer_apply_tag(b, tag, &from, &next);
      int over = (int)MAX(l->h - l->drop - up, 0), under = (int)MAX(l->drop - down, 0);
      if (over || under) {
        name = g_strdup_printf("tall %d %d", over, under);
        g_object_set(tag = write_tag(b, name, &is_new), "pixels-above-lines", over, "pixels-below-lines", under + 3, NULL);
        g_free(name);
        GtkTextIter start = from;
        gtk_text_iter_set_line_offset(&start, 0);
        gtk_text_buffer_apply_tag(b, tag, &start, &next);
      }
      from = next;
    }
    if (l->shown) {
      GtkTextTag *tag = write_tag(b, "unseen", &is_new);
      if (is_new) g_object_set(tag, "invisible", TRUE, NULL);
      gtk_text_buffer_apply_tag(b, tag, &from, &to);
      continue;
    }
    GdkRGBA c = sketch_color(u->inner, &l->ink);
    char *name = g_strdup_printf("%d %g %g %d %d %g", l->ink.color, l->ink.much, l->size, l->flags & 7, l->ground.color, l->ground.much);
    GtkTextTag *tag = write_tag(b, name, &is_new);
    g_free(name);
    g_object_set(tag, "foreground-rgba", &c, NULL);
    if (l->ground.much > 0) {
      GdkRGBA under = sketch_color(u->inner, &l->ground);
      g_object_set(tag, "background-rgba", &under, NULL);
    }
    if (is_new) {
      if (l->size > 0 && l->size != 1) g_object_set(tag, "scale", l->size, NULL);
      if (l->flags & 1) g_object_set(tag, "weight", PANGO_WEIGHT_BOLD, NULL);
      if (l->flags & 2) g_object_set(tag, "style", PANGO_STYLE_ITALIC, NULL);
      if (l->flags & 4) g_object_set(tag, "strikethrough", TRUE, NULL);
    }
    gtk_text_buffer_apply_tag(b, tag, &from, &to);
  }
  ui_page_free(&g);
  g_free(text);
  gtk_widget_queue_draw(u->inner);
}

/* The ground of a Group: a line between each of its nodes and the next. */
typedef struct { GtkBox parent; } LimenCard;
typedef struct { GtkBoxClass parent; } LimenCardClass;
G_DEFINE_TYPE(LimenCard, limen_card, GTK_TYPE_BOX)
static void card_draw(GtkWidget *w, GtkSnapshot *s) {
  GTK_WIDGET_CLASS(limen_card_parent_class)->snapshot(w, s);
  GdkRGBA c;
  gtk_style_context_get_color(gtk_widget_get_style_context(w), &c);
  c.alpha *= 0.12f;
  double was = -1;
  for (GtkWidget *k = gtk_widget_get_first_child(w); k; k = gtk_widget_get_next_sibling(k)) {
    graphene_rect_t r;
    if (!gtk_widget_should_layout(k) || !gtk_widget_compute_bounds(k, w, &r)) continue;
    if (was >= 0) gtk_snapshot_append_color(s, &c, &GRAPHENE_RECT_INIT(0, (float)round((was + r.origin.y) / 2), (float)gtk_widget_get_width(w), 1));
    was = r.origin.y + r.size.height;
  }
}
static void limen_card_init(LimenCard *c) { gtk_orientable_set_orientation(GTK_ORIENTABLE(c), GTK_ORIENTATION_VERTICAL); }
static void limen_card_class_init(LimenCardClass *c) { GTK_WIDGET_CLASS(c)->snapshot = card_draw; }

static GtkLayoutManager *row_new(int gap, gboolean least) {
  LimenRow *r = g_object_new(limen_row_get_type(), NULL);
  r->gap = gap;
  r->least = least;
  return GTK_LAYOUT_MANAGER(r);
}
/* what the theme puts between a tick and its words */
static int check_gap(void) {
  static int gap = -1;
  if (gap >= 0) return gap;
  GtkWidget *x = g_object_ref_sink(gtk_check_button_new_with_label("x")), *words = gtk_widget_get_last_child(x);
  int all, tick, own;
  gtk_widget_measure(words, GTK_ORIENTATION_HORIZONTAL, -1, NULL, &own, NULL, NULL);
  gtk_widget_measure(x, GTK_ORIENTATION_HORIZONTAL, -1, NULL, &all, NULL, NULL);
  gtk_widget_set_visible(words, FALSE);
  gtk_widget_measure(x, GTK_ORIENTATION_HORIZONTAL, -1, NULL, &tick, NULL, NULL);
  g_object_unref(x);
  return gap = MAX(all - tick - own, 0);
}
static void ui_new(int id, char kind) {
  Ui *u = g_new0(Ui, 1);
  u->id = id;
  u->kind = kind;
  GtkWidget *x = NULL;
  switch (kind) {
    case 'c': x = gtk_box_new(GTK_ORIENTATION_VERTICAL, UI_GAP); break;
    case 'g': {
      x = gtk_box_new(GTK_ORIENTATION_VERTICAL, UI_NEAR);
      GtkWidget *title = gtk_label_new("");
      gtk_label_set_xalign(GTK_LABEL(title), 0);
      gtk_label_set_ellipsize(GTK_LABEL(title), PANGO_ELLIPSIZE_END);
      gtk_widget_add_css_class(title, "limen-title");
      gtk_widget_set_visible(title, FALSE);
      gtk_box_append(GTK_BOX(x), title);
      u->inner = g_object_new(limen_card_get_type(), "spacing", UI_CARD_LINE * 2, "visible", FALSE, NULL);
      gtk_widget_add_css_class(u->inner, "limen-ground");
      gtk_widget_add_css_class(u->inner, "limen-card");
      gtk_widget_set_vexpand(u->inner, TRUE);
      gtk_widget_set_vexpand_set(x, TRUE);   /* that is for in here */
      g_object_set_data(G_OBJECT(u->inner), "limen-in", u);
      gtk_box_append(GTK_BOX(x), u->inner);
      break;
    }
    case 'r':
      x = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
      gtk_widget_set_layout_manager(x, row_new(UI_NEAR, FALSE));
      break;
    case 's':   /* up and down: what is inside is as wide as the window lets it */
      x = scrolled(NULL, 0);
      gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(x), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
      gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(x), TRUE);
      break;
    case 'h': case 'l': case 'n':
      x = gtk_label_new("");
      gtk_label_set_xalign(GTK_LABEL(x), 0);
      gtk_label_set_wrap(GTK_LABEL(x), TRUE);
      gtk_label_set_wrap_mode(GTK_LABEL(x), PANGO_WRAP_WORD_CHAR);
      if (kind != 'l') gtk_widget_add_css_class(x, kind == 'h' ? "limen-heading" : "limen-note");
      break;
    case 't': {
      u->inner = gtk_text_view_new();
      GtkTextView *t = GTK_TEXT_VIEW(u->inner);
      gtk_text_view_set_editable(t, FALSE);
      gtk_text_view_set_cursor_visible(t, FALSE);
      gtk_text_view_set_monospace(t, TRUE);
      gtk_text_view_set_wrap_mode(t, GTK_WRAP_WORD_CHAR);
      gtk_text_view_set_left_margin(t, UI_CARD_SIDE);
      gtk_text_view_set_right_margin(t, UI_CARD_SIDE);
      gtk_text_view_set_top_margin(t, 10);
      gtk_text_view_set_bottom_margin(t, 10);
      x = scrolled(u->inner, 120);
      u->end = TRUE;
      GtkAdjustment *a = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(x));
      g_signal_connect(a, "changed", G_CALLBACK(text_grew), u);
      g_signal_connect(a, "value-changed", G_CALLBACK(text_moved), u);
      break;
    }
    case 'e': {
      u->inner = g_object_new(limen_text_get_type(), NULL);
      ((LimenText *)u->inner)->of = u;
      GtkEventController *keys = gtk_event_controller_key_new();
      gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE);
      g_signal_connect(keys, "key-pressed", G_CALLBACK(on_offer_key), u);
      gtk_widget_add_controller(u->inner, keys);
      GtkTextView *t = GTK_TEXT_VIEW(u->inner);
      gtk_text_view_set_monospace(t, TRUE);
      gtk_text_view_set_wrap_mode(t, GTK_WRAP_WORD_CHAR);
      gtk_text_view_set_left_margin(t, UI_CARD_SIDE);
      gtk_text_view_set_right_margin(t, UI_CARD_SIDE);
      gtk_text_view_set_top_margin(t, 10);
      gtk_text_view_set_bottom_margin(t, 10);
      gtk_text_view_set_pixels_below_lines(t, 3);
      gtk_text_view_set_pixels_inside_wrap(t, 3);
      gtk_text_buffer_set_enable_undo(gtk_text_view_get_buffer(t), TRUE);
      g_signal_connect(gtk_text_view_get_buffer(t), "changed", G_CALLBACK(on_wrote), u);
      g_signal_connect(gtk_text_view_get_buffer(t), "mark-set", G_CALLBACK(on_mark), u);
      x = scrolled(u->inner, 120);
      gtk_widget_remove_css_class(x, "limen-ground");   /* it is the page */
      gtk_widget_add_css_class(x, "limen-page");
      break;
    }
    case 'a':
      x = gtk_button_new();
      gtk_widget_add_css_class(x, "flat");
      g_signal_connect(x, "clicked", G_CALLBACK(on_click), u);
      break;
    case 'b': x = gtk_button_new_with_label(""); g_signal_connect(x, "clicked", G_CALLBACK(on_click), u); break;
    case 'f':
      x = gtk_entry_new();
      g_signal_connect(x, "changed", G_CALLBACK(on_type), u);
      g_signal_connect(x, "activate", G_CALLBACK(on_enter), NULL);
      break;
    case 'k':
      x = gtk_check_button_new_with_label("");
      /* its own layout tries a dozen widths for words that wrap */
      gtk_widget_set_layout_manager(x, row_new(check_gap(), TRUE));
      g_signal_connect(x, "toggled", G_CALLBACK(on_check), u); break;
    case 'o':
      x = gtk_drop_down_new(G_LIST_MODEL(gtk_string_list_new(NULL)), NULL);
      g_signal_connect(x, "notify::selected", G_CALLBACK(on_choice), u);
      break;
    case 'p': x = gtk_progress_bar_new(); break;
    case 'i':
      x = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
      u->inner = g_object_new(limen_image_get_type(), NULL);
      gtk_widget_set_hexpand(u->inner, TRUE);
      gtk_widget_set_hexpand_set(x, TRUE);   /* that is for in here */
      gtk_box_append(GTK_BOX(x), u->inner);
      gtk_box_append(GTK_BOX(x), gtk_label_new(""));
      gtk_label_set_wrap(GTK_LABEL(gtk_widget_get_last_child(x)), TRUE);
      break;
    case 'd': {
      x = g_object_new(limen_image_get_type(), NULL);
      GtkGesture *g = gtk_gesture_click_new();
      g_signal_connect(g, "pressed", G_CALLBACK(on_spot), u);
      gtk_widget_add_controller(x, GTK_EVENT_CONTROLLER(g));
      g_object_set_data(G_OBJECT(x), "limen-spot", g);
      break;
    }
    case 'v':
      x = g_object_new(limen_canvas_get_type(), NULL);
      ((LimenCanvas *)x)->u = u;
      ((LimenCanvas *)x)->board.id = id;
      break;
    default: {   /* 'w' */
      GtkSingleSelection *m = gtk_single_selection_new(G_LIST_MODEL(gtk_string_list_new(NULL)));
      gtk_single_selection_set_autoselect(m, FALSE);
      gtk_single_selection_set_can_unselect(m, TRUE);
      g_signal_connect(m, "selection-changed", G_CALLBACK(on_row), u);
      GtkListItemFactory *f = gtk_signal_list_item_factory_new();
      g_signal_connect(f, "setup", G_CALLBACK(row_setup), NULL);
      g_signal_connect(f, "bind", G_CALLBACK(row_bind), NULL);
      u->inner = gtk_list_view_new(GTK_SELECTION_MODEL(m), f);
      x = scrolled(u->inner, 120);
      break;
    }
  }
  u->outer = g_object_ref_sink(x);
  if (!u->inner) u->inner = x;
  g_object_set_data(G_OBJECT(x), "limen-ui", u);
  g_hash_table_insert(ui_all, GINT_TO_POINTER(id), u);
}
static void ui_free(gpointer p) {
  Ui *u = p;
  if (u->later) g_source_remove(u->later);
  g_signal_handlers_disconnect_by_data(u->inner, u);
  if (u->kind == 'd') g_signal_handlers_disconnect_by_data(g_object_get_data(G_OBJECT(u->inner), "limen-spot"), u);
  if (u->kind == 't') g_signal_handlers_disconnect_by_data(gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(u->outer)), u);
  if (u->kind == 'e') g_signal_handlers_disconnect_by_data(gtk_text_view_get_buffer(GTK_TEXT_VIEW(u->inner)), u);
  if (u->kind == 'e') ((LimenText *)u->inner)->of = NULL;
  if (u->kind == 'w') g_signal_handlers_disconnect_by_data(gtk_list_view_get_model(GTK_LIST_VIEW(u->inner)), u);
  g_object_unref(u->outer);
  g_free(u);
}
static Ui *ui_get(const char *id) { return g_hash_table_lookup(ui_all, GINT_TO_POINTER(atoi(id))); }

/* only a widget that says so takes the space left, and along its container */
static void ui_place(Ui *u) {
  GtkWidget *p = gtk_widget_get_parent(u->outer);
  Ui *box = p ? g_object_get_data(G_OBJECT(p), "limen-in") : NULL;
  if (p && !box) box = g_object_get_data(G_OBJECT(p), "limen-ui");
  char in = box ? box->kind : 0;
  gtk_widget_set_hexpand(u->outer, u->grow && in == 'r');
  gtk_widget_set_vexpand(u->outer, u->grow && (in == 'c' || in == 'g'));
  gboolean small = strchr("abkoid", u->kind) != NULL, line = small || strchr("lhnfp", u->kind);
  if (u->kind == 'd') ((LimenImage *)u->inner)->grows = u->grow;
  /* a picture that grows has the whole width to grow into */
  gtk_widget_set_halign(u->outer, (in == 'c' || in == 'g') && small && !(strchr("id", u->kind) && u->grow) ? GTK_ALIGN_START : GTK_ALIGN_FILL);
  /* a Group in a Scroll, whose child has another parent, is as tall as what
     it holds */
  if (u->kind == 'g') gtk_widget_set_valign(u->outer, !in ? GTK_ALIGN_START : GTK_ALIGN_FILL);
  else gtk_widget_set_valign(u->outer, GTK_ALIGN_FILL);
  g_object_set_data(G_OBJECT(u->outer), "limen-middle", GINT_TO_POINTER(in == 'r' && line));
}
/* Whether it fills the window to its edges: there is an editor in it, beside or
   above other things, or a canvas above them. */
static gboolean ui_writes(Ui *u) {
  if (u->kind == 'e') return TRUE;
  if (u->kind != 'c' && u->kind != 'r') return FALSE;
  for (GtkWidget *k = gtk_widget_get_first_child(u->outer), *first = k; k; k = gtk_widget_get_next_sibling(k)) {
    Ui *in = g_object_get_data(G_OBJECT(k), "limen-ui");
    if (in && (ui_writes(in) || (in->kind == 'v' && u->kind == 'c' && k == first))) return TRUE;
  }
  return FALSE;
}
/* what is over or under one that goes to the edges keeps off them */
static void ui_keep_off(Ui *box) {
  if (box->kind != 'c') return;
  gboolean wide = ui_writes(box);
  for (GtkWidget *k = gtk_widget_get_first_child(box->outer); k; k = gtk_widget_get_next_sibling(k)) {
    Ui *u = g_object_get_data(G_OBJECT(k), "limen-ui");
    gboolean off = wide && u && u->kind != 'v' && !ui_writes(u);
    gtk_widget_set_margin_start(k, off ? UI_CARD_SIDE : 0);
    gtk_widget_set_margin_end(k, off ? UI_CARD_SIDE : 0);
    gtk_widget_set_margin_top(k, off && !gtk_widget_get_prev_sibling(k) ? 10 : 0);
    gtk_widget_set_margin_bottom(k, off && !gtk_widget_get_next_sibling(k) ? 10 : 0);
  }
}
/* once for all the changes of a batch: a column can get a thousand lines */
static GArray *ui_changed;
static void ui_moved(Ui *box) {
  if (box->kind != 'c' || box->moved) return;
  box->moved = TRUE;
  if (!ui_changed) ui_changed = g_array_new(FALSE, FALSE, sizeof(int));
  g_array_append_val(ui_changed, box->id);
}
static void ui_settle(void) {
  for (guint i = 0; ui_changed && i < ui_changed->len; i++) {
    Ui *box = g_hash_table_lookup(ui_all, GINT_TO_POINTER(g_array_index(ui_changed, int, i)));
    if (!box) continue;
    box->moved = FALSE;
    ui_keep_off(box);
  }
  if (ui_changed) g_array_set_size(ui_changed, 0);
}
static void ui_insert(Ui *p, Ui *u, int at) {
  if (p->kind == 's') {
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(p->outer), u->outer);
    /* as tall as it would be: a picture could be less, and would shrink and not scroll */
    gtk_scrollable_set_vscroll_policy(GTK_SCROLLABLE(gtk_scrolled_window_get_child(GTK_SCROLLED_WINDOW(p->outer))), GTK_SCROLL_NATURAL);
  } else {
    GtkWidget *before = NULL, *k = gtk_widget_get_first_child(p->inner);
    if (at >= p->kids) before = gtk_widget_get_last_child(p->inner);
    else for (int i = 0; i < at && k; i++) { before = k; k = gtk_widget_get_next_sibling(k); }
    p->kids++;
    gtk_box_insert_child_after(GTK_BOX(p->inner), u->outer, before);
    if (p->kind == 'g') gtk_widget_set_visible(p->inner, TRUE);
  }
  ui_place(u);
  ui_moved(p);
}
/* the numbers of a widget and of all it holds */
static void ui_forget(GtkWidget *x) {
  for (GtkWidget *k = gtk_widget_get_first_child(x), *next; k; k = next) {
    next = gtk_widget_get_next_sibling(k);
    ui_forget(k);
  }
  Ui *u = g_object_get_data(G_OBJECT(x), "limen-ui");
  if (!u) return;
  /* a window goes on pointing at its default button after that has gone */
  Win *w = u->def ? ui_win_of(x) : NULL;
  if (w && gtk_window_get_default_widget(GTK_WINDOW(w->window)) == u->inner) gtk_window_set_default_widget(GTK_WINDOW(w->window), NULL);
  g_hash_table_remove(ui_all, GINT_TO_POINTER(u->id));
}
static void ui_delete(Ui *p, Ui *u) {
  GtkWidget *x = g_object_ref(u->outer);
  ui_forget(x);
  if (p->kind == 's') gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(p->outer), NULL);
  else { gtk_box_remove(GTK_BOX(p->inner), x); p->kids--; }
  if (p->kind == 'g') gtk_widget_set_visible(p->inner, gtk_widget_get_first_child(p->inner) != NULL);
  g_object_unref(x);
  ui_moved(p);
}

static void ui_text(Ui *u, const char *s, gboolean more) {
  switch (u->kind) {
    case 'a': ui_worded(u->inner, s); break;
    case 'b': gtk_button_set_label(GTK_BUTTON(u->inner), s); break;
    case 'k':
      gtk_check_button_set_label(GTK_CHECK_BUTTON(u->inner), s);
      for (GtkWidget *k = gtk_widget_get_first_child(u->inner); k; k = gtk_widget_get_next_sibling(k))
        if (GTK_IS_LABEL(k)) {
          gtk_label_set_wrap(GTK_LABEL(k), TRUE);
          gtk_label_set_wrap_mode(GTK_LABEL(k), PANGO_WRAP_WORD_CHAR);
        }
      break;
    case 'f': {
      int at = gtk_editable_get_position(GTK_EDITABLE(u->inner));
      gtk_editable_set_text(GTK_EDITABLE(u->inner), s);
      gtk_editable_set_position(GTK_EDITABLE(u->inner), at);
      break;
    }
    case 't': {
      GtkTextBuffer *b = gtk_text_view_get_buffer(GTK_TEXT_VIEW(u->inner));
      if (more) {
        GtkTextIter it;
        gtk_text_buffer_get_end_iter(b, &it);
        gtk_text_buffer_insert(b, &it, s, -1);
      } else gtk_text_buffer_set_text(b, s, -1);
      break;
    }
    case 'g': {
      GtkWidget *title = gtk_widget_get_first_child(u->outer);
      gtk_label_set_text(GTK_LABEL(title), s);
      gtk_widget_set_visible(title, *s != 0);
      break;
    }
    case 'l': case 'h': case 'n': gtk_label_set_text(GTK_LABEL(u->inner), s); break;
    case 'd': case 'e': case 'v': gtk_accessible_update_property(GTK_ACCESSIBLE(u->inner), GTK_ACCESSIBLE_PROPERTY_LABEL, s, -1); break;
    case 'i':
      gtk_accessible_update_property(GTK_ACCESSIBLE(u->inner), GTK_ACCESSIBLE_PROPERTY_LABEL, s, -1);
      gtk_label_set_text(GTK_LABEL(gtk_widget_get_next_sibling(u->inner)), s);
      break;
  }
}
static void ui_value(Ui *u, int64_t v) {
  guint at = v < 0 ? GTK_INVALID_LIST_POSITION : (guint)v;
  switch (u->kind) {
    case 'b':   /* Enter presses it */
      u->def = v != 0;
      if (v) gtk_widget_add_css_class(u->inner, "limen-default"); else gtk_widget_remove_css_class(u->inner, "limen-default");
      break;
    case 'd': ((LimenImage *)u->inner)->hears = v != 0; break;
    case 'k': gtk_check_button_set_active(GTK_CHECK_BUTTON(u->inner), v != 0); break;
    case 'o': gtk_drop_down_set_selected(GTK_DROP_DOWN(u->inner), at); break;
    case 'p': gtk_progress_bar_set_fraction(GTK_PROGRESS_BAR(u->inner), (double)v / 1000); break;
    case 'w': gtk_single_selection_set_selected(GTK_SINGLE_SELECTION(gtk_list_view_get_model(GTK_LIST_VIEW(u->inner))), at); break;
  }
}

/* ---------- operations ---------- */

static gboolean ui_close(gpointer d) {
  (void)d;
  ui_applying = TRUE;   /* a widget that goes says nothing */
  if (ui_wins) g_hash_table_remove_all(ui_wins);
  ui_window = NULL;
  if (ui_all) g_hash_table_remove_all(ui_all);
  if (ui_waiting) g_source_remove(ui_waiting);
  ui_waiting = 0;
  ui_applying = FALSE;
  return G_SOURCE_REMOVE;
}
/* ---------- menus ---------- */

static char *ui_of_place;   /* the place whose menu it is: which, and its title */
static struct { const char *what; int row; char *title; } ui_of_asked;   /* and the widget's row */
static void on_menu(GSimpleAction *a, GVariant *v, gpointer text) {
  (void)v;
  int of = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(a), "limen-of"));
  /* the program says what is ticked */
  int from = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(a), "limen-canvas"));
  if (from == 3) {
    char *all = g_strconcat(ui_of_place, "\x1f", text, NULL);
    ui_event(-14, of, atoi(g_action_get_name(G_ACTION(a)) + 1), all);
    g_free(all);
    return;
  }
  if (from == 4) { ui_took(of, ui_of_asked.what, ui_of_asked.row, ui_of_asked.title, atoi(g_action_get_name(G_ACTION(a)) + 1), text); return; }
  ui_event(from == 5 ? -20 : from == 6 ? -22 : from == 2 ? -5 : from ? -7 : -4, of, atoi(g_action_get_name(G_ACTION(a)) + 1), text);
}
/* "shift+S" as GTK writes it, or NULL */
static char *ui_accel(const char *keys) {
  gboolean shift = FALSE, alt = FALSE;
  for (;; ) {
    if (g_ascii_strncasecmp(keys, "shift+", 6) == 0 && keys[6]) { shift = TRUE; keys += 6; }
    else if (g_ascii_strncasecmp(keys, "alt+", 4) == 0 && keys[4]) { alt = TRUE; keys += 4; }
    else break;
  }
  static const struct { const char *name; guint key; } arrows[] = { { "up", GDK_KEY_Up }, { "down", GDK_KEY_Down }, { "left", GDK_KEY_Left }, { "right", GDK_KEY_Right } };
  for (int i = 0; i < 4; i++)
    if (g_ascii_strcasecmp(keys, arrows[i].name) == 0) return gtk_accelerator_name(arrows[i].key, GDK_CONTROL_MASK | (shift ? GDK_SHIFT_MASK : 0) | (alt ? GDK_ALT_MASK : 0));
  gunichar c = g_utf8_get_char_validated(keys, -1);
  if (!*keys || c == (gunichar)-1 || c == (gunichar)-2 || *g_utf8_next_char(keys)) return NULL;
  return gtk_accelerator_name(gdk_unicode_to_keyval(g_unichar_tolower(c)),
                              GDK_CONTROL_MASK | (shift ? GDK_SHIFT_MASK : 0) | (alt ? GDK_ALT_MASK : 0));
}
/* The user is in a text: cut, copy, paste and the rest are the text's, also
   when it has nothing to copy. One to read is only copied. */
static gboolean ui_in_text(GtkWidget *w, const char *key) {
  static const char *const own[] = { "<Control>x", "<Control>v", "<Control>z", "<Shift><Control>z", "<Control>c", "<Control>a", NULL };
  GtkRoot *r = gtk_widget_get_root(w);
  GtkWidget *f = r ? gtk_root_get_focus(r) : NULL;
  gboolean reads = GTK_IS_TEXT_VIEW(f) && !gtk_text_view_get_editable(GTK_TEXT_VIEW(f));
  return (GTK_IS_TEXT(f) || GTK_IS_TEXT_VIEW(f)) && g_strv_contains(own + (reads ? 4 : 0), key);
}
static gboolean on_accel(GtkWidget *w, GVariant *v, gpointer p) {
  (void)v;
  char **a = p;   /* the action, and its keys */
  return ui_in_text(w, a[1]) || gtk_widget_activate_action(w, a[0], NULL);
}
static int ui_of_bar;   /* 2: the menu is one of the toolbar's, 3: of a place of the sidebar, 4: of a widget or its row, 5: of a button under what is written over the sidebar, 6: of one at its foot */
/* The lines from *i to the menu's end, those between two "-" a section. They
   are of window w, or, without one, of canvas `of`, whose keys only show. */
static GMenu *ui_menu(Win *w, int of, char **f, int n, int *i, GSimpleActionGroup *acts) {
  GMenu *menu = g_menu_new(), *part = g_menu_new();
  for (; *i < n; (*i)++) {
    char **e = f + *i * 4;
    if (e[0][0] == '>') break;
    if (e[0][0] == '-') {
      g_menu_append_section(menu, NULL, G_MENU_MODEL(part));
      g_object_unref(part);
      part = g_menu_new();
      continue;
    }
    /* an underscore in GTK's text is for a key */
    char **parts = g_strsplit(e[1], "_", -1), *text = g_strjoinv("__", parts);
    g_strfreev(parts);
    if (e[0][0] == '<') {
      (*i)++;
      /* GTK knows a menu's pages by their titles: one that is there already
         has signs after it that are not seen */
      GString *own = g_string_new(text);
      for (int k = 0; k < *i - 1; k++) if (f[k * 4][0] == '<' && !strcmp(f[k * 4 + 1], e[1])) g_string_append(own, "\342\200\213");
      GMenu *sub = ui_menu(w, of, f, n, i, acts);
      g_menu_append_submenu(part, own->str, G_MENU_MODEL(sub));
      g_string_free(own, TRUE);
      g_object_unref(sub);
    } else {
      char name[32], full[40];
      snprintf(name, sizeof name, "i%d", *i);
      snprintf(full, sizeof full, "%s.%s", w ? "menu" : "own", name);
      GSimpleAction *a = e[0][0] == 'k' ? g_simple_action_new_stateful(name, NULL, g_variant_new_boolean(strchr(e[3], 't') != NULL)) : g_simple_action_new(name, NULL);
      g_object_set_data(G_OBJECT(a), "limen-of", GINT_TO_POINTER(of));
      g_object_set_data(G_OBJECT(a), "limen-canvas", GINT_TO_POINTER(w ? 0 : ui_of_bar ? ui_of_bar : 1));
      g_simple_action_set_enabled(a, strchr(e[3], 'u') != NULL);
      g_signal_connect_data(a, "activate", G_CALLBACK(on_menu), g_strdup(e[1]), (GClosureNotify)(void (*)(void))g_free, 0);
      g_action_map_add_action(G_ACTION_MAP(acts), G_ACTION(a));
      g_object_unref(a);
      GMenuItem *it = g_menu_item_new(text, full);
      char *accel = ui_accel(e[2]);
      if (accel) {
        g_menu_item_set_attribute(it, "accel", "s", accel);
        const char *both[] = { full, accel, NULL };
        if (w) gtk_shortcut_controller_add_shortcut(GTK_SHORTCUT_CONTROLLER(w->keys),
          gtk_shortcut_new(gtk_shortcut_trigger_parse_string(accel), gtk_callback_action_new(on_accel, g_strdupv((char **)both), (GDestroyNotify)g_strfreev)));
      }
      g_free(accel);
      g_menu_append_item(part, it);
      g_object_unref(it);
    }
    g_free(text);
  }
  g_menu_append_section(menu, NULL, G_MENU_MODEL(part));
  g_object_unref(part);
  return menu;
}
static void ui_menus(Win *w, char **f, int n) {
  if (w->bar) gtk_box_remove(GTK_BOX(w->page), w->bar);
  if (w->keys) gtk_widget_remove_controller(w->window, w->keys);
  w->bar = NULL;
  w->keys = NULL;
  w->acts = NULL;
  if (!n) { gtk_widget_insert_action_group(w->window, "menu", NULL); return; }
  w->keys = gtk_shortcut_controller_new();
  gtk_widget_add_controller(w->window, w->keys);
  GSimpleActionGroup *acts = g_simple_action_group_new();
  GMenu *bar = g_menu_new();
  for (int i = 0; i < n; i++) {
    char *title = f[i * 4 + 1];
    i++;
    GMenu *m = ui_menu(w, w->id, f, n, &i, acts);
    g_menu_append_submenu(bar, title, G_MENU_MODEL(m));
    g_object_unref(m);
  }
  w->acts = G_ACTION_GROUP(acts);
  gtk_widget_insert_action_group(w->window, "menu", w->acts);
  g_object_unref(acts);
  w->bar = gtk_popover_menu_bar_new_from_model(G_MENU_MODEL(bar));
  g_object_unref(bar);
  gtk_box_prepend(GTK_BOX(w->page), w->bar);
}
/* the menu of a canvas, where it was asked for */
static gboolean ui_popped(gpointer c) { canvas_menu_gone(c); g_object_unref(c); return G_SOURCE_REMOVE; }
static void on_popped(GtkPopover *p, gpointer c) { (void)p; g_idle_add(ui_popped, g_object_ref(c)); }   /* the line's action comes after */
static void ui_pop(LimenCanvas *c, char **f, int n) {
  canvas_menu_gone(c);
  GSimpleActionGroup *acts = g_simple_action_group_new();
  int i = 0;
  GMenu *m = ui_menu(NULL, c->u->id, f, n, &i, acts);
  gtk_widget_insert_action_group(GTK_WIDGET(c), "own", G_ACTION_GROUP(acts));
  g_object_unref(acts);
  c->menu = gtk_popover_menu_new_from_model(G_MENU_MODEL(m));
  g_object_unref(m);
  gtk_widget_set_parent(c->menu, GTK_WIDGET(c));
  gtk_popover_set_has_arrow(GTK_POPOVER(c->menu), FALSE);
  gtk_widget_set_halign(c->menu, GTK_ALIGN_START);
  gtk_popover_set_pointing_to(GTK_POPOVER(c->menu), &(GdkRectangle){ (int)c->askx, (int)c->asky, 1, 1 });
  g_signal_connect(c->menu, "closed", G_CALLBACK(on_popped), c);
  gtk_popover_popup(GTK_POPOVER(c->menu));
}

/* ---------- toolbar and sidebar ---------- */

/* one that turns another off speaks for both; one alone also turns itself off */
static void on_mode(GtkToggleButton *b, gpointer text) {
  Win *w = ui_win_of(GTK_WIDGET(b));
  if (w && !ui_applying && (gtk_toggle_button_get_active(b) || g_object_get_data(G_OBJECT(b), "limen-alone"))) ui_event(-5, w->id, GPOINTER_TO_INT(g_object_get_data(G_OBJECT(b), "limen-line")), text);
}
static void on_tool(GtkButton *b, gpointer text) {
  Win *w = ui_win_of(GTK_WIDGET(b));
  if (w) ui_event(-5, w->id, GPOINTER_TO_INT(g_object_get_data(G_OBJECT(b), "limen-line")), text);
}
/* The buttons are kept while only what can be used changes, so that the one
   under the pointer stays the one being pressed. */
static void on_marked(GtkButton *b, gpointer text) {
  Win *w = ui_win_of(GTK_WIDGET(b));
  if (w) ui_event(-10, w->id, GPOINTER_TO_INT(g_object_get_data(G_OBJECT(b), "limen-line")), text);
}
/* The field in the toolbar stays the same one while the toolbar changes around
   it, as it does with what is found. */
static void on_seek(GtkEditable *e, gpointer w) { if (!ui_applying) ui_event(-8, ((Win *)w)->id, 1, gtk_editable_get_text(e)); }
static void on_seek_end(GtkSearchEntry *e, gpointer w) { (void)w; gtk_editable_set_text(GTK_EDITABLE(e), ""); }
static GtkWidget *ui_seeker(Win *w, const char *hint) {
  if (!w->seeker) {
    w->seeker = g_object_ref_sink(gtk_search_entry_new());
    gtk_editable_set_width_chars(GTK_EDITABLE(w->seeker), 18);
    gtk_widget_set_valign(w->seeker, GTK_ALIGN_CENTER);
    g_signal_connect(w->seeker, "changed", G_CALLBACK(on_seek), w);
    g_signal_connect(w->seeker, "stop-search", G_CALLBACK(on_seek_end), w);
  }
  gtk_search_entry_set_placeholder_text(GTK_SEARCH_ENTRY(w->seeker), hint);
  gtk_accessible_update_property(GTK_ACCESSIBLE(w->seeker), GTK_ACCESSIBLE_PROPERTY_LABEL, hint, -1);
  return w->seeker;
}
static void ui_seek(Win *w, char **f, int n) {
  if (!w->seeker) return;
  if (n < 2) { w->seeks = 0; return; }
  if (strcmp(gtk_editable_get_text(GTK_EDITABLE(w->seeker)), f[0])) gtk_editable_set_text(GTK_EDITABLE(w->seeker), f[0]);
  int times = atoi(f[1]);
  if (times != w->seeks) gtk_widget_grab_focus(w->seeker);
  w->seeks = times;
}
/* What a tool is known by: one whose words are beside its picture is another. */
static char *ui_tool_is(char **f) { return g_strconcat(f[0], f[1], strchr("ao", f[0][0]) && strchr(f[3], 'w') ? "\n\n" : "\n", f[2], NULL); }
/* a picture and the words beside it, and the arrow of what opens a menu */
static GtkWidget *ui_beside(const char *names, const char *text, gboolean opens) {
  GtkWidget *b = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, UI_NEAR), *x = gtk_label_new(text);
  const char *is = ui_icon(names);
  gtk_box_append(GTK_BOX(b), *is == '=' ? gtk_label_new(is + 1) : gtk_image_new_from_icon_name(is));
  gtk_label_set_ellipsize(GTK_LABEL(x), PANGO_ELLIPSIZE_END);
  gtk_label_set_max_width_chars(GTK_LABEL(x), 32);
  gtk_box_append(GTK_BOX(b), x);
  if (opens) gtk_box_append(GTK_BOX(b), gtk_image_new_from_icon_name("pan-down-symbolic"));
  return b;
}
static void ui_tools(Win *w, char **f, int n) {
  GPtrArray *had = g_object_get_data(G_OBJECT(w->head), "limen-tools");
  gboolean same = had && (int)had->len == n, trails = FALSE;
  for (int i = 0; same && i < n; i++) {
    const char *was = g_object_get_data(had->pdata[i], "limen-is");
    char *is = ui_tool_is(f + i * 4);
    same = strcmp(was, is) == 0;
    g_free(is);
  }
  for (int i = 0; i < n; i++) if (f[i * 4][0] == 'p') trails = TRUE;
  for (int i = 0; i < n; i++) if (f[i * 4][0] == 'o') same = FALSE;   /* what is ticked in it */
  if (!same) {
    /* the keys stay with the field, and what is selected in it */
    gboolean seeks = FALSE, keys = w->seeker && (gtk_widget_get_state_flags(w->seeker) & GTK_STATE_FLAG_FOCUS_WITHIN);
    int from = 0, to = 0;
    if (keys && !gtk_editable_get_selection_bounds(GTK_EDITABLE(w->seeker), &from, &to)) from = to = gtk_editable_get_position(GTK_EDITABLE(w->seeker));
    for (guint i = 0; had && i < had->len; i++) if (gtk_widget_get_parent(had->pdata[i])) gtk_header_bar_remove(GTK_HEADER_BAR(w->head), had->pdata[i]);
    had = g_ptr_array_new_with_free_func(g_object_unref);
    GtkWidget *first = NULL;   /* of a group */
    int ends = trails ? n : 0, in = 0;   /* where what stands at the window's end begins */
    gtk_header_bar_set_title_widget(GTK_HEADER_BAR(w->head), trails ? gtk_label_new("") : NULL);
    for (int i = 0; i < n; i++) {
      GtkWidget *b;
      gboolean mode = f[i * 4][0] == 'm';
      if (!mode) first = NULL;
      if (in) {   /* a line of the menu before it */
        b = gtk_label_new("");
        if (f[i * 4][0] == '<') in++; else if (f[i * 4][0] == '>') in--;
      } else if (f[i * 4][0] == 'p') {
        b = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
        gtk_widget_set_margin_start(b, 3);
        gboolean last = i + 1 == n || f[i * 4 + 4][0] != 'p';
        if (last) ends = i + 1;
        if (i && f[i * 4 - 4][0] == 'p') { GtkWidget *x = gtk_label_new("/"); gtk_widget_add_css_class(x, "dim-label"); gtk_box_append(GTK_BOX(b), x); }
        if (f[i * 4 + 1][0]) {
          GtkWidget *x = place_new();
          place_set(x, f[i * 4 + 1], f[i * 4 + 2], "");
          if (last) gtk_widget_add_css_class(x, "heading");
          gtk_box_append(GTK_BOX(b), x);
        } else {
          GtkWidget *x = gtk_label_new(f[i * 4 + 2]);
          gtk_widget_add_css_class(x, last ? "heading" : "dim-label");
          gtk_box_append(GTK_BOX(b), x);
        }
      } else if (f[i * 4][0] == 'o') {
        b = gtk_menu_button_new();
        const char *is = ui_icon(f[i * 4 + 1]);
        if (strchr(f[i * 4 + 3], 'w')) gtk_menu_button_set_child(GTK_MENU_BUTTON(b), ui_beside(f[i * 4 + 1], f[i * 4 + 2], TRUE));
        else if (*is == '=') gtk_menu_button_set_label(GTK_MENU_BUTTON(b), is + 1); else gtk_menu_button_set_icon_name(GTK_MENU_BUTTON(b), is);
        ui_worded(b, f[i * 4 + 2]);
        GSimpleActionGroup *acts = g_simple_action_group_new();
        int at = i + 1;
        ui_of_bar = 2;
        GMenu *m = ui_menu(NULL, w->id, f, n, &at, acts);
        ui_of_bar = 0;
        gtk_widget_insert_action_group(b, "own", G_ACTION_GROUP(acts));
        gtk_menu_button_set_menu_model(GTK_MENU_BUTTON(b), G_MENU_MODEL(m));
        g_object_unref(acts);
        g_object_unref(m);
        in = 1;
      }
      else if (f[i * 4][0] == 'f') { b = ui_seeker(w, f[i * 4 + 2]); seeks = TRUE; }
      else if (f[i * 4][0] == '-') { b = gtk_separator_new(GTK_ORIENTATION_VERTICAL); gtk_widget_add_css_class(b, "spacer"); }
      else {
        b = mode ? gtk_toggle_button_new() : gtk_button_new();
        if (mode && first) gtk_toggle_button_set_group(GTK_TOGGLE_BUTTON(b), GTK_TOGGLE_BUTTON(first));
        if (mode && !first && (i + 1 == n || f[i * 4 + 4][0] != 'm')) g_object_set_data(G_OBJECT(b), "limen-alone", b);
        if (mode) first = b;
        if (strchr(f[i * 4 + 3], 'w')) gtk_button_set_child(GTK_BUTTON(b), ui_beside(f[i * 4 + 1], f[i * 4 + 2], FALSE)); else ui_pictured(GTK_BUTTON(b), f[i * 4 + 1]);
        ui_worded(b, f[i * 4 + 2]);
        g_object_set_data(G_OBJECT(b), "limen-line", GINT_TO_POINTER(i));
        g_signal_connect_data(b, mode ? "toggled" : "clicked", mode ? G_CALLBACK(on_mode) : G_CALLBACK(on_tool), g_strdup(f[i * 4 + 2]), (GClosureNotify)(void (*)(void))g_free, 0);
      }
      g_object_set_data_full(G_OBJECT(b), "limen-is", ui_tool_is(f + i * 4), g_free);
      g_ptr_array_add(had, b);
    }
    /* the last is at the end */
    for (int i = 0; i < n; i++) g_object_ref_sink(had->pdata[i]);
    for (int i = 0; i < ends; i++) gtk_header_bar_pack_start(GTK_HEADER_BAR(w->head), had->pdata[i]);
    in = 0;
    for (int i = n - 1; i >= ends; i--) {
      char k = f[i * 4][0];
      if (k == '>') in++;
      if (!in) gtk_header_bar_pack_end(GTK_HEADER_BAR(w->head), had->pdata[i]);
      if (k == '<') in--;
      if (k == 'o') { in = 0; gtk_header_bar_pack_end(GTK_HEADER_BAR(w->head), had->pdata[i]); }
    }
    g_object_set_data_full(G_OBJECT(w->head), "limen-tools", had, (GDestroyNotify)g_ptr_array_unref);
    if (seeks && keys) {
      gtk_widget_grab_focus(w->seeker);
      gtk_editable_select_region(GTK_EDITABLE(w->seeker), from, to);
    }
    if (!seeks && w->seeker) { g_signal_handlers_disconnect_by_data(w->seeker, w); g_clear_object(&w->seeker); w->seeks = 0; }
  }
  for (int i = 0; i < n; i++) {
    if (f[i * 4][0] == 'a') gtk_widget_set_sensitive(had->pdata[i], strchr(f[i * 4 + 3], 'u') != NULL);
    /* also off again: a press turns it on, which the view may not have */
    if (f[i * 4][0] == 'm') gtk_toggle_button_set_active(had->pdata[i], strchr(f[i * 4 + 3], 't') != NULL);
  }
}
/* The bar beside what is selected in an editor. It stands in the text, over
   the first line selected or, at the text's top, under the last. */
static void on_selected(Ui *u) {
  GtkWidget *bar = g_object_get_data(G_OBJECT(u->inner), "limen-marks");
  Win *w = ui_win_of(u->outer);
  GtkTextView *t = GTK_TEXT_VIEW(u->inner);
  GtkTextIter a, b;
  gboolean on = w && w->marks_n && gtk_text_buffer_get_selection_bounds(gtk_text_view_get_buffer(t), &a, &b);
  if (!bar) {
    if (!on) return;
    bar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    static GtkCssProvider *css;
    if (!css) {
      css = gtk_css_provider_new();
      gtk_css_provider_load_from_data(css, ".limen-marks { background: @theme_bg_color; border: 1px solid alpha(@theme_fg_color, 0.18); border-radius: 9px; padding: 3px; box-shadow: 0 3px 10px alpha(black, 0.18); }"
        ".limen-marks button { min-width: 18px; min-height: 20px; padding: 3px 4px; border-radius: 6px; font-weight: 600; font-size: 12px; } .limen-marks button.limen-on { background: alpha(@theme_fg_color, 0.14); } .limen-marks separator { margin: 4px 3px; }", -1);
      gtk_style_context_add_provider_for_display(gdk_display_get_default(), GTK_STYLE_PROVIDER(css), GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    }
    gtk_widget_add_css_class(bar, "limen-marks");
    gtk_widget_set_cursor_from_name(bar, "default");
    gtk_text_view_add_overlay(t, bar, 0, 0);
    g_object_set_data(G_OBJECT(u->inner), "limen-marks", bar);
  }
  gtk_widget_set_visible(bar, on);
  if (!on) return;
  if (g_object_get_data(G_OBJECT(bar), "limen-as") != w->marks) {
    for (GtkWidget *k; (k = gtk_widget_get_first_child(bar));) gtk_box_remove(GTK_BOX(bar), k);
    for (int i = 0; i < w->marks_n; i++) {
      char **f = w->marks + i * 4;
      GtkWidget *x;
      if (f[0][0] == '-') x = gtk_separator_new(GTK_ORIENTATION_VERTICAL);
      else {
        x = gtk_button_new();
        ui_pictured(GTK_BUTTON(x), f[1]);
        ui_worded(x, f[2]);
        gtk_widget_add_css_class(x, "flat");
        if (strchr(f[3], 't')) gtk_widget_add_css_class(x, "limen-on");
        gtk_widget_set_sensitive(x, strchr(f[3], 'u') != NULL);
        gtk_widget_set_focusable(x, FALSE);   /* the text keeps the keys */
        gtk_widget_set_focus_on_click(x, FALSE);
        g_object_set_data(G_OBJECT(x), "limen-line", GINT_TO_POINTER(i));
        g_signal_connect_data(x, "clicked", G_CALLBACK(on_marked), g_strdup(f[2]), (GClosureNotify)(void (*)(void))g_free, 0);
      }
      gtk_box_append(GTK_BOX(bar), x);
    }
    g_object_set_data(G_OBJECT(bar), "limen-as", w->marks);
  }
  GdkRectangle first, last;
  gtk_text_view_get_iter_location(t, &a, &first);
  gtk_text_view_get_iter_location(t, &b, &last);
  int wide, high, room = gtk_widget_get_width(u->inner) - gtk_text_view_get_left_margin(t) - 8;
  gtk_widget_measure(bar, GTK_ORIENTATION_HORIZONTAL, -1, NULL, &wide, NULL, NULL);
  gtk_widget_measure(bar, GTK_ORIENTATION_VERTICAL, -1, NULL, &high, NULL, NULL);
  GdkRectangle seen;
  gtk_text_view_get_visible_rect(t, &seen);
  int x = first.x, y = first.y - high - 6;
  if (y < seen.y) y = last.y + last.height + 6;
  if (y + high > seen.y + seen.height) y = seen.y + 8;   /* both ends are out of sight */
  if (x > room - wide) x = MAX(room - wide, 0);
  gtk_text_view_move_overlay(t, bar, x, y);
}
static void ui_marks(Win *w, char **f, int n) {
  if (w->marks) g_strfreev(w->marks);
  w->marks = g_new0(char *, n * 4 + 1);
  for (int i = 0; i < n * 4; i++) w->marks[i] = g_strdup(f[i]);
  w->marks_n = n;
  GHashTableIter it;
  gpointer v;
  g_hash_table_iter_init(&it, ui_all);
  while (g_hash_table_iter_next(&it, NULL, &v)) {
    Ui *u = v;
    if (u->kind != 'e' || ui_win_of(u->outer) != w) continue;
    GtkWidget *bar = g_object_get_data(G_OBJECT(u->inner), "limen-marks");
    if (bar) g_object_set_data(G_OBJECT(bar), "limen-as", NULL);
    write_settles(u);
  }
}
/* What is offered at the caret of an editor: a list in the text, under the
   caret's line, or over it where there is no room. The text keeps the keys,
   and gives those that move in the list and choose. */
static void on_offered(GtkGestureClick *g, int n, double x, double y, gpointer u);
static void on_offers(Ui *u) {
  Win *w = ui_win_of(u->outer);
  GtkTextView *t = GTK_TEXT_VIEW(u->inner);
  GtkWidget *list = g_object_get_data(G_OBJECT(t), "limen-offers");
  gboolean on = w && w->offers_n;
  if (!list) {
    if (!on) return;
    list = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    static GtkCssProvider *css;
    if (!css) {
      css = gtk_css_provider_new();
      gtk_css_provider_load_from_data(css, ".limen-offers { background: @theme_bg_color; border: 1px solid alpha(@theme_fg_color, 0.18); border-radius: 9px; padding: 4px; box-shadow: 0 3px 10px alpha(black, 0.18); }"
        ".limen-offers > box { min-height: 28px; padding: 0 8px; border-radius: 6px; } .limen-offers > box.limen-on { background: alpha(@theme_fg_color, 0.1); }", -1);
      gtk_style_context_add_provider_for_display(gdk_display_get_default(), GTK_STYLE_PROVIDER(css), GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    }
    gtk_widget_add_css_class(list, "limen-offers");
    gtk_widget_set_cursor_from_name(list, "default");
    gtk_widget_set_size_request(list, 260, -1);
    gtk_text_view_add_overlay(t, list, 0, 0);
    g_object_set_data(G_OBJECT(t), "limen-offers", list);
    GtkGesture *g = gtk_gesture_click_new();
    gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(g), GTK_PHASE_CAPTURE);
    g_signal_connect(g, "pressed", G_CALLBACK(on_offered), u);
    gtk_widget_add_controller(list, GTK_EVENT_CONTROLLER(g));
  }
  gtk_widget_set_visible(list, on);
  if (!on) return;
  if (g_object_get_data(G_OBJECT(list), "limen-as") != w->offers) {
    for (GtkWidget *k; (k = gtk_widget_get_first_child(list));) gtk_box_remove(GTK_BOX(list), k);
    for (int i = 0; i < w->offers_n; i++) {
      GtkWidget *b = place_new();
      place_set(b, w->offers[i * 3], w->offers[i * 3 + 1], w->offers[i * 3 + 2]);
      gtk_widget_set_valign(b, GTK_ALIGN_FILL);
      gtk_box_append(GTK_BOX(list), b);
    }
    g_object_set_data(G_OBJECT(list), "limen-as", w->offers);
  }
  int i = 0;
  for (GtkWidget *k = gtk_widget_get_first_child(list); k; k = gtk_widget_get_next_sibling(k), i++)
    if (i == w->offer) gtk_widget_add_css_class(k, "limen-on"); else gtk_widget_remove_css_class(k, "limen-on");
  GtkTextBuffer *b = gtk_text_view_get_buffer(t);
  GtkTextIter at;
  GdkRectangle r, seen;
  gtk_text_buffer_get_iter_at_mark(b, &at, gtk_text_buffer_get_insert(b));
  gtk_text_view_get_iter_location(t, &at, &r);
  gtk_text_view_get_visible_rect(t, &seen);
  int wide, high, room = gtk_widget_get_width(u->inner) - gtk_text_view_get_left_margin(t) - 8;
  gtk_widget_measure(list, GTK_ORIENTATION_HORIZONTAL, -1, NULL, &wide, NULL, NULL);
  gtk_widget_measure(list, GTK_ORIENTATION_VERTICAL, -1, NULL, &high, NULL, NULL);
  int y = r.y + r.height + 6;
  if (y + high > seen.y + seen.height && r.y - high - 6 >= seen.y) y = r.y - high - 6;
  gtk_text_view_move_overlay(t, list, MIN(r.x, MAX(room - wide, 0)), y);
}
static void ui_offers(Win *w, char **f, int n) {
  g_strfreev(w->offers);
  w->offers = g_new0(char *, n * 3 + 1);
  for (int i = 0; i < n * 3; i++) w->offers[i] = g_strdup(f[i]);
  w->offers_n = n;
  w->offer = 0;
  GHashTableIter it;
  gpointer v;
  g_hash_table_iter_init(&it, ui_all);
  while (g_hash_table_iter_next(&it, NULL, &v)) {
    Ui *u = v;
    if (u->kind != 'e' || ui_win_of(u->outer) != w) continue;
    GtkWidget *list = g_object_get_data(G_OBJECT(u->inner), "limen-offers");
    if (list) g_object_set_data(G_OBJECT(list), "limen-as", NULL);
    if (list && !n) gtk_widget_set_visible(list, FALSE);
    write_settles(u);
  }
}
/* `i` is chosen, or none with -1: the list goes, and the program is told. */
static void ui_offer(Win *w, int i) {
  char *title = g_strdup(i >= 0 ? w->offers[i * 3 + 1] : "");
  ui_offers(w, NULL, 0);
  ui_event(-11, w->id, i, title);
  g_free(title);
}
static void on_offered(GtkGestureClick *g, int n, double x, double y, gpointer u) {
  (void)n;
  GtkWidget *list = gtk_event_controller_get_widget(GTK_EVENT_CONTROLLER(g)), *k = gtk_widget_pick(list, x, y, GTK_PICK_DEFAULT);
  gtk_gesture_set_state(GTK_GESTURE(g), GTK_EVENT_SEQUENCE_CLAIMED);
  while (k && gtk_widget_get_parent(k) != list) k = gtk_widget_get_parent(k);
  int i = 0;
  if (!k) return;
  while ((k = gtk_widget_get_prev_sibling(k))) i++;
  Win *w = ui_win_of(((Ui *)u)->outer);
  if (w && i < w->offers_n) ui_offer(w, i);
}
static gboolean on_offer_key(GtkEventControllerKey *c, guint key, guint code, GdkModifierType with, gpointer d) {
  (void)c; (void)code;
  Ui *u = d;
  Win *w = ui_win_of(u->outer);
  if (!w || !w->offers_n || with & (GDK_SHIFT_MASK | GDK_CONTROL_MASK | GDK_ALT_MASK)) return FALSE;
  switch (key) {
    case GDK_KEY_Down: w->offer = (w->offer + 1) % w->offers_n; break;
    case GDK_KEY_Up: w->offer = (w->offer + w->offers_n - 1) % w->offers_n; break;
    case GDK_KEY_Return: case GDK_KEY_KP_Enter: case GDK_KEY_Tab: ui_offer(w, w->offer); return TRUE;
    case GDK_KEY_Escape: ui_offer(w, -1); return TRUE;
    default: return FALSE;
  }
  on_offers(u);
  return TRUE;
}
static void on_place(GtkListBox *l, GtkListBoxRow *row, gpointer d) {
  (void)l;
  Win *w = d;
  if (row && !ui_applying) ui_event(-6, w->id, gtk_list_box_row_get_index(row), g_object_get_data(G_OBJECT(row), "limen-title"));
}
/* The menu of a place: the program is asked for its lines, and it shows where
   the other button went down. */
static double ui_place_x, ui_place_y;
static void on_place_asked(GtkGestureClick *g, int times, double x, double y, gpointer d) {
  (void)g; (void)times;
  Win *w = d;
  GtkListBoxRow *row = gtk_list_box_get_row_at_y(GTK_LIST_BOX(w->side), (int)y);
  const char *title = row ? g_object_get_data(G_OBJECT(row), "limen-title") : NULL;
  if (!title || !strchr(title, 5)) return;
  ui_place_x = x;
  ui_place_y = y;
  ui_event(-13, w->id, gtk_list_box_row_get_index(row), title);
}
static gboolean place_menu_gone(gpointer m) { if (gtk_widget_get_parent(m)) gtk_widget_unparent(m); g_object_unref(m); return G_SOURCE_REMOVE; }
static void on_place_menu_closed(GtkPopover *p, gpointer d) { (void)d; g_idle_add(place_menu_gone, g_object_ref(p)); }   /* the line's action comes after */
/* A menu in `in`, at that place there; bar is what its lines say they are of. */
static void ui_menu_in(GtkWidget *in, double x, double y, int bar, int of, char **f, int n) {
  GSimpleActionGroup *acts = g_simple_action_group_new();
  int i = 0;
  ui_of_bar = bar;
  GMenu *m = ui_menu(NULL, of, f, n, &i, acts);
  ui_of_bar = 0;
  gtk_widget_insert_action_group(in, "own", G_ACTION_GROUP(acts));
  g_object_unref(acts);
  GtkWidget *p = gtk_popover_menu_new_from_model(G_MENU_MODEL(m));
  g_object_unref(m);
  gtk_widget_set_parent(p, in);
  gtk_popover_set_has_arrow(GTK_POPOVER(p), FALSE);
  gtk_widget_set_halign(p, GTK_ALIGN_START);
  gtk_popover_set_pointing_to(GTK_POPOVER(p), &(GdkRectangle){ (int)x, (int)y, 1, 1 });
  g_signal_connect(p, "closed", G_CALLBACK(on_place_menu_closed), NULL);
  gtk_popover_popup(GTK_POPOVER(p));
}
static void ui_place_menu(Win *w, const char *at, const char *title, char **f, int n) {
  if (!w->side) return;
  g_free(ui_of_place);
  ui_of_place = g_strconcat(at, "\x1f", title, NULL);
  ui_menu_in(w->side, ui_place_x, ui_place_y, 3, w->id, f, n);
}
/* The menu of what is at `at`, or of what that is in: the innermost that has
   one, a row's before its list's. Where in the window's middle it goes. */
static gboolean ui_aside(Win *w, GtkWidget *at, double x, double y) {
  GtkListItem *row = NULL;
  for (; at && at != w->middle; at = gtk_widget_get_parent(at)) {
    /* a press beside the row's own content is one on the row */
    GtkWidget *in = gtk_widget_get_first_child(at);
    GtkListItem *it = g_object_get_data(G_OBJECT(at), "limen-item");
    if (!it && in) it = g_object_get_data(G_OBJECT(in), "limen-item");
    if (it && !row) row = it;
    Ui *u = g_object_get_data(G_OBJECT(at), "limen-ui");
    if (!u) continue;
    for (int own = 0; own < 2; own++) {
      if (own ? !strchr(u->asks, 'm') : !row || !strpbrk(u->asks, "rs")) continue;
      int i = own ? 0 : (int)gtk_list_item_get_position(row), n;
      const char *title = own ? "" : gtk_string_object_get_string(GTK_STRING_OBJECT(gtk_list_item_get_item(row)));
      char **f = ui_ask(u->id, i, own ? "m" : "a", title, &n);
      if (!f) continue;
      char *was = ui_of_asked.title;
      ui_of_asked.what = own ? "m" : "a";
      ui_of_asked.row = i;
      ui_of_asked.title = g_strdup(title);
      g_free(was);
      char **g = g_new0(char *, n + 1);
      for (int k = 0; k < n; k++) g[k] = g_utf8_make_valid(f[k], -1);
      ui_menu_in(w->middle, x, y, 4, u->id, g, n / 4);
      g_strfreev(g);
      ui_asked_free(f);
      return TRUE;
    }
    row = NULL;
  }
  return FALSE;
}
/* after what is there: a text's own menu, or a canvas's */
static void on_other(GtkGestureClick *g, int times, double x, double y, gpointer d) {
  (void)times;
  Win *w = d;
  GtkWidget *at = gtk_widget_pick(w->middle, x, y, GTK_PICK_DEFAULT);
  for (GtkWidget *p = at; p && p != w->middle; p = gtk_widget_get_parent(p)) {
    Ui *u = g_object_get_data(G_OBJECT(p), "limen-ui");
    if (u && u->kind == 'v') return;
  }
  if (at && ui_aside(w, at, x, y)) gtk_gesture_set_state(GTK_GESTURE(g), GTK_EVENT_SEQUENCE_CLAIMED);
}
/* the key for it, or Shift+F10, on what has the keys */
static gboolean on_aside_key(GtkEventControllerKey *c, guint key, guint code, GdkModifierType with, gpointer d) {
  (void)c; (void)code;
  Win *w = d;
  if (key != GDK_KEY_Menu && !(key == GDK_KEY_F10 && (with & GDK_SHIFT_MASK))) return FALSE;
  GtkWidget *at = gtk_window_get_focus(GTK_WINDOW(w->window));
  graphene_rect_t r;
  return at && gtk_widget_is_ancestor(at, w->middle) && gtk_widget_compute_bounds(at, w->middle, &r)
    && ui_aside(w, at, r.origin.x + 8, r.origin.y + r.size.height / 2);
}
static void on_search(GtkEditable *e, gpointer w) { if (!ui_applying) ui_event(-8, ((Win *)w)->id, 0, gtk_editable_get_text(e)); }
/* The text of the window's first editor gets the keys. */
/* F1 to F12 do nothing in a list: they are for what the window shows */
static gboolean on_side_key(GtkEventControllerKey *k, guint key, guint code, GdkModifierType s, gpointer p) {
  (void)k; (void)code;
  if (key < GDK_KEY_F1 || key > GDK_KEY_F12) return FALSE;
  for (int i = 1; i < 100000; i++) {
    Ui *u = g_hash_table_lookup(ui_all, GINT_TO_POINTER(i));
    if (u && u->kind == 'v' && ui_win_of(u->outer) == p) { canvas_pressed((LimenCanvas *)u->inner, ui_key(key), s); return TRUE; }
  }
  return FALSE;
}
static void ui_to_text(Win *w) {
  for (int i = 1; i < 100000; i++) {
    Ui *u = g_hash_table_lookup(ui_all, GINT_TO_POINTER(i));
    if (u && u->kind == 'e' && ui_win_of(u->outer) == w) { gtk_widget_grab_focus(u->inner); return; }
  }
}
/* In the search field Up and Down go from place to place, and Enter to the
   first, or the one it is at, which ends the search, as Escape does. */
static gboolean on_search_key(GtkEventControllerKey *c, guint key, guint code, GdkModifierType with, gpointer d) {
  (void)c; (void)code; (void)with;
  Win *w = d;
  GtkListBoxRow *at = gtk_list_box_get_selected_row(GTK_LIST_BOX(w->side));
  int i = at ? gtk_list_box_row_get_index(at) : -1;
  gboolean some = *gtk_editable_get_text(GTK_EDITABLE(w->search)) != 0;
  if (key == GDK_KEY_Escape) {
    if (some) gtk_editable_set_text(GTK_EDITABLE(w->search), "");
    ui_to_text(w);
    return TRUE;
  }
  if (!some || (key != GDK_KEY_Up && key != GDK_KEY_Down && key != GDK_KEY_Return && key != GDK_KEY_KP_Enter)) return FALSE;
  gboolean ends = key != GDK_KEY_Up && key != GDK_KEY_Down;
  GtkListBoxRow *to = gtk_list_box_get_row_at_index(GTK_LIST_BOX(w->side), ends ? MAX(i, 0) : key == GDK_KEY_Up ? MAX(i - 1, 0) : i + 1);
  if (to && to != at) gtk_list_box_select_row(GTK_LIST_BOX(w->side), to);
  if (ends) {
    gtk_editable_set_text(GTK_EDITABLE(w->search), "");
    ui_to_text(w);
  }
  return TRUE;
}
static void ui_search(Win *w, char **f, int n) {
  if (!w->search) return;
  gtk_widget_set_visible(w->search, n > 1);
  if (n < 2) return;
  if (strcmp(gtk_editable_get_text(GTK_EDITABLE(w->search)), f[0])) gtk_editable_set_text(GTK_EDITABLE(w->search), f[0]);
  gtk_search_entry_set_placeholder_text(GTK_SEARCH_ENTRY(w->search), f[1]);
  int times = n > 2 ? atoi(f[2]) : 0;
  if (times != w->sought) gtk_widget_grab_focus(w->search);
  w->sought = times;
}
/* The row at the sidebar's top, to go from one list to another. */
static void on_switched(GtkToggleButton *b, gpointer text) {
  Win *w = ui_win_of(GTK_WIDGET(b));
  if (w && !ui_applying && gtk_toggle_button_get_active(b)) ui_event(-21, w->id, GPOINTER_TO_INT(g_object_get_data(G_OBJECT(b), "limen-line")), text);
}
static void ui_switch(Win *w, char **f, int n) {
  if (!w->switcher) return;
  gtk_widget_set_visible(w->switcher, n > 2);
  if (n < 3) return;
  char *is = g_strjoinv("\n", f + 1);
  if (g_strcmp0(is, g_object_get_data(G_OBJECT(w->switcher), "limen-is"))) {
    for (GtkWidget *k; (k = gtk_widget_get_first_child(w->switcher));) gtk_box_remove(GTK_BOX(w->switcher), k);
    GtkWidget *first = NULL;
    for (int i = 0; i * 2 + 2 < n; i++) {
      GtkWidget *b = gtk_toggle_button_new();
      if (first) gtk_toggle_button_set_group(GTK_TOGGLE_BUTTON(b), GTK_TOGGLE_BUTTON(first)); else first = b;
      ui_pictured(GTK_BUTTON(b), f[i * 2 + 1]);
      ui_worded(b, f[i * 2 + 2]);
      g_object_set_data(G_OBJECT(b), "limen-line", GINT_TO_POINTER(i));
      g_signal_connect_data(b, "clicked", G_CALLBACK(on_switched), g_strdup(f[i * 2 + 2]), (GClosureNotify)(void (*)(void))g_free, 0);
      gtk_box_append(GTK_BOX(w->switcher), b);
    }
    g_object_set_data_full(G_OBJECT(w->switcher), "limen-is", is, g_free);
  } else g_free(is);
  int i = 0;
  for (GtkWidget *k = gtk_widget_get_first_child(w->switcher); k; k = gtk_widget_get_next_sibling(k)) gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(k), i++ == atoi(f[0]));
}
/* Some lines to write under that, and the buttons under them. */
static char *words_text(Win *w) {
  GtkTextIter a, b;
  GtkTextBuffer *t = gtk_text_view_get_buffer(GTK_TEXT_VIEW(w->words));
  gtk_text_buffer_get_bounds(t, &a, &b);
  return gtk_text_buffer_get_text(t, &a, &b, FALSE);
}
/* The main button stands out once something is written. */
static void words_main(Win *w) {
  GtkWidget *b = gtk_widget_get_first_child(w->deeds);
  if (!b || !GTK_IS_BUTTON(b)) return;
  if (gtk_text_buffer_get_char_count(gtk_text_view_get_buffer(GTK_TEXT_VIEW(w->words)))) gtk_widget_add_css_class(b, "limen-default");
  else gtk_widget_remove_css_class(b, "limen-default");
}
static void on_words(GtkTextBuffer *t, gpointer d) {
  Win *w = d;
  words_main(w);   /* the program does not send back what is typed */
  gtk_widget_set_visible(g_object_get_data(G_OBJECT(w->words), "limen-hint"), !gtk_text_buffer_get_char_count(t));
  if (ui_applying) return;
  char *s = words_text(w);
  ui_event(-20, w->id, -1, s);
  g_free(s);
}
static void on_deed(GtkButton *b, gpointer text) {
  Win *w = ui_win_of(GTK_WIDGET(b));
  if (w) ui_event(-20, w->id, GPOINTER_TO_INT(g_object_get_data(G_OBJECT(b), "limen-line")), text);
}
static gboolean on_words_key(GtkEventControllerKey *c, guint key, guint code, GdkModifierType with, gpointer d) {
  (void)c; (void)code;
  Win *w = d;
  if (key == GDK_KEY_Escape) { ui_to_text(w); return TRUE; }
  if ((key != GDK_KEY_Return && key != GDK_KEY_KP_Enter) || !(with & GDK_CONTROL_MASK)) return FALSE;
  GtkWidget *b = gtk_widget_get_first_child(w->deeds);
  if (b && GTK_IS_BUTTON(b) && gtk_widget_get_sensitive(b) && gtk_text_buffer_get_char_count(gtk_text_view_get_buffer(GTK_TEXT_VIEW(w->words)))) g_signal_emit_by_name(b, "clicked");
  return TRUE;
}
static void ui_words_new(Win *w, GtkWidget *in) {
  GtkWidget *over = gtk_overlay_new(), *s = gtk_scrolled_window_new(), *hint = gtk_label_new("");
  w->words = gtk_text_view_new();
  gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(w->words), GTK_WRAP_WORD_CHAR);
  gtk_text_view_set_accepts_tab(GTK_TEXT_VIEW(w->words), FALSE);
  gtk_text_view_set_left_margin(GTK_TEXT_VIEW(w->words), 7);
  gtk_text_view_set_right_margin(GTK_TEXT_VIEW(w->words), 7);
  gtk_text_view_set_top_margin(GTK_TEXT_VIEW(w->words), 6);
  gtk_text_view_set_bottom_margin(GTK_TEXT_VIEW(w->words), 6);
  gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(s), w->words);
  gtk_scrolled_window_set_has_frame(GTK_SCROLLED_WINDOW(s), TRUE);
  gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(s), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
  gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(s), TRUE);
  gtk_scrolled_window_set_max_content_height(GTK_SCROLLED_WINDOW(s), 160);
  gtk_overlay_set_child(GTK_OVERLAY(over), s);
  gtk_label_set_ellipsize(GTK_LABEL(hint), PANGO_ELLIPSIZE_END);
  gtk_widget_add_css_class(hint, "dim-label");
  gtk_widget_set_can_target(hint, FALSE);
  gtk_widget_set_halign(hint, GTK_ALIGN_START);
  gtk_widget_set_valign(hint, GTK_ALIGN_START);
  gtk_widget_set_margin_start(hint, 8);
  gtk_widget_set_margin_end(hint, 8);
  gtk_widget_set_margin_top(hint, 7);
  gtk_overlay_add_overlay(GTK_OVERLAY(over), hint);
  g_object_set_data(G_OBJECT(w->words), "limen-hint", hint);
  g_object_set_data(G_OBJECT(w->words), "limen-over", over);
  w->deeds = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
  GtkWidget *both[] = { over, w->deeds };
  for (int i = 0; i < 2; i++) {
    gtk_widget_set_margin_start(both[i], UI_NEAR);
    gtk_widget_set_margin_end(both[i], UI_NEAR);
    gtk_widget_set_margin_top(both[i], UI_NEAR);
    gtk_widget_set_visible(both[i], FALSE);
    gtk_box_append(GTK_BOX(in), both[i]);
  }
  g_signal_connect(gtk_text_view_get_buffer(GTK_TEXT_VIEW(w->words)), "changed", G_CALLBACK(on_words), w);
  GtkEventController *keys = gtk_event_controller_key_new();
  gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE);
  g_signal_connect(keys, "key-pressed", G_CALLBACK(on_words_key), w);
  gtk_widget_add_controller(w->words, keys);
}
static void ui_words(Win *w, char **f, int n) {
  if (!w->words) return;
  gtk_widget_set_visible(g_object_get_data(G_OBJECT(w->words), "limen-over"), n > 2);
  gtk_widget_set_visible(w->deeds, n > 2);
  if (n < 3) return;
  char *had = words_text(w);
  if (strcmp(had, f[0])) gtk_text_buffer_set_text(gtk_text_view_get_buffer(GTK_TEXT_VIEW(w->words)), f[0], -1);
  g_free(had);
  gtk_label_set_text(g_object_get_data(G_OBJECT(w->words), "limen-hint"), f[1]);
  gtk_accessible_update_property(GTK_ACCESSIBLE(w->words), GTK_ACCESSIBLE_PROPERTY_LABEL, f[1], -1);
  if (atoi(f[2]) != w->wrote) gtk_widget_grab_focus(w->words);
  w->wrote = atoi(f[2]);
  f += 3;
  n = (n - 3) / 4;
  /* they stay while only what can be used changes */
  GString *is = g_string_new("");
  for (int i = 0; i < n; i++) g_string_append_printf(is, "%s\n%s\n%s\n%s\n", f[i * 4], f[i * 4 + 1], f[i * 4 + 2], f[i * 4][0] == 'a' ? "" : f[i * 4 + 3]);
  if (g_strcmp0(is->str, g_object_get_data(G_OBJECT(w->deeds), "limen-is"))) {
    for (GtkWidget *k; (k = gtk_widget_get_first_child(w->deeds));) gtk_box_remove(GTK_BOX(w->deeds), k);
    gboolean first = TRUE;
    for (int i = 0, in = 0; i < n; i++) {
      char k = f[i * 4][0];
      GtkWidget *b = NULL;
      if (in) { if (k == '<') in++; else if (k == '>') in--; }
      else if (k == 'o') {
        b = gtk_menu_button_new();
        const char *pic = ui_icon(f[i * 4 + 1]);
        if (*pic == '=') gtk_menu_button_set_label(GTK_MENU_BUTTON(b), pic + 1); else gtk_menu_button_set_icon_name(GTK_MENU_BUTTON(b), pic);
        ui_worded(b, f[i * 4 + 2]);
        GSimpleActionGroup *acts = g_simple_action_group_new();
        int at = i + 1;
        ui_of_bar = 5;
        GMenu *m = ui_menu(NULL, w->id, f, n, &at, acts);
        ui_of_bar = 0;
        gtk_widget_insert_action_group(b, "own", G_ACTION_GROUP(acts));
        gtk_menu_button_set_menu_model(GTK_MENU_BUTTON(b), G_MENU_MODEL(m));
        g_object_unref(acts);
        g_object_unref(m);
        in = 1;
      } else if (k == 'a') {
        b = gtk_button_new();
        if (first) {
          gtk_button_set_label(GTK_BUTTON(b), f[i * 4 + 2]);
          gtk_label_set_ellipsize(GTK_LABEL(gtk_button_get_child(GTK_BUTTON(b))), PANGO_ELLIPSIZE_END);
          gtk_widget_set_hexpand(b, TRUE);
        } else {
          ui_pictured(GTK_BUTTON(b), f[i * 4 + 1]);
          ui_worded(b, f[i * 4 + 2]);
        }
        first = FALSE;
        g_object_set_data(G_OBJECT(b), "limen-line", GINT_TO_POINTER(i));
        g_signal_connect_data(b, "clicked", G_CALLBACK(on_deed), g_strdup(f[i * 4 + 2]), (GClosureNotify)(void (*)(void))g_free, 0);
      }
      if (b) gtk_box_append(GTK_BOX(w->deeds), b);
    }
    g_object_set_data_full(G_OBJECT(w->deeds), "limen-is", g_strdup(is->str), g_free);
  }
  g_string_free(is, TRUE);
  words_main(w);
  for (GtkWidget *k = gtk_widget_get_first_child(w->deeds); k; k = gtk_widget_get_next_sibling(k)) {
    if (!GTK_IS_BUTTON(k)) continue;
    int i = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(k), "limen-line"));
    gtk_widget_set_sensitive(k, strchr(f[i * 4 + 3], 'u') != NULL);
  }
}
/* The buttons at the sidebar's foot, and whether its lines are close. */
static void on_foot(GtkButton *b, gpointer text) {
  Win *w = ui_win_of(GTK_WIDGET(b));
  if (w) ui_event(-22, w->id, GPOINTER_TO_INT(g_object_get_data(G_OBJECT(b), "limen-line")), text);
}
static void ui_foot(Win *w, char **f, int n) {
  if (!w->foot) return;
  if (n > 0 && *f[0]) gtk_widget_add_css_class(w->side, "limen-dense"); else gtk_widget_remove_css_class(w->side, "limen-dense");
  for (GtkWidget *k; (k = gtk_widget_get_first_child(w->foot));) gtk_box_remove(GTK_BOX(w->foot), k);
  f++;
  n = n > 0 ? (n - 1) / 4 : 0;
  gtk_widget_set_visible(w->foot, n > 0);
  for (int i = 0, in = 0; i < n; i++) {
    char k = f[i * 4][0];
    if (in) { if (k == '<') in++; else if (k == '>') in--; continue; }
    if (k != 'a' && k != 'o') continue;
    GtkWidget *b = k == 'o' ? gtk_menu_button_new() : gtk_button_new(), *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6), *words = gtk_label_new(f[i * 4 + 2]);
    const char *pic = ui_icon(f[i * 4 + 1]);
    gtk_box_append(GTK_BOX(row), *pic == '=' ? gtk_label_new(pic + 1) : gtk_image_new_from_icon_name(pic));
    gtk_label_set_ellipsize(GTK_LABEL(words), PANGO_ELLIPSIZE_END);
    gtk_box_append(GTK_BOX(row), words);
    gtk_widget_add_css_class(b, "flat");
    gtk_accessible_update_property(GTK_ACCESSIBLE(b), GTK_ACCESSIBLE_PROPERTY_LABEL, f[i * 4 + 2], -1);
    if (k == 'o') {
      GSimpleActionGroup *acts = g_simple_action_group_new();
      int at = i + 1;
      ui_of_bar = 6;
      GMenu *m = ui_menu(NULL, w->id, f, n, &at, acts);
      ui_of_bar = 0;
      gtk_menu_button_set_child(GTK_MENU_BUTTON(b), row);
      gtk_widget_add_css_class(b, "flat");
      gtk_widget_insert_action_group(b, "own", G_ACTION_GROUP(acts));
      gtk_menu_button_set_menu_model(GTK_MENU_BUTTON(b), G_MENU_MODEL(m));
      g_object_unref(acts);
      g_object_unref(m);
      in = 1;
    } else {
      gtk_button_set_child(GTK_BUTTON(b), row);
      g_object_set_data(G_OBJECT(b), "limen-line", GINT_TO_POINTER(i));
      g_signal_connect_data(b, "clicked", G_CALLBACK(on_foot), g_strdup(f[i * 4 + 2]), (GClosureNotify)(void (*)(void))g_free, 0);
    }
    gtk_widget_set_sensitive(b, strchr(f[i * 4 + 3], 'u') != NULL);
    gtk_box_append(GTK_BOX(w->foot), b);
  }
}
/* The name of a place, written in a field in its row, whose own title is
   not seen meanwhile. */
static void ui_unname(Win *w) {
  GtkWidget *e = w->namer;
  if (!e) return;
  w->namer = NULL;
  g_signal_handlers_disconnect_by_data(e, w);
  gtk_widget_set_visible(place_title(gtk_widget_get_parent(e)), TRUE);
  gtk_box_remove(GTK_BOX(gtk_widget_get_parent(e)), e);
}
static void ui_name_end(Win *w, gboolean kept) {
  if (!w->namer || ui_applying) return;
  char *name = g_strdup(gtk_editable_get_text(GTK_EDITABLE(w->namer)));
  ui_unname(w);
  ui_event(-9, w->id, kept, kept ? name : "");
  g_free(name);
}
static void on_name(GtkEntry *e, gpointer w) { (void)e; ui_name_end(w, TRUE); }
static gboolean name_left(gpointer id) {
  Win *w = ui_win(GPOINTER_TO_INT(id));
  if (w && w->namer && !(gtk_widget_get_state_flags(w->namer) & GTK_STATE_FLAG_FOCUS_WITHIN)) ui_name_end(w, TRUE);
  return G_SOURCE_REMOVE;
}
/* the field goes once GTK is done with moving the focus; a window that is no
   longer in front is not the user going elsewhere in it */
static void on_name_left(GtkEventControllerFocus *c, gpointer w) { (void)c; if (gtk_window_is_active(GTK_WINDOW(((Win *)w)->window))) g_idle_add(name_left, GINT_TO_POINTER(((Win *)w)->id)); }
static gboolean on_name_key(GtkEventControllerKey *c, guint key, guint code, GdkModifierType with, gpointer w) {
  (void)c; (void)code; (void)with;
  if (key != GDK_KEY_Escape) return FALSE;
  ui_name_end(w, FALSE);
  return TRUE;
}
static void ui_name(Win *w, char **f, int n) {
  /* the same name in another line: what is written so far goes with it */
  char *so = w->namer && n > 1 && !strcmp(f[1], g_object_get_data(G_OBJECT(w->namer), "limen-was")) ? g_strdup(gtk_editable_get_text(GTK_EDITABLE(w->namer))) : NULL;
  ui_unname(w);
  GtkListBoxRow *row = n > 1 && w->side ? gtk_list_box_get_row_at_index(GTK_LIST_BOX(w->side), atoi(f[0])) : NULL;
  if (!row) { g_free(so); return; }
  GtkWidget *box = gtk_list_box_row_get_child(row), *e = gtk_entry_new();
  gtk_widget_set_visible(place_title(box), FALSE);
  gtk_editable_set_text(GTK_EDITABLE(e), so ? so : f[1]);
  g_object_set_data_full(G_OBJECT(e), "limen-was", g_strdup(f[1]), g_free);
  gtk_editable_set_width_chars(GTK_EDITABLE(e), 8);
  gtk_widget_set_hexpand(e, TRUE);
  gtk_box_append(GTK_BOX(box), e);
  w->namer = e;
  g_signal_connect(e, "activate", G_CALLBACK(on_name), w);
  GtkEventController *k = gtk_event_controller_key_new(), *l = gtk_event_controller_focus_new();
  gtk_event_controller_set_propagation_phase(k, GTK_PHASE_CAPTURE);
  g_signal_connect(k, "key-pressed", G_CALLBACK(on_name_key), w);
  g_signal_connect(l, "leave", G_CALLBACK(on_name_left), w);
  gtk_widget_add_controller(e, k);
  gtk_widget_add_controller(e, l);
  gtk_widget_grab_focus(e);
  if (so && strcmp(so, f[1])) gtk_editable_set_position(GTK_EDITABLE(e), -1);
  g_free(so);
}
/* one that cannot be selected would leave a section that was pressed so, and
   it could not be pressed again */
static void side_choose(Win *w) {
  GtkListBoxRow *chosen = w->at >= 0 ? gtk_list_box_get_row_at_index(GTK_LIST_BOX(w->side), w->at) : NULL;
  gtk_list_box_select_row(GTK_LIST_BOX(w->side), chosen && gtk_list_box_row_get_selectable(chosen) ? chosen : NULL);
}
static void ui_side(Win *w, int at, char **f, int n) {
  if (n < 0) {
    w->namer = NULL;
    if (w->side) while (gtk_widget_get_first_child(w->middle) != w->hold) gtk_box_remove(GTK_BOX(w->middle), gtk_widget_get_first_child(w->middle));
    w->side = w->search = w->words = w->deeds = w->switcher = w->foot = NULL;
    return;
  }
  if (!w->side) {
    w->side = gtk_list_box_new();
    gtk_widget_add_css_class(w->side, "navigation-sidebar");
    gtk_accessible_update_property(GTK_ACCESSIBLE(w->side), GTK_ACCESSIBLE_PROPERTY_LABEL, "Sidebar", -1);
    g_signal_connect(w->side, "row-selected", G_CALLBACK(on_place), w);
    GtkEventController *far = gtk_event_controller_key_new();
    g_signal_connect(far, "key-pressed", G_CALLBACK(on_side_key), w);
    gtk_widget_add_controller(w->side, far);
    GtkGesture *other = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(other), GDK_BUTTON_SECONDARY);
    g_signal_connect(other, "pressed", G_CALLBACK(on_place_asked), w);
    gtk_widget_add_controller(w->side, GTK_EVENT_CONTROLLER(other));
    GtkWidget *s = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(s), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(s), w->side);
    gtk_widget_set_size_request(s, 200, -1);
    gtk_box_prepend(GTK_BOX(w->middle), gtk_separator_new(GTK_ORIENTATION_VERTICAL));
    GtkWidget *b = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    w->switcher = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    gtk_box_set_homogeneous(GTK_BOX(w->switcher), TRUE);
    gtk_widget_add_css_class(w->switcher, "linked");
    gtk_widget_set_margin_start(w->switcher, UI_NEAR);
    gtk_widget_set_margin_end(w->switcher, UI_NEAR);
    gtk_widget_set_margin_top(w->switcher, UI_NEAR);
    gtk_widget_set_visible(w->switcher, FALSE);
    gtk_box_append(GTK_BOX(b), w->switcher);
    w->search = gtk_search_entry_new();
    gtk_widget_set_margin_start(w->search, UI_NEAR);
    gtk_widget_set_margin_end(w->search, UI_NEAR);
    gtk_widget_set_margin_top(w->search, UI_NEAR);
    gtk_widget_set_visible(w->search, FALSE);
    g_signal_connect(w->search, "changed", G_CALLBACK(on_search), w);
    GtkEventController *keys = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE);
    g_signal_connect(keys, "key-pressed", G_CALLBACK(on_search_key), w);
    gtk_widget_add_controller(w->search, keys);
    gtk_box_append(GTK_BOX(b), w->search);
    ui_words_new(w, b);
    gtk_widget_set_vexpand(s, TRUE);
    gtk_box_append(GTK_BOX(b), s);
    w->foot = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    gtk_widget_set_margin_start(w->foot, 4);
    gtk_widget_set_margin_end(w->foot, 4);
    gtk_widget_set_margin_bottom(w->foot, 4);
    gtk_widget_set_visible(w->foot, FALSE);
    gtk_box_append(GTK_BOX(b), w->foot);
    gtk_box_prepend(GTK_BOX(w->middle), b);
  }
  for (int i = 0; i < n; i++) {
    GtkListBoxRow *row = gtk_list_box_get_row_at_index(GTK_LIST_BOX(w->side), i);
    if (!row) {
      GtkWidget *b = place_new();
      gtk_list_box_append(GTK_LIST_BOX(w->side), b);
      row = gtk_list_box_get_row_at_index(GTK_LIST_BOX(w->side), i);
    }
    place_set(gtk_list_box_row_get_child(row), f[i * 3], f[i * 3 + 1], f[i * 3 + 2]);
    gtk_accessible_update_property(GTK_ACCESSIBLE(row), GTK_ACCESSIBLE_PROPERTY_LABEL, f[i * 3 + 1] + strspn(f[i * 3 + 1], "\t\2\3\4\5\6"), -1);
    /* a section is only pressed to show what is under it */
    gboolean goes = !strchr(f[i * 3 + 1], 2) || strpbrk(f[i * 3 + 1], "\3\4");
    gtk_list_box_row_set_selectable(row, goes);
    gtk_list_box_row_set_activatable(row, goes);
    g_object_set_data_full(G_OBJECT(row), "limen-title", g_strdup(f[i * 3 + 1]), g_free);
  }
  /* what is written goes with its row, and the program says where it is */
  if (w->namer && gtk_list_box_row_get_index(GTK_LIST_BOX_ROW(gtk_widget_get_ancestor(w->namer, GTK_TYPE_LIST_BOX_ROW))) >= n) ui_unname(w);
  for (GtkListBoxRow *row; (row = gtk_list_box_get_row_at_index(GTK_LIST_BOX(w->side), n));) gtk_list_box_remove(GTK_LIST_BOX(w->side), GTK_WIDGET(row));
  w->at = at;
  side_choose(w);
}

/* ---------- windows ---------- */

static void ui_win_new(int id, const char *title, int width, int height) {
  Win *w = g_new0(Win, 1);
  w->id = id;
  w->window = gtk_window_new();
  gtk_widget_add_css_class(w->window, "limen");
  gtk_window_set_title(GTK_WINDOW(w->window), title);
  gtk_window_set_default_size(GTK_WINDOW(w->window), width, height);
  /* where the toolbar goes, which cannot be put there later */
  w->head = gtk_header_bar_new();
  gtk_window_set_titlebar(GTK_WINDOW(w->window), w->head);
  w->page = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
  w->middle = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
  /* its own layout tries a dozen widths for all the window holds */
  gtk_widget_set_layout_manager(w->middle, row_new(0, TRUE));
  w->hold = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
  gtk_widget_set_hexpand(w->hold, TRUE);
  gtk_widget_set_vexpand(w->middle, TRUE);
  gtk_box_append(GTK_BOX(w->middle), w->hold);
  gtk_box_append(GTK_BOX(w->page), w->middle);
  gtk_window_set_child(GTK_WINDOW(w->window), w->page);
  GtkGesture *other = gtk_gesture_click_new();
  gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(other), GDK_BUTTON_SECONDARY);
  g_signal_connect(other, "pressed", G_CALLBACK(on_other), w);
  gtk_widget_add_controller(w->middle, GTK_EVENT_CONTROLLER(other));
  GtkEventController *key = gtk_event_controller_key_new();
  g_signal_connect(key, "key-pressed", G_CALLBACK(on_aside_key), w);
  gtk_widget_add_controller(w->middle, key);
  g_object_set_data(G_OBJECT(w->window), "limen-win", w);
  g_signal_connect(w->window, "close-request", G_CALLBACK(on_close), w);
  g_hash_table_insert(ui_wins, GINT_TO_POINTER(id), w);
  if (!id) ui_window = w->window;
}
static void ui_win_free(gpointer p) {
  Win *w = p;
  if (w->seeker) g_signal_handlers_disconnect_by_data(w->seeker, w);
  ui_forget(w->page);
  gtk_window_destroy(GTK_WINDOW(w->window));
  g_strfreev(w->marks);
  g_strfreev(w->offers);
  g_strfreev(w->kinds);
  if (w->parts) g_array_unref(w->parts);
  g_clear_object(&w->seeker);
  g_free(w);
}
/* The tabs over what the window shows: a button for each, and one that closes
   it. */
static void on_tab(GtkWidget *b, gpointer d) {
  Win *w = d;
  if (!ui_applying) ui_event(-17, w->id, GPOINTER_TO_INT(g_object_get_data(G_OBJECT(b), "limen-line")), g_object_get_data(G_OBJECT(b), "limen-title"));
}
static void ui_tabs(Win *w, int at, char **f, int n) {
  if (w->strip) gtk_box_remove(GTK_BOX(w->hold), w->strip);
  w->strip = NULL;
  if (!n) return;
  w->strip = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
  gtk_widget_set_margin_start(w->strip, UI_NEAR);
  gtk_widget_set_margin_top(w->strip, 4);
  gtk_widget_set_margin_bottom(w->strip, 4);
  for (int i = 0; i < n; i++) {
    const char *said = f[i * 3 + 1], *title = said + strspn(said, "\t\2\3\4\5\6");
    GtkWidget *both = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0), *b[2] = { gtk_button_new_with_label(title), gtk_button_new_from_icon_name("window-close-symbolic") };
    gtk_widget_add_css_class(both, "linked");
    ui_worded(b[1], "Close Tab");
    for (int k = 0; k < 2; k++) {
      if (i != at) gtk_widget_add_css_class(b[k], "flat");
      gtk_widget_set_focus_on_click(b[k], FALSE);
      g_object_set_data(G_OBJECT(b[k]), "limen-line", GINT_TO_POINTER(k ? -1 - i : i));
      g_object_set_data_full(G_OBJECT(b[k]), "limen-title", g_strdup(said), g_free);
      g_signal_connect(b[k], "clicked", G_CALLBACK(on_tab), w);
      gtk_box_append(GTK_BOX(both), b[k]);
    }
    gtk_box_append(GTK_BOX(w->strip), both);
  }
  gtk_box_prepend(GTK_BOX(w->hold), w->strip);
}
static void ui_show(Win *w, Ui *u) {
  GtkWidget *old = gtk_widget_get_last_child(w->hold);
  if (old == w->strip) old = NULL;
  if (!u) return;
  if (old) {
    ui_forget(old);
    gtk_box_remove(GTK_BOX(w->hold), old);
  }
  /* a canvas alone fills the window to its edges, as an editor and what is
     around it do, and wants a large one */
  int room = u->kind == 'v' || ui_writes(u) ? 0 : UI_ROOM;
  if (!room && !gtk_widget_get_visible(w->window)) gtk_window_set_default_size(GTK_WINDOW(w->window), 1100, 700);
  gtk_widget_set_vexpand(u->outer, TRUE);
  gtk_box_append(GTK_BOX(w->hold), u->outer);
  gtk_widget_set_margin_top(u->outer, room);
  gtk_widget_set_margin_bottom(u->outer, room);
  gtk_widget_set_margin_start(u->outer, room);
  gtk_widget_set_margin_end(u->outer, room);
  if (gtk_widget_get_visible(w->window)) return;
  gtk_window_present(GTK_WINDOW(w->window));
  if (w->side) side_choose(w);   /* the keys go to the first row, which GTK then selects */
}
/* the button Enter presses in each, once it is there */
static void ui_defaults(void) {
  GHashTableIter it;
  gpointer v;
  g_hash_table_iter_init(&it, ui_wins);
  while (g_hash_table_iter_next(&it, NULL, &v)) g_object_set_data(G_OBJECT(((Win *)v)->window), "limen-def", NULL);
  g_hash_table_iter_init(&it, ui_all);
  while (g_hash_table_iter_next(&it, NULL, &v)) {
    Ui *u = v;
    Win *w = u->def ? ui_win_of(u->outer) : NULL;
    if (w) g_object_set_data(G_OBJECT(w->window), "limen-def", u->inner);
  }
  g_hash_table_iter_init(&it, ui_wins);
  while (g_hash_table_iter_next(&it, NULL, &v)) {
    GtkWindow *x = GTK_WINDOW(((Win *)v)->window);
    GtkWidget *d = g_object_get_data(G_OBJECT(x), "limen-def");
    if (gtk_window_get_default_widget(x) != d) gtk_window_set_default_widget(x, d);
  }
}

/* raw is the third field, as it came */
static void ui_do(char **f, int n, const char *raw, size_t len) {
  if (f[0][0] == 'N') { ui_new(atoi(f[1]), f[2][0]); return; }
  if (strchr("WXMCBSQqLZOFohtcbd", f[0][0])) {   /* a window's */
    Win *w = ui_win(atoi(f[1]));
    if (f[0][0] == 'W') { if (w) gtk_window_set_title(GTK_WINDOW(w->window), f[2]); else ui_win_new(atoi(f[1]), f[2], 480, 360); }
    else if (!w) return;
    else if (f[0][0] == 'o') { g_strfreev(w->kinds); w->kinds = n > 2 ? g_strdupv(f + 2) : NULL; }
    else if (f[0][0] == 'h') ui_parts(w, f + 2, (n - 2) / 3);
    else if (f[0][0] == 't') ui_tabs(w, n > 2 ? atoi(f[2]) : -1, f + 3, n > 2 ? (n - 3) / 3 : 0);
    else if (f[0][0] == 'X') g_hash_table_remove(ui_wins, GINT_TO_POINTER(w->id));
    else if (f[0][0] == 'M') ui_menus(w, f + 2, (n - 2) / 4);
    else if (f[0][0] == 'B') ui_tools(w, f + 2, (n - 2) / 4);
    else if (f[0][0] == 'S') ui_side(w, n > 2 ? atoi(f[2]) : -1, f + 3, n > 2 ? (n - 3) / 3 : -1);
    else if (f[0][0] == 'Z') ui_marks(w, f + 2, (n - 2) / 4);
    else if (f[0][0] == 'O') ui_offers(w, f + 2, (n - 2) / 3);
    else if (f[0][0] == 'L') ui_name(w, f + 2, n - 2);
    else if (f[0][0] == 'F') ui_place_menu(w, f[2], f[3], f + 4, (n - 4) / 4);
    else if (f[0][0] == 'Q') ui_search(w, f + 2, n - 2);
    else if (f[0][0] == 'b') ui_switch(w, f + 2, n - 2);
    else if (f[0][0] == 'c') ui_words(w, f + 2, n - 2);
    else if (f[0][0] == 'd') ui_foot(w, f + 2, n - 2);
    else if (f[0][0] == 'q') ui_seek(w, f + 2, n - 2);
    else ui_show(w, ui_get(f[2]));
    return;
  }
  Ui *u = ui_get(f[1]);
  if (!u) return;
  switch (f[0][0]) {
    case 'T': if (u->kind != 'f' || atoll(f[2]) >= u->seq) ui_text(u, f[3], FALSE); break;
    case 'V': if (atoll(f[2]) >= u->seq) ui_value(u, atoll(f[3])); break;
    case 'A': ui_text(u, f[2], TRUE); break;
    case 'P':
      if (u->kind == 'v') {
        LimenCanvas *c = (LimenCanvas *)u->inner;
        ui_sketch_free(c->s);
        c->s = ui_sketch(raw, len);
        gtk_widget_queue_draw(u->inner);
        break;
      }
      if (u->kind == 'd') ui_draw(u, raw, len); else ui_picture(u, raw, len); break;
    case 'H':
      if (u->kind == 'a') { ui_pictured(GTK_BUTTON(u->inner), f[2]); break; }
      if (u->kind == 'e') { u->fresh = TRUE; u->typed = 0; u->texts++; break; }
      gtk_entry_set_placeholder_text(GTK_ENTRY(u->inner), f[2]); break;
    case 'R': {
      /* GTK keeps the row at the top where it is, which would hide a new
         first row: a list at its start stays there */
      gboolean top = u->kind == 'w' && gtk_adjustment_get_value(gtk_scrollable_get_vadjustment(GTK_SCROLLABLE(u->inner))) == 0;
      gtk_string_list_splice(rows_of(u), (guint)atoi(f[2]), (guint)atoi(f[3]), n > 4 ? (const char *const *)f + 4 : NULL);
      if (top) gtk_widget_activate_action(u->inner, "list.scroll-to-item", "u", 0);
      break;
    }
    case 'J': write_tint(u, f[3], atoll(f[2]) < u->typed); break;
    case 'K':
      if (u->kind == 'e') { write_place(u, f + 3, atoll(f[2]) < u->seq); break; }
      canvas_place((LimenCanvas *)u->inner, f + 3, n - 3, atoll(f[2]) < u->seq); break;
    case 'x': canvas_controls((LimenCanvas *)u->inner, f + 2, n - 2); break;
    case 'Y': ui_board_heard(&((LimenCanvas *)u->inner)->board, atoll(f[2])); break;
    case 'u': ui_board_hovers(&((LimenCanvas *)u->inner)->board, f[2][0] == '1'); break;
    case 'U': ui_pop((LimenCanvas *)u->inner, f + 2, (n - 2) / 4); break;
    case 'm': g_strlcpy(u->asks, f[2], sizeof u->asks); break;
    case 'E': gtk_widget_set_sensitive(u->outer, f[2][0] == '1'); break;
    case 'G': u->grow = f[2][0] == '1'; ui_place(u); break;
    case 'I': ui_insert(u, ui_get(f[2]), atoi(f[3])); break;
    case 'D': { Ui *k = ui_get(f[2]); if (k) ui_delete(u, k); break; }
  }
}
/* The next batch may come. No more than 120 a second are asked for, so a
   program that changes all the time leaves the window time to draw. */
static gboolean ui_ack(gpointer d) {
  (void)d;
  ui_waiting = 0;
  ui_acked = g_get_monotonic_time();
  if (ui_window) ui_event(-1, 0, 0, "");
  return G_SOURCE_REMOVE;
}
typedef struct { size_t len; char ops[]; } Batch;
static gboolean ui_batch(gpointer data) {
  Batch *b = data;
  char *p = b->ops, *end = b->ops + b->len;
  ui_applying = TRUE;
  while (p < end) {
    int n = (int)strtol(p, &p, 10);
    p++;
    char **f = g_new0(char *, n + 1), *raw = NULL;
    size_t raw_len = 0;
    for (int i = 0; i < n; i++) {
      size_t len = strtoul(p, &p, 10);
      p++;
      if (i == 2) { raw = p; raw_len = len; }
      f[i] = i == 2 && f[0][0] == 'P' ? g_strdup("") : g_utf8_make_valid(p, (gssize)len);
      p += len;
    }
    if (ui_window) ui_do(f, n, raw, raw_len);
    g_strfreev(f);
  }
  if (ui_window) { ui_settle(); ui_defaults(); }
  /* a canvas has the keyboard as it comes */
  GHashTableIter it;
  gpointer v;
  g_hash_table_iter_init(&it, ui_all);
  while (g_hash_table_iter_next(&it, NULL, &v)) {
    LimenCanvas *c = ((Ui *)v)->kind == 'v' ? (LimenCanvas *)((Ui *)v)->inner : NULL;
    if (!c || c->seen || !gtk_widget_get_root(GTK_WIDGET(c))) continue;
    c->seen = TRUE;
    canvas_focus(c);
  }
  ui_applying = FALSE;
  g_free(b);
  if (ui_window) {
    gint64 wait = ui_acked + 1000000 / 120 - g_get_monotonic_time();
    if (wait > 0) ui_waiting = g_timeout_add((guint)(wait / 1000 + 1), ui_ack, NULL);
    else ui_ack(NULL);
  }
  return G_SOURCE_REMOVE;
}
typedef struct { UiEvent event; char *title; } Begin;
static gboolean ui_begin(gpointer data) {
  Begin *b = data;
  ui_event = b->event;
  if (ui_failed) {
    ui_event(-2, 0, 0, "no display: a window needs a Wayland session (WAYLAND_DISPLAY and XDG_RUNTIME_DIR)");
  } else {
    ui_win_new(0, b->title, 720, 480);
  }
  g_free(b->title);
  g_free(b);
  return G_SOURCE_REMOVE;
}
static gboolean ui_quit(gpointer d) { (void)d; g_main_loop_quit(ui_loop); return G_SOURCE_REMOVE; }

/* ---------- from Limen's tasks ---------- */

/* 0, or 1 when there is a window already */
// A window comes: GTK starts meanwhile.
int64_t limen_ui_stacks(void) { return 0; }   // one screen for a window: ui.lmn flattens a Stack
void limen_ui_soon(const char *title) {
  (void)title;
  pthread_mutex_lock(&ui_mu);
  ui_wanted = TRUE;
  pthread_cond_signal(&ui_cv);
  pthread_mutex_unlock(&ui_mu);
}
int limen_ui_open(const char *title, UiEvent event) {
  pthread_mutex_lock(&ui_mu);
  gboolean busy = ui_isopen;
  if (!busy) {
    ui_isopen = ui_wanted = TRUE;
    Begin *b = g_new(Begin, 1);
    b->event = event;
    b->title = g_utf8_make_valid(title, -1);
    g_idle_add(ui_begin, b);
    pthread_cond_signal(&ui_cv);
  }
  pthread_mutex_unlock(&ui_mu);
  return busy;
}
void limen_ui_apply(const char *ops, int64_t len) {
  Batch *b = g_malloc(sizeof *b + (size_t)len + 1);
  b->len = (size_t)len;
  memcpy(b->ops, ops, (size_t)len + 1);
  g_idle_add(ui_batch, b);
}

/* another can be opened at once: the first thread takes these in order */
void limen_ui_close(void) {
  pthread_mutex_lock(&ui_mu);
  ui_isopen = FALSE;
  g_idle_add(ui_close, NULL);
  pthread_mutex_unlock(&ui_mu);
}

/* ---------- the clipboard ---------- */

/* What a task asks of the first thread. The task waits a while, and the last
   of the two to be done with it frees it. */
typedef struct { char *text; int64_t got; gboolean done, left; GCancellable *stop; } Clip;
static pthread_cond_t uc_cv = PTHREAD_COND_INITIALIZER;
static void ui_clip_free(Clip *c) {
  g_free(c->text);
  g_object_unref(c->stop);
  g_free(c);
}
static void ui_clip_done(Clip *c, int64_t got) {
  pthread_mutex_lock(&ui_mu);
  c->got = got;
  c->done = TRUE;
  gboolean left = c->left;
  pthread_cond_broadcast(&uc_cv);
  pthread_mutex_unlock(&ui_mu);
  if (left) ui_clip_free(c);
}
static void ui_clip_read(GObject *o, GAsyncResult *r, gpointer data) {
  Clip *c = data;
  GError *e = NULL;
  char *s = gdk_clipboard_read_text_finish(GDK_CLIPBOARD(o), r, &e);
  gboolean late = e && g_error_matches(e, G_IO_ERROR, G_IO_ERROR_CANCELLED);
  g_clear_error(&e);
  /* nobody takes it once the task has gone */
  pthread_mutex_lock(&ui_mu);
  gboolean left = c->left;
  pthread_mutex_unlock(&ui_mu);
  ui_clip_done(c, s && !left ? ui_clip_keep(s, strlen(s)) : late ? UI_CLIP_LATE : UI_CLIP_NONE);
  g_free(s);
}
static gboolean ui_clip_do(gpointer data) {
  Clip *c = data;
  if (!ui_window) { ui_clip_done(c, UI_CLIP_SHUT); return G_SOURCE_REMOVE; }
  GdkClipboard *b = gtk_widget_get_clipboard(ui_window);
  if (c->text) {
    gdk_clipboard_set_text(b, c->text);
    ui_clip_done(c, 0);
  } else gdk_clipboard_read_text_async(b, c->stop, ui_clip_read, c);
  return G_SOURCE_REMOVE;
}
static int64_t ui_clip(char *text) {
  Clip *c = g_new0(Clip, 1);
  c->text = text;
  c->stop = g_cancellable_new();
  struct timespec until;
  clock_gettime(CLOCK_REALTIME, &until);
  until.tv_sec += 5;
  pthread_mutex_lock(&ui_mu);
  if (!ui_isopen || ui_over) {
    pthread_mutex_unlock(&ui_mu);
    ui_clip_free(c);
    return UI_CLIP_SHUT;
  }
  g_idle_add(ui_clip_do, c);
  while (!c->done && pthread_cond_timedwait(&uc_cv, &ui_mu, &until) == 0) {}
  gboolean done = c->done;
  int64_t got = c->got;
  c->left = TRUE;
  if (!done) g_cancellable_cancel(c->stop);   /* only sets things off: it is read on the first thread */
  pthread_mutex_unlock(&ui_mu);
  if (!done) return UI_CLIP_LATE;
  ui_clip_free(c);
  return got;
}
/* A font the program brings, for code: fontconfig, which GTK has loaded, takes
   it as a file of this process alone, in memory, as the sandbox shows no
   folder to put one in. Without that code stays in the desktop's font. The
   bold and the italic are other files of the same family. */
int64_t limen_ui_font(const uint8_t *from, int64_t n) {
  static const char *const starts[] = { "\0\1\0\0", "OTTO", "true", "ttcf" };
  int is = 0;
  for (int i = 0; n >= 4 && i < 4; i++) if (!memcmp(from, starts[i], 4)) is = 1;
  if (!is) return 0;
  typedef struct { int n, room; void **all; } Fonts;
  int (*add)(void *, const unsigned char *) = (int (*)(void *, const unsigned char *))dlsym(RTLD_DEFAULT, "FcConfigAppFontAddFile");
  Fonts *(*had)(void *, int) = (Fonts *(*)(void *, int))dlsym(RTLD_DEFAULT, "FcConfigGetFonts");
  int (*get)(void *, const char *, int, unsigned char **) = (int (*)(void *, const char *, int, unsigned char **))dlsym(RTLD_DEFAULT, "FcPatternGetString");
  int fd = add && had && get ? memfd_create("limen-font", MFD_CLOEXEC) : -1;
  if (fd < 0) return 1;
  for (int64_t at = 0; at < n;) {
    ssize_t w = write(fd, from + at, (size_t)(n - at));
    if (w < 0 && errno == EINTR) continue;
    if (w <= 0) { close(fd); return 1; }
    at += w;
  }
  char path[40];
  snprintf(path, sizeof path, "/proc/self/fd/%d", fd);
  unsigned char *family = NULL;
  /* fd stays open: the file is read again when its letters are drawn */
  if (!add(NULL, (const unsigned char *)path)) { close(fd); return 1; }
  Fonts *own = had(NULL, 1);
  if (own && own->n > 0 && get(own->all[own->n - 1], "family", 0, &family) == 0 && !strpbrk((char *)family, ",\"\\{};") && !*ui_code)
    snprintf(ui_code, sizeof ui_code, "%s, monospace", (char *)family);
  return 1;
}
int64_t limen_ui_copy(const char *text, int64_t len) { return ui_clip(g_utf8_make_valid(text, (gssize)len)); }
int64_t limen_ui_paste(void) { return ui_clip(NULL); }

/* ---------- the first thread ---------- */

/* Wayland's socket, before the sandbox puts it out of reach: GTK takes it
   from WAYLAND_SOCKET when the first window opens. */
static void ui_connect(int sandboxed) {
  if (sandboxed) {
    ui_style_start();
    /* what GTK would ask the desktop's services for, over sockets it cannot
       open here, it does without */
    setenv("GSETTINGS_BACKEND", "memory", 1);
    ui_reader_start();
    setenv("GTK_A11Y", ur_to >= 0 ? "atspi" : "none", 1);
    if (ur_to >= 0) setenv("AT_SPI_BUS_ADDRESS", UI_READER_AT, 1);
  }
  const char *name = getenv("WAYLAND_DISPLAY"), *dir = getenv("XDG_RUNTIME_DIR");
  if (getenv("WAYLAND_SOCKET")) return;
  if (!name || !*name) name = "wayland-0";
  struct sockaddr_un a = { .sun_family = AF_UNIX };
  int n = name[0] == '/' ? snprintf(a.sun_path, sizeof a.sun_path, "%s", name)
                         : snprintf(a.sun_path, sizeof a.sun_path, "%s/%s", dir ? dir : "", name);
  if (n >= (int)sizeof a.sun_path || (name[0] != '/' && !dir)) return;
  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) return;
  if (connect(fd, (struct sockaddr *)&a, sizeof a) != 0) { close(fd); return; }
  char s[16];
  snprintf(s, sizeof s, "%d", fd);
  setenv("WAYLAND_SOCKET", s, 1);
  setenv("GDK_BACKEND", "wayland", 1);
}
/* What lies between the platform's widgets, by limen_ui_look.h, and those of
   GTK's own theme as GNOME's programs have them now: flat, and round. The
   colours are the theme's. A theme the user chose keeps its widgets. */
static void ui_look(void) {
  GtkCssProvider *p = gtk_css_provider_new();
  char *theme = NULL;
  g_object_get(gtk_settings_get_default(), "gtk-theme-name", &theme, NULL);
  gboolean own = !theme || !*theme || g_str_has_prefix(theme, "Default") || g_str_has_prefix(theme, "Adwaita");
  g_free(theme);
  char *css = g_strdup_printf(
    ".limen .limen-ground { background: alpha(currentColor, 0.05); border: none; border-radius: %dpx; }\n"
    ".limen .limen-ground listview, .limen .limen-ground textview, .limen .limen-ground textview text { background: none; }\n"
    ".limen .limen-page { border: none; border-radius: 0; }\n"
    ".limen .limen-card { padding: %dpx %dpx; }\n"
    ".limen .limen-ground listview { padding: 4px; }\n"
    ".limen .limen-ground listview > row { min-height: %dpx; padding: 0 %dpx; border-radius: 6px; }\n"
    ".limen .navigation-sidebar > row { min-height: %dpx; }\n"
    ".limen .limen-dense > row { min-height: 24px; padding-top: 0; padding-bottom: 0; }\n"
    ".limen .limen-heading { font-size: 1.3em; font-weight: bold; }\n"
    ".limen .limen-title, .limen .limen-two > label:not(.limen-note) { font-weight: 600; }\n"
    ".limen .limen-note { font-size: 0.88em; color: alpha(currentColor, 0.6); }\n"
    ".limen .limen-line image { color: alpha(currentColor, 0.7); }\n"
    ".limen row:selected .limen-note, .limen row:selected image { color: alpha(currentColor, 0.8); }\n"
    ".limen .limen-two { min-height: 44px; }\n"
    ".limen .limen-over { min-height: 34px; }\n"
    ".limen .limen-over > label { font-size: 0.86em; font-weight: 600; color: alpha(currentColor, 0.6); margin-top: 10px; }\n"
    ".limen .limen-card button.image-button { padding-top: 0; padding-bottom: 0; }\n"
    ".limen headerbar separator.spacer { background: none; }\n"
    ".limen textview.monospace { font-family: %s; }\n"
    "%s", UI_ROUND, UI_CARD_LINE, UI_CARD_SIDE, UI_LINE, UI_CARD_SIDE - 4, UI_LINE, ui_code_css(), own ?
    ".limen button, .limen entry { min-height: 24px; box-shadow: none; border: none; background-image: none; border-radius: 8px; }\n"
    ".limen button:not(.flat) { background-color: alpha(currentColor, 0.1); padding: 4px 14px; }\n"
    ".limen button:not(.flat):hover { background-color: alpha(currentColor, 0.15); }\n"
    ".limen button:not(.flat):active, .limen button:not(.flat):checked { background-color: alpha(currentColor, 0.25); }\n"
    ".limen button.image-button { padding: 4px; min-width: 24px; }\n"
    ".limen headerbar button.image-button:not(.flat), .limen windowcontrols button:not(.flat) { background-color: transparent; }\n"
    ".limen headerbar button.image-button:not(.flat):hover, .limen windowcontrols button:not(.flat):hover { background-color: alpha(currentColor, 0.08); }\n"
    ".limen headerbar button.image-button:not(.flat):checked { background-color: alpha(currentColor, 0.14); }\n"
    ".limen button.limen-default { background-color: @theme_selected_bg_color; color: @theme_selected_fg_color; }\n"
    ".limen button:disabled { opacity: 0.5; }\n"
    ".limen entry { background-color: alpha(currentColor, 0.07); padding: 4px 10px; }\n"
    ".limen headerbar { background: none; box-shadow: none; border: none; }\n"
    ".limen button.limen-default:hover { background-color: alpha(@theme_selected_bg_color, 0.85); }\n" : "");
  gtk_css_provider_load_from_data(p, css, -1);
  gtk_style_context_add_provider_for_display(gdk_display_get_default(), GTK_STYLE_PROVIDER(p), GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
  g_object_unref(p);
  g_free(css);
}
/* The program's name: a screen reader says it, the desktop groups windows by
   it, and its list of recent files says who opened one. */
static void ui_named(void) {
  char *self = g_file_read_link("/proc/self/exe", NULL), *name = g_path_get_basename(self ? self : "limen");
  g_set_prgname(name);
  g_set_application_name(name);
  g_free(name);
  g_free(self);
}
static void ui_run(void) {
  pthread_mutex_lock(&ui_mu);
  while (!ui_wanted && !ui_over) pthread_cond_wait(&ui_cv, &ui_mu);
  gboolean over = !ui_wanted;
  ui_loop = g_main_loop_new(NULL, FALSE);
  pthread_mutex_unlock(&ui_mu);
  if (over) return;
  ui_named();
  if (ur_to >= 0 && !ui_reader_there()) setenv("GTK_A11Y", "none", 1);
  ui_failed = !gtk_init_check();
  if (!ui_failed) { ui_style_follow(); ui_look(); }
  ui_all = g_hash_table_new_full(NULL, NULL, NULL, ui_free);
  ui_wins = g_hash_table_new_full(NULL, NULL, NULL, ui_win_free);
  g_main_loop_run(ui_loop);
}
static void ui_done(void) {
  pthread_mutex_lock(&ui_mu);
  ui_over = TRUE;
  if (ui_wanted) g_idle_add(ui_quit, NULL);
  pthread_cond_signal(&ui_cv);
  pthread_mutex_unlock(&ui_mu);
}

/* ---------- the helper that shows file dialogs ---------- */

static void ui_files_loop(void) {
  ui_named();
  ui_failed = !gtk_init_check();
  g_main_loop_run(g_main_loop_new(NULL, FALSE));
}
G_GNUC_BEGIN_IGNORE_DEPRECATIONS   /* GtkFileDialog, which replaces it, takes GTK 4.10 */
static void on_picked(GtkNativeDialog *d, int response, gpointer data) {
  (void)data;
  GFile *f = response == GTK_RESPONSE_ACCEPT ? gtk_file_chooser_get_file(GTK_FILE_CHOOSER(d)) : NULL;
  char *path = f ? g_file_get_path(f) : NULL;
  ui_files_picked(path, f && !path ? "the file is not on this computer" : NULL);
  g_free(path);
  g_clear_object(&f);
  g_object_unref(d);
}
#if GTK_CHECK_VERSION(4, 14, 0)
static void on_printed(GObject *d, GAsyncResult *r, gpointer data) {
  GError *e = NULL;
  gboolean done = gtk_print_dialog_print_file_finish(GTK_PRINT_DIALOG(d), r, &e), none = e && g_error_matches(e, GTK_DIALOG_ERROR, GTK_DIALOG_ERROR_DISMISSED);
  ui_files_picked(done ? "printed" : NULL, done || none ? NULL : e ? e->message : "it was not printed");
  g_clear_error(&e);
  g_file_delete(data, NULL, NULL);
  g_object_unref(data);
}
static void ui_files_print(const UiAsk *a) {
  GError *e = NULL;
  GFileIOStream *s = NULL;
  GFile *f = g_file_new_tmp("limen-XXXXXX.pdf", &s, &e);
  if (!f || !g_output_stream_write_all(g_io_stream_get_output_stream(G_IO_STREAM(s)), a->data, a->size, NULL, NULL, &e) || !g_io_stream_close(G_IO_STREAM(s), NULL, &e)) {
    ui_files_picked(NULL, e->message);
    g_error_free(e);
    if (f) { g_file_delete(f, NULL, NULL); g_object_unref(f); }
    g_clear_object(&s);
    return;
  }
  g_object_unref(s);
  char *title = g_utf8_make_valid(a->title, -1);
  GtkPrintDialog *d = gtk_print_dialog_new();
  gtk_print_dialog_set_title(d, title);
  gtk_print_dialog_print_file(d, NULL, NULL, f, NULL, on_printed, f);
  g_object_unref(d);
  g_free(title);
}
#else
static void ui_files_print(const UiAsk *a) { (void)a; ui_files_picked(NULL, "printing takes GTK 4.14"); }
#endif
/* Whether the program may have files that the user is said to have given it:
   every one of them is named, and none with signs that turn its letters
   around. */
static void on_let(GtkDialog *d, int response, gpointer data) {
  (void)data;
  ui_files_picked(response == GTK_RESPONSE_YES ? "yes" : NULL, NULL);
  gtk_window_destroy(GTK_WINDOW(d));
}
static char *ui_files_plain(const char *s) {
  char *valid = g_utf8_make_valid(s, -1);
  GString *out = g_string_new("");
  for (const char *p = valid; *p; p = g_utf8_next_char(p)) {
    gunichar c = g_utf8_get_char(p);
    GUnicodeType t = g_unichar_type(c);
    g_string_append_unichar(out, t == G_UNICODE_CONTROL || t == G_UNICODE_FORMAT || t == G_UNICODE_LINE_SEPARATOR || t == G_UNICODE_PARAGRAPH_SEPARATOR ? 0xfffd : c);
  }
  g_free(valid);
  return g_string_free(out, FALSE);
}
static void ui_files_let(const char *paths) {
  char **all = g_strsplit(paths, "\n", -1);
  guint n = g_strv_length(all);
  for (guint i = 0; i < n; i++) { char *was = all[i]; all[i] = ui_files_plain(was); g_free(was); }
  char *at = g_strjoinv("\n", all), *name = g_path_get_basename(all[0]), *ask = n == 1 ? g_strdup_printf("Let %s read \342\200\234%s\342\200\235?", g_get_application_name(), name) : g_strdup_printf("Let %s read these %u files?", g_get_application_name(), n);
  GtkWidget *d = gtk_message_dialog_new(NULL, 0, GTK_MESSAGE_QUESTION, GTK_BUTTONS_NONE, "%s", ask);
  gtk_message_dialog_format_secondary_text(GTK_MESSAGE_DIALOG(d), "%s", at);
  GtkWidget *no = gtk_dialog_add_button(GTK_DIALOG(d), "_Don\342\200\231t Allow", GTK_RESPONSE_NO);
  gtk_dialog_add_button(GTK_DIALOG(d), "_Allow", GTK_RESPONSE_YES);
  /* Enter may be on its way to the program */
  gtk_dialog_set_default_response(GTK_DIALOG(d), GTK_RESPONSE_NO);
  g_signal_connect(d, "response", G_CALLBACK(on_let), NULL);
  gtk_window_present(GTK_WINDOW(d));
  gtk_widget_grab_focus(no);
  g_free(ask);
  g_free(name);
  g_free(at);
  g_strfreev(all);
}
static gboolean ui_files_dialog(gpointer data) {
  const UiAsk *a = data;
  if (!ui_failed && a->kind == 'p') { ui_files_print(a); return G_SOURCE_REMOVE; }
  if (ui_failed) {
    ui_files_picked(NULL, "no display: a dialog needs a Wayland session (WAYLAND_DISPLAY and XDG_RUNTIME_DIR)");
    return G_SOURCE_REMOVE;
  }
  if (a->kind == 'g') { ui_files_let(a->name); return G_SOURCE_REMOVE; }
  char *title = g_utf8_make_valid(a->title, -1), *name = g_utf8_make_valid(a->name, -1);
  gboolean save = a->kind == 's';
  GtkFileChooserNative *d = gtk_file_chooser_native_new(title, NULL, save ? GTK_FILE_CHOOSER_ACTION_SAVE : a->kind == 'd' && !*a->kinds ? GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER : GTK_FILE_CHOOSER_ACTION_OPEN, NULL, NULL);
  if (save) gtk_file_chooser_set_current_name(GTK_FILE_CHOOSER(d), name);
  if (*a->kinds) {
    char **k = g_strsplit(a->kinds, "\n", -1), *all = g_strjoinv(", .", k), *label = g_strconcat(".", all, NULL);
    GtkFileFilter *f = gtk_file_filter_new();
    gtk_file_filter_set_name(f, label);
    for (int i = 0; k[i]; i++) gtk_file_filter_add_suffix(f, k[i]);
    gtk_file_chooser_add_filter(GTK_FILE_CHOOSER(d), f);
    g_object_unref(f);
    g_free(label);
    g_free(all);
    g_strfreev(k);
  }
  g_signal_connect(d, "response", G_CALLBACK(on_picked), NULL);
  gtk_native_dialog_show(GTK_NATIVE_DIALOG(d));
  g_free(title);
  g_free(name);
  return G_SOURCE_REMOVE;
}
G_GNUC_END_IGNORE_DEPRECATIONS
static void ui_files_show(const UiAsk *a) { g_idle_add(ui_files_dialog, (gpointer)a); }

static void ui_help(const char *name, void (*allow)(const char *dir)) {
  if (strcmp(name, UI_READER_NAME) == 0) ui_reader_help();
  if (strcmp(name, UI_STYLE_NAME) == 0) ui_style_help();
  ui_files_help(name, allow);
}
static const WUiHooks ui_hooks = { ui_help, ui_files_start, ui_connect, ui_run, ui_done, NULL };
__attribute__((constructor)) static void ui_register(void) { w_ui_hooks = &ui_hooks; }
