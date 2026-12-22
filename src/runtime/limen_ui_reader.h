/* The std `ui` module on Linux: screen readers. Pasted into limen_ui_gtk.c
   (selfhost/sources.lmn).

   A screen reader and the programs it reads meet on a D-Bus of their own,
   the accessibility bus. Everyone on it can read every other program's
   windows and press keys in them, so a program inside the sandbox must not
   have a connection to it. Under `--grant ui=window` the program starts
   itself once more before it enters the sandbox, as a helper that holds the
   connection and passes on only what a program needs to be read: it may
   make itself known to the registry, hear which events are wanted, tell of
   its own events, and answer what it is asked. All else is refused (`may`
   and `hears` below are the whole of it). The helper goes when the program
   does.

   GDBus reads and writes the messages on both sides, so what is passed on is
   what was judged, and not the program's own bytes. */
#define UI_READER_NAME "limen-ui-reader"   /* the helper's argv[0] */
#define UI_READER_AT "limen:reader"        /* the bus address GTK is told */
#define UR_BUS "org.freedesktop.DBus"
#define UR_REGISTRY "org.a11y.atspi.Registry"

/* ---------- the helper ---------- */

/* Used from GDBus's worker thread alone once the messages flow. */
static GDBusConnection *ur_app, *ur_bus;
static char *ur_name;             /* the program's name on the bus, once it has one */
static guint32 ur_hello;          /* the serial of its Hello */
static GHashTable *ur_asked;      /* "name serial" of each call it has yet to answer */

static gboolean is(const char *a, const char *b) { return a && strcmp(a, b) == 0; }
static gboolean starts(const char *a, const char *b) { return a && strncmp(a, b, strlen(b)) == 0; }
static const char *ur_arg(GDBusMessage *m) {
  const char *s = g_dbus_message_get_arg0(m);
  return s ? s : "";
}

/* May the program send this? */
static gboolean may(GDBusMessage *m) {
  const char *to = g_dbus_message_get_destination(m), *face = g_dbus_message_get_interface(m), *what = g_dbus_message_get_member(m);
  switch (g_dbus_message_get_message_type(m)) {
    case G_DBUS_MESSAGE_TYPE_METHOD_CALL:
      if (is(to, UR_BUS) && is(face, UR_BUS)) {
        if (is(what, "Hello")) return !ur_hello;
        if (is(what, "GetNameOwner")) return is(ur_arg(m), UR_REGISTRY) || is(ur_arg(m), UR_BUS);
        if (is(what, "AddMatch") || is(what, "RemoveMatch"))
          return !strstr(ur_arg(m), "eavesdrop") && (strstr(ur_arg(m), "sender='" UR_REGISTRY "'") || strstr(ur_arg(m), "sender='" UR_BUS "'"));
        return FALSE;
      }
      if (!is(to, UR_REGISTRY)) return FALSE;
      if (is(face, "org.a11y.atspi.Socket") && is(what, "Embed")) {
        /* its own window, not another program's */
        GVariant *b = g_dbus_message_get_body(m);
        const char *name = NULL;
        if (b && g_variant_is_of_type(b, G_VARIANT_TYPE("((so))"))) g_variant_get(b, "((&s&o))", &name, NULL);
        return ur_name && is(name, ur_name);
      }
      return is(face, UR_REGISTRY) && is(what, "GetRegisteredEvents");
    case G_DBUS_MESSAGE_TYPE_SIGNAL:
      return !to && (starts(face, "org.a11y.atspi.Event.") || is(face, "org.a11y.atspi.Cache"));
    case G_DBUS_MESSAGE_TYPE_METHOD_RETURN:
    case G_DBUS_MESSAGE_TYPE_ERROR: {
      char *k = g_strdup_printf("%s %u", to ? to : "", g_dbus_message_get_reply_serial(m));
      gboolean asked = g_hash_table_remove(ur_asked, k);
      g_free(k);
      return asked;
    }
    default: return FALSE;
  }
}
/* Is this from the bus for the program? */
static gboolean hears(GDBusMessage *m) {
  const char *to = g_dbus_message_get_destination(m), *from = g_dbus_message_get_sender(m), *face = g_dbus_message_get_interface(m);
  switch (g_dbus_message_get_message_type(m)) {
    case G_DBUS_MESSAGE_TYPE_METHOD_RETURN:
      if (!ur_name && ur_hello && is(from, UR_BUS) && g_dbus_message_get_reply_serial(m) == ur_hello) ur_name = g_strdup(ur_arg(m));
      return ur_name && is(to, ur_name);
    case G_DBUS_MESSAGE_TYPE_ERROR: return ur_name && is(to, ur_name);
    case G_DBUS_MESSAGE_TYPE_METHOD_CALL:
      if (!ur_name || !is(to, ur_name) || !from) return FALSE;
      if (!starts(face, "org.a11y.atspi.") && !is(face, "org.freedesktop.DBus.Properties") && !is(face, "org.freedesktop.DBus.Introspectable")
          && !is(face, "org.freedesktop.DBus.Peer")) return FALSE;
      if (!(g_dbus_message_get_flags(m) & G_DBUS_MESSAGE_FLAGS_NO_REPLY_EXPECTED))
        g_hash_table_add(ur_asked, g_strdup_printf("%s %u", from, g_dbus_message_get_serial(m)));
      return TRUE;
    case G_DBUS_MESSAGE_TYPE_SIGNAL: return is(face, UR_BUS) || is(face, UR_REGISTRY);
    default: return FALSE;
  }
}

