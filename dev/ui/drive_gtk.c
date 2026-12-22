/* limen_ui_gtk.c with a hand that works its widgets (dev/ui/drive.sh).
   UI_SCRIPT holds steps, "MS OP;...", MS from the start of the program, or
   later when the window is behind. KIND is a widget's letter in the backend
   and N counts those of a kind:
     cKINDN press    tKINDN TEXT type    xKINDN TEXT type and Enter at once
     kKINDN tick    oKINDN I choose    wKINDN I pick a row
     m I choose line I of the menus
     e Enter in the first field    p a picture, to UI_SHOT-0.png, UI_SHOT-1.png, ...
     q the close button */
#include "../../src/runtime/limen_ui_gtk.c"
#include <fcntl.h>
#include <stdio.h>
static int shots[8], shot;   /* opened before the sandbox */
static Ui *nth(char k, int n) {
  for (int i = 1; i < 100000; i++) {
    Ui *u = g_hash_table_lookup(ui_all, GINT_TO_POINTER(i));
    if (u && u->kind == k && n-- == 0) return u;
  }
  return NULL;
}
static void picture(void) {
  int w = gtk_widget_get_width(ui_window), h = gtk_widget_get_height(ui_window);
  GtkSnapshot *s = gtk_snapshot_new();
  gdk_paintable_snapshot(gtk_widget_paintable_new(ui_window), s, w, h);
  GskRenderNode *n = gtk_snapshot_free_to_node(s);
  if (!n || shot == 8) return;
  gsize len;
  const char *d = g_bytes_get_data(gdk_texture_save_to_png_bytes(gsk_renderer_render_texture(gtk_native_get_renderer(GTK_NATIVE(ui_window)), n, NULL)), &len);
  if (write(shots[shot++], d, len) < 0) perror("picture");
}
static gboolean act(gpointer data) {
  char *c = data, *text = "";
  Ui *u = NULL;
  if (c[0] == 'e') c = "ef0";
  if (c[0] == 'm') {
    char name[40];
    snprintf(name, sizeof name, "menu.i%d", atoi(c + 1));
    if (!gtk_widget_activate_action(ui_window, name, NULL)) fprintf(stderr, "ui drive: no menu line %s\n", c + 1);
    return G_SOURCE_REMOVE;
  }
  if (c[1]) {
    text = c + 3 + (c[3] == ' ');
    if (!(u = nth(c[1], c[2] - '0'))) { fprintf(stderr, "ui drive: no widget for %s\n", c); return G_SOURCE_REMOVE; }
  }
  switch (c[0]) {
    case 'c': g_signal_emit_by_name(u->inner, "clicked"); break;
    case 'x': case 't': {
      int at = gtk_editable_get_position(GTK_EDITABLE(u->inner));
      gtk_editable_insert_text(GTK_EDITABLE(u->inner), text, -1, &at);
      gtk_editable_set_position(GTK_EDITABLE(u->inner), at);
      if (c[0] == 'x') act("e");
      break;
    }
    case 'k': gtk_check_button_set_active(GTK_CHECK_BUTTON(u->inner), !gtk_check_button_get_active(GTK_CHECK_BUTTON(u->inner))); break;
    case 'o': gtk_drop_down_set_selected(GTK_DROP_DOWN(u->inner), (guint)atoi(text)); break;
    case 'w': gtk_single_selection_set_selected(GTK_SINGLE_SELECTION(gtk_list_view_get_model(GTK_LIST_VIEW(u->inner))), (guint)atoi(text)); break;
    case 'e': g_signal_emit_by_name(gtk_editable_get_delegate(GTK_EDITABLE(u->inner)), "activate"); break;
    case 'p': picture(); break;
    case 'q': gtk_window_close(GTK_WINDOW(ui_window)); break;
  }
  return G_SOURCE_REMOVE;
}
/* Each step comes its time after the one before, and once the window shows
   what that one did (or after 5 s, should it change nothing), so a slow
   machine works the same. */
static char *left;
static gint64 acted;
static long before;
static gboolean waits;
static gboolean tick(gpointer d) {
  (void)d;
  gint64 now = g_get_monotonic_time();
  if (!*left) return G_SOURCE_REMOVE;
  char *op;
  long ms = strtol(left, &op, 10);
  if (now - acted < (ms - before) * 1000 || (waits && ui_acked <= acted && now - acted < 5000000)) return G_SOURCE_CONTINUE;
  if (!ui_window || !ui_acked) return G_SOURCE_CONTINUE;
  char *end = strchr(op, ';');
  left = end ? end + 1 : op + strlen(op);
  if (end) *end = 0;
  before = ms;
  waits = op[1] != 'p' && op[1] != 'q';
  acted = g_get_monotonic_time();
  act(op + 1);
  return G_SOURCE_CONTINUE;
}
__attribute__((constructor)) static void drive(void) {
  char *s = getenv("UI_SCRIPT"), *shot_name = getenv("UI_SHOT"), f[4096];
  for (int i = 0; i < 8 && shot_name; i++) {
    snprintf(f, sizeof f, "%s-%d.png", shot_name, i);
    shots[i] = open(f, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0644);
  }
  left = strdup(s ? s : "");
  acted = g_get_monotonic_time();
  g_timeout_add(10, tick, NULL);
}
