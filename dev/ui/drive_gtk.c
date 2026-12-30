/* limen_ui_gtk.c with a hand that works its widgets (dev/ui/drive.sh).
   UI_SCRIPT holds steps, "MS OP;...", MS from the start of the program, or
   later when the window is behind. KIND is a widget's letter in the backend
   and N counts those of a kind:
     cdN X Y click in a drawing, in points of its place in the window
     cKINDN press    tKINDN TEXT type    xKINDN TEXT type and Enter at once
     teN TEXT type at an editor's caret    zeN undo there
     heN FROM TO select there, in characters
     veN PATH paste a file there, veN picture one of 40 by 30, veN what is on
     the driver's own clipboard, deN the same dropped: on macOS
     geN Y the pointer at the part of its text that is so far down, and geN Y
     Y2 that part drawn there by its grip, for a moment, then let go: on macOS
     j I press button I of the bar beside that
     a KEY Down, Up, Enter or Escape, for what is offered at the caret
     kKINDN tick    oKINDN I choose    wKINDN I pick a row
   and for a canvas, whose kind is v:
     cvN X Y press and let go    gvN X Y X2 Y2 drag    rvN X Y the other button
     uvN DX DY the wheel    hvN X Y the pointer there, or hvN outside    tvN TEXT type in its field    ivN I choose line I
     of the menu the other button brought up    nvN KEY a key, as Pressed has
     it, with S- for shift, A- for alt or C- for Ctrl or Command before it
     rKINDN the other button on a widget, rwN I on row I of a list    i I choose
     line I of the menu that brought up    SwN I K press button K beside row I
     drawn to the list's start, or K- for the other way: not on Linux
     F TEXT in the field in the toolbar
     m I choose line I of the menus, or on macOS the one that says I
     b I press button I of the toolbar, or on macOS the one that says I, a line of
     a menu there too
     W N the window N points wide, and what its toolbar then has no room for is
     printed: on macOS
     f TEXT in the field over the sidebar, or f Down, Up, Enter or Escape there
     s I go to place I of the sidebar
     y NAME and Enter, for the place being named; y alone gives up
     l print the style on Linux, and on macOS where each widget stands
     e Enter in the first field    p a picture, to UI_SHOT-0.png, UI_SHOT-1.png, ...
     q the close button; pN and qN are for the Nth window, 0 the first
   A file dialog is worked by UI_PICK, "PATH;PATH;...", one for each in turn:
   the file to pick, or "" to cancel; on macOS also "yes" or "" for a
   file that was dropped or pasted, and where what is printed goes as a PDF. A picture of it goes to UI_SHOT-pick.png. */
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
/* window n, in the order they opened */
static GtkWidget *window(int n) {
  for (int i = 0; i < 100000; i++) if (ui_win(i) && n-- == 0) return ui_win(i)->window;
  return ui_window;
}
static void picture(GtkWidget *ui_window) {
  int w = gtk_widget_get_width(ui_window), h = gtk_widget_get_height(ui_window);
  GtkSnapshot *s = gtk_snapshot_new();
  gdk_paintable_snapshot(gtk_widget_paintable_new(ui_window), s, w, h);
  GskRenderNode *n = gtk_snapshot_free_to_node(s);
  if (!n || shot == 8) return;
  gsize len;
  const char *d = g_bytes_get_data(gdk_texture_save_to_png_bytes(gsk_renderer_render_texture(gtk_native_get_renderer(GTK_NATIVE(ui_window)), n, NULL)), &len);
  if (write(shots[shot++], d, len) < 0) perror("picture");
}
static void on_canvas(LimenCanvas *c, char step, char *text) {
  static const char *const names[][2] = { { "Enter", "Return" }, { "Backspace", "BackSpace" }, { "PageUp", "Page_Up" }, { "PageDown", "Page_Down" } };
  double at[4] = { 0 };
  char *p = text;
  for (int i = 0; i < 4 && *p; i++) at[i] = g_ascii_strtod(p, &p);
  switch (step) {
    case 'c': canvas_down(c, at[0], at[1], 0); canvas_up(c); break;
    case 'g': canvas_down(c, at[0], at[1], 0); canvas_move(c, at[2], at[3]); canvas_up(c); break;
    case 'r': canvas_aside(c, at[0], at[1]); break;
    case 'u': ui_board_wheel(&c->board, at[0], at[1]); break;
    case 'h': if (*text) on_over(NULL, at[0], at[1], c); else on_leave(NULL, c); break;
    case 't': {
      if (!c->text) { fprintf(stderr, "ui drive: no field for %s\n", text); break; }
      gtk_editable_delete_selection(GTK_EDITABLE(c->text));
      int to = gtk_editable_get_position(GTK_EDITABLE(c->text));
      gtk_editable_insert_text(GTK_EDITABLE(c->text), text, -1, &to);
      gtk_editable_set_position(GTK_EDITABLE(c->text), to);
      break;
    }
    case 'n': {
      GdkModifierType with = 0;
      for (; text[0] && text[1] == '-'; text += 2) with |= text[0] == 'S' ? GDK_SHIFT_MASK : text[0] == 'A' ? GDK_ALT_MASK : GDK_CONTROL_MASK;
      const char *name = text;
      for (int i = 0; i < 4; i++) if (strcmp(names[i][0], text) == 0) name = names[i][1];
      guint key = gdk_keyval_from_name(name);
      if (c->text) { if (!on_field_key(NULL, key, 0, with, c)) fprintf(stderr, "ui drive: the field has %s\n", text); }
      else if (!on_key(NULL, key, 0, with, c)) on_typed(NULL, text, c);
      break;
    }
    case 'i': {
      char name[16];
      snprintf(name, sizeof name, "own.i%d", atoi(text));
      if (!c->menu || !gtk_widget_activate_action(GTK_WIDGET(c), name, NULL)) fprintf(stderr, "ui drive: no line %s\n", text);
      if (c->menu) gtk_popover_popdown(GTK_POPOVER(c->menu));
      break;
    }
  }
}
static gboolean act(gpointer data) {
  char *c = data, *text = "";
  Ui *u = NULL;
  if (strcmp(c, "e") == 0) c = "ef0";
  if (c[0] == 'l') {
    gboolean dark;
    char *font;
    g_object_get(gtk_settings_get_default(), "gtk-application-prefer-dark-theme", &dark, "gtk-font-name", &font, NULL);
    printf("%s, %s\n", dark ? "dark" : "light", font);
    fflush(stdout);
    return G_SOURCE_REMOVE;
  }
  if (c[0] == 'm') {
    char name[40];
    snprintf(name, sizeof name, "menu.i%d", atoi(c + 1));
    if (!gtk_widget_activate_action(ui_window, name, NULL)) fprintf(stderr, "ui drive: no menu line %s\n", c + 1);
    return G_SOURCE_REMOVE;
  }
  if (c[0] == 'j') {
    Ui *u = nth('e', 0);
    GtkWidget *bar = u ? g_object_get_data(G_OBJECT(u->inner), "limen-marks") : NULL, *k = bar && gtk_widget_get_visible(bar) ? gtk_widget_get_first_child(bar) : NULL;
    for (int i = atoi(c + 1); k && i > 0; i--) k = gtk_widget_get_next_sibling(k);
    if (k) g_signal_emit_by_name(k, "clicked"); else fprintf(stderr, "ui drive: no button %s beside a selection\n", c + 1);
    return G_SOURCE_REMOVE;
  }
  if (c[0] == 'f') {   /* f TEXT in the search field, or a key there */
    Win *w = ui_win_of(ui_window);
    guint key = !strcmp(c + 2, "Enter") ? GDK_KEY_Return : !strcmp(c + 2, "Down") ? GDK_KEY_Down : !strcmp(c + 2, "Up") ? GDK_KEY_Up : !strcmp(c + 2, "Escape") ? GDK_KEY_Escape : 0;
    if (key) on_search_key(NULL, key, 0, 0, w); else gtk_editable_set_text(GTK_EDITABLE(w->search), c + 2);
    return G_SOURCE_REMOVE;
  }
  if (c[0] == 'F') {
    Win *w = ui_win_of(ui_window);
    if (w->seeker) gtk_editable_set_text(GTK_EDITABLE(w->seeker), c[1] ? c + 2 : ""); else fprintf(stderr, "ui drive: no field in the toolbar\n");
    return G_SOURCE_REMOVE;
  }
  if (c[0] == 'i' && c[1] == ' ') {
    char name[16];
    snprintf(name, sizeof name, "own.i%d", atoi(c + 2));
    GtkWidget *in = ui_win_of(ui_window)->middle, *menu = gtk_widget_get_last_child(in);
    if (!GTK_IS_POPOVER(menu) || !gtk_widget_activate_action(in, name, NULL)) fprintf(stderr, "ui drive: no line %s\n", c + 2);
    if (GTK_IS_POPOVER(menu)) gtk_popover_popdown(GTK_POPOVER(menu));
    return G_SOURCE_REMOVE;
  }
  if (c[0] == 'a') {
    Ui *u = nth('e', 0);
    if (!u || !on_offer_key(NULL, gdk_keyval_from_name(!strcmp(c + 2, "Enter") ? "Return" : c + 2), 0, 0, u)) fprintf(stderr, "ui drive: nothing is offered\n");
    return G_SOURCE_REMOVE;
  }
  if (c[0] == 'b') {
    GPtrArray *all = g_object_get_data(G_OBJECT(gtk_window_get_titlebar(GTK_WINDOW(ui_window))), "limen-tools");
    guint i = (guint)atoi(c + 1);
    if (all && i < all->len && GTK_IS_BUTTON(all->pdata[i]) && gtk_widget_get_sensitive(all->pdata[i])) g_signal_emit_by_name(all->pdata[i], "clicked");
    else fprintf(stderr, "ui drive: no button %s\n", c + 1);
    return G_SOURCE_REMOVE;
  }
  if (c[0] == 'y') {   /* the place being named: its name and Enter, or "y" alone to give up */
    Win *w = ui_win_of(ui_window);
    if (!w->namer) fprintf(stderr, "ui drive: nothing is being named\n");
    else if (c[1]) { gtk_editable_set_text(GTK_EDITABLE(w->namer), c + 1 + (c[1] == ' ')); g_signal_emit_by_name(w->namer, "activate"); }
    else ui_name_end(w, FALSE);
    return G_SOURCE_REMOVE;
  }
  if (c[0] == 's') {
    GtkListBox *l = GTK_LIST_BOX(ui_win_of(ui_window)->side);
    gtk_list_box_select_row(l, gtk_list_box_get_row_at_index(l, atoi(c + 1)));
    return G_SOURCE_REMOVE;
  }
  if (c[1] && c[0] != 'p' && c[0] != 'q') {
    text = c[3] ? c + 3 + (c[3] == ' ') : "";
    if (!(u = nth(c[1], c[2] - '0'))) { fprintf(stderr, "ui drive: no widget for %s\n", c); return G_SOURCE_REMOVE; }
    if (c[1] == 'v') { on_canvas((LimenCanvas *)u->inner, c[0], text); return G_SOURCE_REMOVE; }
  }
  switch (c[0]) {
    case 'r': {   /* where the pointer would be: on the row, or in the widget's middle */
      Win *w = ui_win_of(u->outer);
      GtkWidget *at = u->inner;
      if (c[1] == 'w' && *text) {
        for (at = gtk_widget_get_first_child(at); at; at = gtk_widget_get_next_sibling(at)) {
          GtkListItem *it = gtk_widget_get_first_child(at) ? g_object_get_data(G_OBJECT(gtk_widget_get_first_child(at)), "limen-item") : NULL;
          if (it && gtk_list_item_get_position(it) == (guint)atoi(text)) break;
        }
      }
      graphene_rect_t r;
      if (!at || !gtk_widget_compute_bounds(at, w->middle, &r)) { fprintf(stderr, "ui drive: no row %s\n", text); break; }
      double x = r.origin.x + r.size.width / 2, y = r.origin.y + r.size.height / 2;
      GtkWidget *hit = gtk_widget_pick(w->middle, x, y, GTK_PICK_DEFAULT);
      if (!hit || !ui_aside(w, hit, x, y)) fprintf(stderr, "ui drive: no menu there\n");
      break;
    }
    case 'c':
      if (c[1] == 'd') {
        const char *y = strchr(text, ' ');
        g_signal_emit_by_name(g_object_get_data(G_OBJECT(u->inner), "limen-spot"), "pressed", 1, g_ascii_strtod(text, NULL), y ? g_ascii_strtod(y, NULL) : 0.0);
      } else g_signal_emit_by_name(u->inner, "clicked");
      break;
    case 'x': case 't': {
      if (c[1] == 'e') { gtk_text_buffer_insert_at_cursor(gtk_text_view_get_buffer(GTK_TEXT_VIEW(u->inner)), text, -1); break; }
      int at = gtk_editable_get_position(GTK_EDITABLE(u->inner));
      gtk_editable_insert_text(GTK_EDITABLE(u->inner), text, -1, &at);
      gtk_editable_set_position(GTK_EDITABLE(u->inner), at);
      if (c[0] == 'x') act((char[]){ 'e', c[1], c[2], 0 });
      break;
    }
    case 'k': gtk_check_button_set_active(GTK_CHECK_BUTTON(u->inner), !gtk_check_button_get_active(GTK_CHECK_BUTTON(u->inner))); break;
    case 'o': gtk_drop_down_set_selected(GTK_DROP_DOWN(u->inner), (guint)atoi(text)); break;
    case 'w': gtk_single_selection_set_selected(GTK_SINGLE_SELECTION(gtk_list_view_get_model(GTK_LIST_VIEW(u->inner))), (guint)atoi(text)); break;
    case 'e': g_signal_emit_by_name(gtk_editable_get_delegate(GTK_EDITABLE(u->inner)), "activate"); break;
    case 'h': {
      int a = 0, b = 0;
      GtkTextIter from, to;
      sscanf(text, "%d %d", &a, &b);
      GtkTextBuffer *all = gtk_text_view_get_buffer(GTK_TEXT_VIEW(u->inner));
      gtk_text_buffer_get_iter_at_offset(all, &from, a);
      gtk_text_buffer_get_iter_at_offset(all, &to, b);
      gtk_text_buffer_select_range(all, &from, &to);
      break;
    }
    case 'z': gtk_text_buffer_undo(gtk_text_view_get_buffer(GTK_TEXT_VIEW(u->inner))); break;
    case 'p': picture(window(c[1] ? c[1] - '0' : 0)); break;
    case 'q': gtk_window_close(GTK_WINDOW(window(c[1] ? c[1] - '0' : 0))); break;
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
  /* a line that cannot be used may be waiting for a dialog's end */
  if (op[1] == 'm' && now - acted < 20000000) {
    char name[16];
    snprintf(name, sizeof name, "i%d", atoi(op + 2));
    if (!ui_win(0)->acts || !g_action_group_get_action_enabled(ui_win(0)->acts, name)) return G_SOURCE_CONTINUE;
  }
  char *end = strchr(op, ';');
  left = end ? end + 1 : op + strlen(op);
  if (end) *end = 0;
  before = ms;
  waits = op[1] != 'p' && op[1] != 'l' && strcmp(op + 1, "q") != 0;
  acted = g_get_monotonic_time();
  act(op + 1);
  return G_SOURCE_CONTINUE;
}
/* ---------- in the helper that shows file dialogs ---------- */
static char *picks;
static gint64 seen;
G_GNUC_BEGIN_IGNORE_DEPRECATIONS
static gboolean pick(gpointer data) {
  static gboolean set;
  GListModel *all = gtk_window_get_toplevels();
  for (guint i = 0; i < g_list_model_get_n_items(all); i++) {
    GtkWidget *w = g_list_model_get_item(all, i);
    g_object_unref(w);
    /* no printer here: that dialog is given up, whatever UI_PICK says */
    if (strcmp(G_OBJECT_TYPE_NAME(w), "GtkPrintUnixDialog") == 0 && gtk_widget_get_mapped(w)) {
      char *end = strchr(picks, ';');
      picks = end ? end + 1 : picks + strlen(picks);
      gtk_dialog_response(GTK_DIALOG(w), GTK_RESPONSE_CANCEL);
      return G_SOURCE_CONTINUE;
    }
    if (!GTK_IS_FILE_CHOOSER(w) || !gtk_widget_get_mapped(w)) continue;
    char *end = strchr(picks, ';');
    if (!seen) seen = g_get_monotonic_time();
    /* it reads the folder in the background */
    if (g_get_monotonic_time() - seen < (set ? 1600000 : 800000)) return G_SOURCE_CONTINUE;
    if (!set) {
      if (end) *end = 0;
      if (*picks) {
        GFile *f = g_file_new_for_path(picks);
        gboolean save = gtk_file_chooser_get_action(GTK_FILE_CHOOSER(w)) == GTK_FILE_CHOOSER_ACTION_SAVE;
        GFile *dir = g_file_get_parent(f);
        if (save) {
          char *name = g_file_get_basename(f);
          gtk_file_chooser_set_current_folder(GTK_FILE_CHOOSER(w), dir, NULL);
          gtk_file_chooser_set_current_name(GTK_FILE_CHOOSER(w), name);
          g_free(name);
        } else gtk_file_chooser_set_file(GTK_FILE_CHOOSER(w), f, NULL);
        g_object_unref(dir);
        g_object_unref(f);
      }
      if (end) *end = ';';
      set = TRUE;
      return G_SOURCE_CONTINUE;
    }
    picture(w);
    gboolean some = *picks && *picks != ';';
    picks = end ? end + 1 : picks + strlen(picks);
    set = FALSE;
    seen = 0;
    gtk_dialog_response(GTK_DIALOG(w), some ? GTK_RESPONSE_ACCEPT : GTK_RESPONSE_CANCEL);
    return G_SOURCE_CONTINUE;
  }
  return G_SOURCE_CONTINUE;
}
G_GNUC_END_IGNORE_DEPRECATIONS
__attribute__((constructor)) static void drive(int argc, char **argv) {
  if (argc > 0 && (strcmp(argv[0], UI_FILES_NAME) == 0 || strcmp(argv[0], UI_RECENT_NAME) == 0)) {
    char f[4096], *to = getenv("UI_SHOT");
    snprintf(f, sizeof f, "%s-pick.png", to ? to : "/dev/null");
    for (int i = 0; i < 8; i++) shots[i] = open(f, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0644);
    picks = strdup(getenv("UI_PICK") ? getenv("UI_PICK") : "");
    g_timeout_add(50, pick, NULL);
    return;
  }
  char *s = getenv("UI_SCRIPT"), *shot_name = getenv("UI_SHOT"), f[4096];
  for (int i = 0; i < 8 && shot_name; i++) {
    snprintf(f, sizeof f, "%s-%d.png", shot_name, i);
    shots[i] = open(f, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0644);
  }
  left = strdup(s ? s : "");
  acted = g_get_monotonic_time();
  g_timeout_add(10, tick, NULL);
}