static void ur_refuse(GDBusConnection *c, GDBusMessage *m) {
  if (g_dbus_message_get_message_type(m) != G_DBUS_MESSAGE_TYPE_METHOD_CALL || (g_dbus_message_get_flags(m) & G_DBUS_MESSAGE_FLAGS_NO_REPLY_EXPECTED)) return;
  GDBusMessage *no = g_dbus_message_new_method_error_literal(m, "org.freedesktop.DBus.Error.AccessDenied", "the sandbox does not let it through");
  g_dbus_connection_send_message(c, no, G_DBUS_SEND_MESSAGE_FLAGS_NONE, NULL, NULL);
  g_object_unref(no);
}
/* Each message that arrives on either side ends here: it goes to the other
   side, its number with it, or nowhere. */
static GDBusMessage *ur_pass(GDBusConnection *c, GDBusMessage *m, gboolean incoming, gpointer data) {
  (void)data;
  if (!incoming) return m;
  gboolean out = c == ur_app;
  if (g_dbus_message_get_unix_fd_list(m) || !(out ? may(m) : hears(m))) ur_refuse(c, m);
  else {
    if (out && !ur_hello) ur_hello = g_dbus_message_get_serial(m);
    g_dbus_connection_send_message(out ? ur_bus : ur_app, m, G_DBUS_SEND_MESSAGE_FLAGS_PRESERVE_SERIAL, NULL, NULL);
  }
  g_object_unref(m);
  return NULL;
}
static void ur_closed(GDBusConnection *c, gboolean gone, GError *e, gpointer data) {
  (void)c; (void)gone; (void)e; (void)data;
  _exit(0);
}
static GDBusConnection *ur_open(GIOStream *io, const char *guid, GDBusConnectionFlags flags) {
  GDBusConnection *c = g_dbus_connection_new_sync(io, guid, flags | G_DBUS_CONNECTION_FLAGS_DELAY_MESSAGE_PROCESSING, NULL, NULL, NULL);
  if (!c) _exit(0);
  g_dbus_connection_set_exit_on_close(c, FALSE);
  g_signal_connect(c, "closed", G_CALLBACK(ur_closed), NULL);
  g_dbus_connection_add_filter(c, ur_pass, NULL, NULL);
  return c;
}
/* The accessibility bus's address, which the desktop's own bus knows. */
static char *ur_where(void) {
  const char *at = g_getenv("AT_SPI_BUS_ADDRESS");
  if (at && *at) return g_strdup(at);
  GDBusConnection *desk = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
  if (!desk) return NULL;
  g_dbus_connection_set_exit_on_close(desk, FALSE);
  GVariant *r = g_dbus_connection_call_sync(desk, "org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus", "GetAddress", NULL, G_VARIANT_TYPE("(s)"),
                                            G_DBUS_CALL_FLAGS_NONE, 5000, NULL, NULL);
  char *where = NULL;
  if (r) { g_variant_get(r, "(s)", &where); g_variant_unref(r); }
  g_object_unref(desk);
  return where;
}
static GIOStream *ur_stream(int fd) {
  GSocket *s = g_socket_new_from_fd(fd, NULL);
  if (!s) return NULL;
  GIOStream *io = G_IO_STREAM(g_socket_connection_factory_create_connection(s));
  g_object_unref(s);
  return io;
}
static void ui_reader_help(void) {
  signal(SIGPIPE, SIG_IGN);
  fcntl(3, F_SETFD, FD_CLOEXEC);
  char *where = ur_where();
  GIOStream *far = where ? g_dbus_address_get_stream_sync(where, NULL, NULL, NULL) : NULL;
  if (!far) _exit(0);
  ur_asked = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
  ur_bus = ur_open(far, NULL, G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT);
  /* the program waits for this before it opens a window */
  if (write(3, "y", 1) != 1) _exit(0);
  GIOStream *near = ur_stream(3);
  char *guid = g_dbus_generate_guid();
  if (!near) _exit(0);
  ur_app = ur_open(near, guid, G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_SERVER);
  g_dbus_connection_start_message_processing(ur_bus);
  g_dbus_connection_start_message_processing(ur_app);
  g_main_loop_run(g_main_loop_new(NULL, FALSE));
  _exit(0);
}

