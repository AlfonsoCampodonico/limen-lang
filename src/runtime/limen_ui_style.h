/* The std `ui` module on Linux: the desktop's style. Pasted into
   limen_ui_gtk.c (selfhost/sources.lmn).

   Whether windows are dark, and in which font, is known to the desktop's
   services, over a D-Bus that a program inside the sandbox cannot reach. So
   under `--grant ui=window` the program starts itself once more before it
   enters the sandbox, as a helper that asks, and tells the program, then and
   whenever the user changes it. Nothing goes the other way: the helper reads
   nothing from the program, and ends when it does.

   It writes lines, "NAME VALUE", with the names in `us_names`, and a line
   "." once the first are there. */
#define UI_STYLE_NAME "limen-ui-style"   /* the helper's argv[0] */
#define US_LOOK "org.freedesktop.appearance"
#define US_GNOME "org.gnome.desktop.interface"
static const char *const us_names[] = { "color-scheme", "font-name", "text-scaling-factor", "icon-theme", "enable-animations", NULL };

/* ---------- the helper ---------- */

static void us_tell(const char *name, GVariant *v) {
  gboolean known = FALSE;
  for (int i = 0; us_names[i]; i++) known = known || strcmp(us_names[i], name) == 0;
  char b[512], num[G_ASCII_DTOSTR_BUF_SIZE];
  if (!known) return;
  if (g_variant_is_of_type(v, G_VARIANT_TYPE_UINT32)) snprintf(b, sizeof b, "%s %u\n", name, g_variant_get_uint32(v));
  else if (g_variant_is_of_type(v, G_VARIANT_TYPE_BOOLEAN)) snprintf(b, sizeof b, "%s %d\n", name, g_variant_get_boolean(v));
  else if (g_variant_is_of_type(v, G_VARIANT_TYPE_DOUBLE)) snprintf(b, sizeof b, "%s %s\n", name, g_ascii_dtostr(num, sizeof num, g_variant_get_double(v)));
  else if (g_variant_is_of_type(v, G_VARIANT_TYPE_STRING) && strlen(g_variant_get_string(v, NULL)) < 400 && !strchr(g_variant_get_string(v, NULL), '\n'))
    snprintf(b, sizeof b, "%s %s\n", name, g_variant_get_string(v, NULL));
  else return;
  if (ui_files_put(3, b, strlen(b)) != 0) _exit(0);
}
/* GNOME's own word for dark is a text, and the other desktops' a number */
static void us_heard(const char *space, const char *name, GVariant *v) {
  gboolean scheme = strcmp(name, "color-scheme") == 0;
  if (strcmp(space, US_LOOK) == 0 ? scheme : strcmp(space, US_GNOME) == 0 && !scheme) us_tell(name, v);
}
static void us_changed(GDBusConnection *c, const char *from, const char *path, const char *face, const char *what, GVariant *args, gpointer data) {
  (void)c; (void)from; (void)path; (void)face; (void)what; (void)data;
  if (!g_variant_is_of_type(args, G_VARIANT_TYPE("(ssv)"))) return;
  const char *space, *name;
  GVariant *v;
  g_variant_get(args, "(&s&sv)", &space, &name, &v);
  us_heard(space, name, v);
  g_variant_unref(v);
}
/* A desktop without the portal may still have GNOME's settings. */
static void us_own_changed(GSettings *s, const char *key, gpointer data) {
  (void)data;
  GVariant *v = g_settings_get_value(s, key);
  if (strcmp(key, "color-scheme") == 0) {
    GVariant *n = g_variant_ref_sink(g_variant_new_uint32(strcmp(g_variant_get_string(v, NULL), "prefer-dark") == 0));
    us_tell(key, n);
    g_variant_unref(n);
  } else us_tell(key, v);
  g_variant_unref(v);
}
static void us_own(void) {
  GSettingsSchemaSource *all = g_settings_schema_source_get_default();
  GSettingsSchema *schema = all ? g_settings_schema_source_lookup(all, US_GNOME, TRUE) : NULL;
  if (!schema) return;
  GSettings *s = g_settings_new(US_GNOME);
  for (int i = 0; us_names[i]; i++) if (g_settings_schema_has_key(schema, us_names[i])) us_own_changed(s, us_names[i], NULL);
  g_signal_connect(s, "changed", G_CALLBACK(us_own_changed), NULL);
  g_settings_schema_unref(schema);
}
static gboolean us_portal(void) {
  GDBusConnection *desk = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
  if (!desk) return FALSE;
  const char *who = "org.freedesktop.portal.Desktop", *at = "/org/freedesktop/portal/desktop", *face = "org.freedesktop.portal.Settings";
  g_dbus_connection_signal_subscribe(desk, who, face, "SettingChanged", at, NULL, G_DBUS_SIGNAL_FLAGS_NONE, us_changed, NULL, NULL);
  const char *const spaces[] = { US_LOOK, US_GNOME, NULL };
  GVariant *r = g_dbus_connection_call_sync(desk, who, at, face, "ReadAll", g_variant_new("(^as)", spaces), G_VARIANT_TYPE("(a{sa{sv}})"), G_DBUS_CALL_FLAGS_NONE, 5000, NULL, NULL);
  if (!r) return FALSE;
  GVariantIter *in, *keys;
  const char *space, *name;
  GVariant *v;
  int n = 0;
  g_variant_get(r, "(a{sa{sv}})", &in);
  while (g_variant_iter_loop(in, "{&sa{sv}}", &space, &keys))
    while (g_variant_iter_loop(keys, "{&sv}", &name, &v)) { us_heard(space, name, v); n++; }
  g_variant_iter_free(in);
  g_variant_unref(r);
  return n > 0;
}
static gboolean us_gone(int fd, GIOCondition c, gpointer d) { (void)fd; (void)c; (void)d; _exit(0); }
static void ui_style_help(void) {
  signal(SIGPIPE, SIG_IGN);
  fcntl(3, F_SETFD, FD_CLOEXEC);
  g_unix_fd_add(3, G_IO_HUP | G_IO_ERR, us_gone, NULL);
  if (!us_portal()) us_own();
  if (ui_files_put(3, ".\n", 2) != 0) _exit(0);
  g_main_loop_run(g_main_loop_new(NULL, FALSE));
  _exit(0);
}

