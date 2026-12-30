/* limen_ui_gtk.c with a hand that works its widgets (dev/ui/drive.sh).
   UI_SCRIPT holds steps, "MS OP;...", MS from the start of the program, or
   later when the window is behind. KIND is a widget's letter in the backend
   and N counts those of a kind:
     cdN X Y click in a drawing, in points of its place in the window
     cKINDN press    tKINDN TEXT type    xKINDN TEXT type and Enter at once
     teN TEXT type at an editor's caret    zeN undo there
     heN FROM TO select there, in characters
     veN PATH paste a file there, veN picture one of 40 by 30, deN the same
     dropped; on macOS without a PATH what is on the driver's own clipboard
     geN Y the pointer at the part of its text that is so far down, and geN Y
     Y2 that part drawn there by its grip, for a moment, then let go; on Linux
     geN Y f the arrow beside it
     j I press button I of the bar beside that
     a KEY Down, Up, Enter or Escape, for what is offered at the caret
     kKINDN tick    oKINDN I choose    wKINDN I pick a row
   and for a canvas, whose kind is v:
     cvN X Y press and let go    gvN X Y X2 Y2 drag    rvN X Y the other button
     uvN DX DY the wheel, uvN DX DY f fingers that leave the trackpad at so
     many points a second, on Linux    hvN X Y the pointer there, or hvN
     outside    tvN TEXT type in its field    ivN I choose line I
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
     Z N SEED N things done at random, one every 7 ms, and D what stands in the
     windows, printed once nothing has changed for a second: on Linux
     L print the font of the first editor's code, on Linux
     l print the style on Linux, and on macOS where each widget stands
     e Enter in the first field    p a picture, to UI_SHOT-0.png, UI_SHOT-1.png, ...
     q the close button; pN and qN are for the Nth window, 0 the first
   A file dialog is worked by UI_PICK, "PATH;PATH;...", one for each in turn:
   the file to pick, or "" to cancel; also "yes" or "" for a file that was
   dropped or pasted, and on macOS where what is printed goes as a PDF. A
   picture of it goes to UI_SHOT-pick.png. */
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
    case 'u':
      if (strchr(text, 'f')) on_glide(NULL, at[0], at[1], c);
      else ui_board_wheel(&c->board, at[0], at[1]);
      break;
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
/* What stands in the windows, a line each: what it is, how it looks and what it
   says. What GTK makes and drops as it likes, as the lines of a list that are in
   sight, is not in it. */