/* ---------- the program ---------- */

static int ur_to = -1;            /* the helper, until GTK has it */

/* Start the helper: before the sandbox, and before any thread. */
static void ui_reader_start(void) {
  const char *a = getenv("GTK_A11Y");
  if (a && *a && strcmp(a, "atspi") != 0) return;
  int s[2];
  if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, s) != 0) return;
  /* a descriptor put on itself would stay closed on exec */
  int theirs = fcntl(s[1], F_DUPFD_CLOEXEC, 10);
  close(s[1]);
  posix_spawn_file_actions_t f;
  posix_spawn_file_actions_init(&f);
  posix_spawn_file_actions_adddup2(&f, theirs, 3);
  char *argv[] = { UI_READER_NAME, NULL };
  pid_t pid;
  if (theirs >= 0 && posix_spawn(&pid, "/proc/self/exe", &f, NULL, argv, environ) == 0) ur_to = s[0]; else close(s[0]);
  posix_spawn_file_actions_destroy(&f);
  if (theirs >= 0) close(theirs);
}
/* Has the helper reached the bus? A desktop without one is no error. */
static gboolean ui_reader_there(void) {
  if (ur_to < 0) return FALSE;
  struct pollfd p = { ur_to, POLLIN, 0 };
  char c;
  int r;
  do r = poll(&p, 1, 2000); while (r < 0 && errno == EINTR);
  if (r == 1 && read(ur_to, &c, 1) == 1) return TRUE;
  close(ur_to);
  ur_to = -1;
  return FALSE;
}
/* GTK's way to a bus by its address, taken in the place of GLib's own, which
   opens a socket, and the sandbox refuses that. Any other address goes the
   usual way. */
GDBusConnection *g_dbus_connection_new_for_address_sync(const gchar *address, GDBusConnectionFlags flags, GDBusAuthObserver *observer, GCancellable *cancel, GError **error) {
  GIOStream *io = NULL;
  if (strcmp(address, UI_READER_AT) != 0) io = g_dbus_address_get_stream_sync(address, NULL, cancel, error);
  else if (ur_to < 0 || !(io = ur_stream(ur_to))) g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_NOT_CONNECTED, "no accessibility bus");
  else ur_to = -1;
  if (!io) return NULL;
  GDBusConnection *c = g_dbus_connection_new_sync(io, NULL, flags, observer, cancel, error);
  g_object_unref(io);
  return c;
}