/* ---------- the program ---------- */

static int us_from = -1;          /* the helper */
static GString *us_text;          /* the start of a line that has not ended */

/* Start the helper: before the sandbox, and before any thread. */
static void ui_style_start(void) {
  int s[2];
  if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, s) != 0) return;
  /* a descriptor put on itself would stay closed on exec */
  int theirs = fcntl(s[1], F_DUPFD_CLOEXEC, 10);
  close(s[1]);
  posix_spawn_file_actions_t f;
  posix_spawn_file_actions_init(&f);
  posix_spawn_file_actions_adddup2(&f, theirs, 3);
  char *argv[] = { UI_STYLE_NAME, NULL };
  pid_t pid;
  if (theirs >= 0 && posix_spawn(&pid, "/proc/self/exe", &f, NULL, argv, environ) == 0) us_from = s[0]; else close(s[0]);
  posix_spawn_file_actions_destroy(&f);
  if (theirs >= 0) close(theirs);
}
static void us_set(const char *name, const char *v) {
  GtkSettings *s = gtk_settings_get_default();
  if (!s) return;
  if (strcmp(name, "color-scheme") == 0) {
    g_object_set(s, "gtk-application-prefer-dark-theme", v[0] == '1', NULL);
    /* newer versions of GTK have this for it */
    GParamSpec *p = g_object_class_find_property(G_OBJECT_GET_CLASS(s), "gtk-interface-color-scheme");
    GEnumValue *e = p && G_IS_PARAM_SPEC_ENUM(p) ? g_enum_get_value_by_nick(G_PARAM_SPEC_ENUM(p)->enum_class, v[0] == '1' ? "dark" : v[0] == '2' ? "light" : "default") : NULL;
    if (e) g_object_set(s, "gtk-interface-color-scheme", e->value, NULL);
  } else if (strcmp(name, "font-name") == 0) g_object_set(s, "gtk-font-name", v, NULL);
  else if (strcmp(name, "icon-theme") == 0) g_object_set(s, "gtk-icon-theme-name", v, NULL);
  else if (strcmp(name, "enable-animations") == 0) g_object_set(s, "gtk-enable-animations", v[0] == '1', NULL);
  else if (strcmp(name, "text-scaling-factor") == 0) {
    double by = g_ascii_strtod(v, NULL);
    if (by >= 0.5 && by <= 3) g_object_set(s, "gtk-xft-dpi", (int)(by * 96 * 1024), NULL);
  }
}
/* What there is to read; FALSE when the helper has ended. *all once it has
   said how things are. */
static gboolean us_read(gboolean *all) {
  char b[1024];
  ssize_t n;
  do n = recv(us_from, b, sizeof b, MSG_DONTWAIT); while (n < 0 && errno == EINTR);
  if (n < 0) return errno == EAGAIN;
  if (n == 0) return FALSE;
  g_string_append_len(us_text, b, n);
  for (char *end; (end = strchr(us_text->str, '\n'));) {
    *end = 0;
    char *v = strchr(us_text->str, ' ');
    if (us_text->str[0] == '.') *all = TRUE;
    if (v) { *v = 0; us_set(us_text->str, v + 1); }
    g_string_erase(us_text, 0, end - us_text->str + 1);
  }
  return TRUE;
}
static gboolean us_more(int fd, GIOCondition c, gpointer d) {
  (void)fd; (void)c; (void)d;
  gboolean all;
  if (us_read(&all)) return G_SOURCE_CONTINUE;
  close(us_from);
  us_from = -1;
  return G_SOURCE_REMOVE;
}
/* The style as it is, before the first window shows, and then its changes. A
   desktop that takes its time is not waited for. */
static void ui_style_follow(void) {
  if (us_from < 0) return;
  us_text = g_string_new(NULL);
  gboolean all = FALSE;
  gint64 until = g_get_monotonic_time() + 1000000;
  while (!all) {
    gint64 left = until - g_get_monotonic_time();
    struct pollfd p = { us_from, POLLIN, 0 };
    if (left <= 0) break;
    int r = poll(&p, 1, (int)(left / 1000) + 1);
    if (r > 0 && !us_read(&all)) { close(us_from); us_from = -1; return; }
  }
  g_unix_fd_add(us_from, G_IO_IN | G_IO_HUP, us_more, NULL);
}