static void printed(const char *name, const char *s) {
  char *e = g_strescape(s ? s : "", NULL);
  printf(" %s=\"%s\"", name, e);
  g_free(e);
}
static int by_name(gconstpointer a, gconstpointer b) { return strcmp(*(char *const *)a, *(char *const *)b); }
static void tree(GtkWidget *w, int deep) {
  if (GTK_IS_POPOVER(w) || GTK_IS_SCROLLBAR(w) || !strcmp(G_OBJECT_TYPE_NAME(w), "GtkMagnifier")) return;
  printf("%*s%s", deep * 2, "", G_OBJECT_TYPE_NAME(w));
  char **css = gtk_widget_get_css_classes(w);
  qsort(css, g_strv_length(css), sizeof *css, by_name);
  /* those go with the keys, with what is being pressed and with the room there was */
  static const char *const passing[] = { "default", "keyboard-activating", "left", "right", "top", "bottom", NULL };
  for (int i = 0; css[i]; i++) if (!g_strv_contains(passing, css[i])) printf(" .%s", css[i]);
  g_strfreev(css);
  if (!gtk_widget_get_visible(w)) { printf(" hidden\n"); return; }
  if (!gtk_widget_get_sensitive(w)) printf(" off");
  printf(" %d%d %d %d %d %d", gtk_widget_get_hexpand(w), gtk_widget_get_vexpand(w), gtk_widget_get_margin_start(w), gtk_widget_get_margin_end(w), gtk_widget_get_margin_top(w), gtk_widget_get_margin_bottom(w));
  if (gtk_widget_get_tooltip_text(w)) printed("tip", gtk_widget_get_tooltip_text(w));
  if (GTK_IS_WINDOW(w)) printed("title", gtk_window_get_title(GTK_WINDOW(w)));
  if (GTK_IS_LABEL(w)) printed("text", gtk_label_get_text(GTK_LABEL(w)));
  if ((GTK_IS_ENTRY(w) && !GTK_IS_LIST_BOX_ROW(gtk_widget_get_ancestor(w, GTK_TYPE_LIST_BOX_ROW))) || GTK_IS_SEARCH_ENTRY(w)) printed("text", gtk_editable_get_text(GTK_EDITABLE(w)));
  if (GTK_IS_ENTRY(w)) printed("hint", gtk_entry_get_placeholder_text(GTK_ENTRY(w)));
  if (GTK_IS_IMAGE(w)) printed("icon", gtk_image_get_icon_name(GTK_IMAGE(w)));
  if (GTK_IS_CHECK_BUTTON(w)) printf(" on=%d", gtk_check_button_get_active(GTK_CHECK_BUTTON(w)));
  if (GTK_IS_TOGGLE_BUTTON(w) && !GTK_IS_MENU_BUTTON(gtk_widget_get_parent(w)) && !GTK_IS_DROP_DOWN(gtk_widget_get_parent(w))) printf(" on=%d", gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(w)));
  if (GTK_IS_PROGRESS_BAR(w)) printf(" at=%g", gtk_progress_bar_get_fraction(GTK_PROGRESS_BAR(w)));
  if (GTK_IS_LIST_BOX_ROW(w)) printf(" chosen=%d", gtk_list_box_row_is_selected(GTK_LIST_BOX_ROW(w)));
  if (GTK_IS_TEXT_VIEW(w)) {
    GtkTextIter a, z;
    GtkTextBuffer *b = gtk_text_view_get_buffer(GTK_TEXT_VIEW(w));
    gtk_text_buffer_get_bounds(b, &a, &z);
    char *s = gtk_text_buffer_get_text(b, &a, &z, TRUE);
    printed("text", s);
    g_free(s);
    /* the looks: where each begins and ends */
    for (gtk_text_buffer_get_start_iter(b, &a); !gtk_text_iter_is_end(&a) && G_OBJECT_TYPE(w) == limen_text_get_type(); gtk_text_iter_forward_to_tag_toggle(&a, NULL)) {
      GSList *all = gtk_text_iter_get_tags(&a);
      printf(" %d", gtk_text_iter_get_offset(&a));
      for (GSList *t = all; t; t = t->next) { char *n; g_object_get(t->data, "name", &n, NULL); printf("(%s)", n); g_free(n); }
      g_slist_free(all);
    }
  }
  if (GTK_IS_LIST_VIEW(w) || GTK_IS_DROP_DOWN(w)) {
    GListModel *m = GTK_IS_DROP_DOWN(w) ? gtk_drop_down_get_model(GTK_DROP_DOWN(w)) : gtk_single_selection_get_model(GTK_SINGLE_SELECTION(gtk_list_view_get_model(GTK_LIST_VIEW(w))));
    guint at = GTK_IS_DROP_DOWN(w) ? gtk_drop_down_get_selected(GTK_DROP_DOWN(w)) : gtk_single_selection_get_selected(GTK_SINGLE_SELECTION(gtk_list_view_get_model(GTK_LIST_VIEW(w))));
    printf(" at=%d", (int)at);
    for (guint i = 0; i < g_list_model_get_n_items(m); i++) printed("row", gtk_string_list_get_string(GTK_STRING_LIST(m), i));
  }
  printf("\n");
  if (GTK_IS_LIST_VIEW(w) || GTK_IS_DROP_DOWN(w) || GTK_IS_ENTRY(w) || GTK_IS_TEXT_VIEW(w) || GTK_IS_WINDOW_CONTROLS(w)) return;
  for (GtkWidget *k = gtk_widget_get_first_child(w); k; k = gtk_widget_get_next_sibling(k)) tree(k, deep + 1);
}
/* Something the user could do, to any widget there is. */
static GRand *dice;
static void any(GtkWidget *w, GPtrArray *to) {
  if (!gtk_widget_get_mapped(w) || !gtk_widget_is_sensitive(w)) return;
  g_ptr_array_add(to, w);
  for (GtkWidget *k = gtk_widget_get_first_child(w); k; k = gtk_widget_get_next_sibling(k)) any(k, to);
}
static void anything(void) {
  GPtrArray *all = g_ptr_array_new();
  GListModel *tops = gtk_window_get_toplevels();
  for (guint i = 0; i < g_list_model_get_n_items(tops); i++) { GtkWidget *w = g_list_model_get_item(tops, i); any(w, all); g_object_unref(w); }
  for (int tries = 0; tries < 40 && all->len; tries++) {
    GtkWidget *w = all->pdata[g_rand_int_range(dice, 0, (gint32)all->len)];
    int n = g_rand_int_range(dice, 0, 6);
    if (gtk_widget_get_ancestor(w, GTK_TYPE_WINDOW_CONTROLS)) continue;
    if (GTK_IS_BUTTON(w) || GTK_IS_CHECK_BUTTON(w) || GTK_IS_LIST_BOX_ROW(w)) { gtk_widget_activate(w); break; }
    if (GTK_IS_ENTRY(w) || GTK_IS_SEARCH_ENTRY(w)) {
      int at = 0;
      if (n < 2) gtk_widget_grab_focus(w);
      else if (n < 4) gtk_editable_insert_text(GTK_EDITABLE(w), "x é", -1, &at);
      else if (n < 5) gtk_editable_set_text(GTK_EDITABLE(w), "");
      else g_signal_emit_by_name(w, "activate");
      break;
    }
    if (GTK_IS_TEXT_VIEW(w) && gtk_text_view_get_editable(GTK_TEXT_VIEW(w))) {
      GtkTextBuffer *b = gtk_text_view_get_buffer(GTK_TEXT_VIEW(w));
      if (n < 2) gtk_widget_grab_focus(w);
      else if (n < 3) gtk_text_buffer_insert_at_cursor(b, "x é\n", -1);
      else if (n < 4) { GtkTextIter a, z; gtk_text_buffer_get_bounds(b, &a, &z); gtk_text_buffer_select_range(b, &a, &z); }
      else if (n < 5) gtk_text_buffer_delete_selection(b, TRUE, TRUE);
      else gtk_text_buffer_undo(b);
      break;
    }
    if (GTK_IS_DROP_DOWN(w)) { gtk_drop_down_set_selected(GTK_DROP_DOWN(w), (guint)n); break; }
    if (GTK_IS_LIST_VIEW(w)) { gtk_single_selection_set_selected(GTK_SINGLE_SELECTION(gtk_list_view_get_model(GTK_LIST_VIEW(w))), (guint)n); break; }
    if (G_OBJECT_TYPE(w) == limen_canvas_get_type()) {
      LimenCanvas *c = (LimenCanvas *)w;
      if (n == 0) { canvas_down(c, 20, 20, 0); canvas_move(c, 60, 90); canvas_up(c); }
      else if (n == 1) canvas_aside(c, 30, 30);
      else if (n == 2) ui_board_wheel(&c->board, 3, -40);
      else if (!c->text && !on_key(NULL, GDK_KEY_Left, 0, GDK_SHIFT_MASK, c)) on_typed(NULL, "é", c);
      break;
    }
    /* a menu of whatever is there */
    Win *at = ui_win_of(w);
    graphene_rect_t r;
    if (n == 0 && at && gtk_widget_is_ancestor(w, at->middle) && gtk_widget_compute_bounds(w, at->middle, &r)) { ui_aside(at, w, r.origin.x + 1, r.origin.y + 1); break; }
  }
  g_ptr_array_free(all, TRUE);
}
static int acts;
static gboolean anything_more(gpointer d) {
  (void)d;
  if (!ui_window) return G_SOURCE_REMOVE;
  anything();
  return --acts > 0 ? G_SOURCE_CONTINUE : G_SOURCE_REMOVE;
}
static gboolean let_go(gpointer t) { picture(ui_window); on_grip_up(NULL, 0, 0, t); return G_SOURCE_REMOVE; }
static gboolean act(gpointer data) {
  char *c = data, *text = "";
  Ui *u = NULL;
  if (c[0] == 'D') {
    for (int i = 0; i < 100000; i++) if (ui_win(i)) tree(ui_win(i)->window, 0);
    fflush(stdout);
    return G_SOURCE_REMOVE;
  }
  if (c[0] == 'Z') {
    int seed = 1;
    sscanf(c + 1, "%d %d", &acts, &seed);
    dice = g_rand_new_with_seed((guint32)seed);
    g_timeout_add(7, anything_more, NULL);
    return G_SOURCE_REMOVE;
  }
  if (strcmp(c, "e") == 0) c = "ef0";
  if (c[0] == 'l') {
    gboolean dark;
    char *font;
    g_object_get(gtk_settings_get_default(), "gtk-application-prefer-dark-theme", &dark, "gtk-font-name", &font, NULL);
    printf("%s, %s\n", dark ? "dark" : "light", font);
    fflush(stdout);
    return G_SOURCE_REMOVE;
  }
  if (c[0] == 'L') {
    Ui *u = nth('e', 0);
    PangoContext *at = gtk_widget_get_pango_context(u->inner);
    PangoFont *f = pango_context_load_font(at, pango_context_get_font_description(at));
    char *said = pango_font_description_to_string(pango_font_describe(f));
    printf("%s\n", said);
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
    case 'v': case 'd': {   /* on the clipboard, which is this program's own then, or as the drop has it */
      GValue v = G_VALUE_INIT;
      if (!strcmp(text, "picture")) {
        guint32 *all = g_new0(guint32, 40 * 30);
        GBytes *b = g_bytes_new_take(all, 40 * 30 * 4);
        GdkTexture *t = gdk_memory_texture_new(40, 30, GDK_MEMORY_DEFAULT, b, 160);
        g_bytes_unref(b);
        g_value_init(&v, GDK_TYPE_TEXTURE);
        g_value_take_object(&v, t);
      } else {
        GFile *f = g_file_new_for_path(text);
        g_value_init(&v, GDK_TYPE_FILE_LIST);
        g_value_take_boxed(&v, gdk_file_list_new_from_array(&f, 1));
        g_object_unref(f);
      }
      if (c[0] == 'd') { if (!on_given(NULL, &v, 0, 0, u->inner)) fprintf(stderr, "ui drive: it is not taken\n"); }
      else {
        gdk_clipboard_set_value(gtk_widget_get_clipboard(u->inner), &v);
        g_signal_emit_by_name(u->inner, "paste-clipboard");
      }
      g_value_unset(&v);
      break;
    }
    case 'g': {
      LimenText *t = (LimenText *)u->inner;
      double y = 0, y2 = -1;
      char f = 0;
      if (sscanf(text, "%lf %c", &y, &f) == 2 && f != 'f') sscanf(text, "%lf %lf", &y, &y2);
      grip_over(t, t->margin - (f == 'f' ? 10 : 30), y);
      if (t->grip < 0) { fprintf(stderr, "ui drive: no part there\n"); break; }
      if (f == 'f') { ui_event(-16, ui_win_of(u->inner)->id, part_of(t, t->grip)->from, "fold"); break; }
      if (y2 < 0) break;
      t->held = t->moved = TRUE;
      t->at_y = y2;
      grip_pull(t);
      g_timeout_add(300, let_go, t);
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
  if (op[1] == 'D' && (acts > 0 || now - ui_acked < 1000000)) return G_SOURCE_CONTINUE;
  char *end = strchr(op, ';');
  left = end ? end + 1 : op + strlen(op);
  if (end) *end = 0;
  before = ms;
  waits = op[1] != 'p' && op[1] != 'Z' && op[1] != 'D' && op[1] != 'l' && op[1] != 'L' && strcmp(op + 1, "q") != 0;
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
    if ((!GTK_IS_FILE_CHOOSER(w) && !GTK_IS_MESSAGE_DIALOG(w)) || !gtk_widget_get_mapped(w)) continue;
    char *end = strchr(picks, ';');
    if (!seen) seen = g_get_monotonic_time();
    /* it reads the folder in the background */
    if (g_get_monotonic_time() - seen < (set ? 1600000 : 800000)) return G_SOURCE_CONTINUE;
    if (!set && GTK_IS_MESSAGE_DIALOG(w)) set = TRUE;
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
    gtk_dialog_response(GTK_DIALOG(w), some ? GTK_IS_MESSAGE_DIALOG(w) ? GTK_RESPONSE_YES : GTK_RESPONSE_ACCEPT : GTK_RESPONSE_CANCEL);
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
