/* A screen reader for test/ui.sh, on Linux.
     ui_reader tree          print what the first program on the
                             accessibility bus shows, a line each: role, name
     ui_reader press NAME    press the button of that name, and print
                             "told" if the program tells of a change
     ui_reader refused PROG  be a program that would do more than be read:
                             through PROG's own helper (limen_ui_reader.h),
                             try, and print what was let through */
#include <gio/gio.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
extern char **environ;
static GDBusConnection *bus;
#define FACE "org.a11y.atspi.Accessible"

static GVariant *ask(const char *to, const char *path, const char *face, const char *what, GVariant *args) {
  GError *e = NULL;
  GVariant *r = g_dbus_connection_call_sync(bus, to, path, face, what, args, NULL, G_DBUS_CALL_FLAGS_NONE, 5000, NULL, &e);
  if (!r) { fprintf(stderr, "%s %s: %s\n", to, what, e->message); g_error_free(e); }
  return r;
}
static char *name_of(const char *to, const char *path) {
  GVariant *r = ask(to, path, "org.freedesktop.DBus.Properties", "Get", g_variant_new("(ss)", FACE, "Name")), *v = NULL;
  if (!r) return g_strdup("?");
  g_variant_get(r, "(v)", &v);
  return g_variant_dup_string(v, NULL);
}
static void told(GDBusConnection *c, const char *from, const char *path, const char *face, const char *what, GVariant *v, gpointer data) {
  (void)c; (void)from; (void)path; (void)face; (void)what; (void)v;
  *(int *)data = 1;
}
static int walk(const char *to, const char *path, int deep, const char *press) {
  GVariant *r = ask(to, path, FACE, "GetRoleName", NULL);
  const char *role = "?";
  if (r) g_variant_get(r, "(&s)", &role);
  char *name = name_of(to, path);
  int hit = 0;
  if (!press) printf("%*s%s: %s\n", deep * 2, "", role, name);
  else if (strcmp(name, press) == 0 && strstr(role, "button")) return ask(to, path, "org.a11y.atspi.Action", "DoAction", g_variant_new("(i)", 0)) != NULL;
  if (!(r = ask(to, path, FACE, "GetChildren", NULL))) return 0;
  GVariantIter *it;
  const char *n, *p;
  g_variant_get(r, "(a(so))", &it);
  while (!hit && g_variant_iter_next(it, "(&s&o)", &n, &p)) hit = walk(n, p, deep + 1, press);
  return hit;
}
static void let(const char *what, const char *to, const char *path, const char *face, const char *member, GVariant *args) {
  GError *e = NULL;
  if (g_dbus_connection_call_sync(bus, to, path, face, member, args, NULL, G_DBUS_CALL_FLAGS_NONE, 5000, NULL, &e)) printf("%s: let through\n", what);
  else printf("%s: %s\n", what, strstr(e->message, "the sandbox") ? "refused" : e->message);
}
int main(int argc, char **argv) {
  if (argc == 3 && strcmp(argv[1], "refused") == 0) {
    int s[2];
    char c;
    socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, s);
    int theirs = fcntl(s[1], F_DUPFD_CLOEXEC, 10);
    close(s[1]);
    posix_spawn_file_actions_t f;
    posix_spawn_file_actions_init(&f);
    posix_spawn_file_actions_adddup2(&f, theirs, 3);
    char *av[] = { "limen-ui-reader", NULL };
    pid_t pid;
    if (posix_spawn(&pid, argv[2], &f, NULL, av, environ) != 0) return 1;
    close(theirs);
    if (read(s[0], &c, 1) != 1) { fprintf(stderr, "the helper found no bus\n"); return 1; }
    GIOStream *io = G_IO_STREAM(g_socket_connection_factory_create_connection(g_socket_new_from_fd(s[0], NULL)));
    GError *e = NULL;
    bus = g_dbus_connection_new_sync(io, NULL, G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT | G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION, NULL, NULL, &e);
    if (!bus) { fprintf(stderr, "%s\n", e->message); return 1; }
    const char *d = "org.freedesktop.DBus", *dp = "/org/freedesktop/DBus", *a = "org.a11y.atspi.Registry", *root = "/org/a11y/atspi/accessible/root", *me = g_dbus_connection_get_unique_name(bus);
    let("the registry's events", a, "/org/a11y/atspi/registry", a, "GetRegisteredEvents", NULL);
    let("its own window", a, root, "org.a11y.atspi.Socket", "Embed", g_variant_new("((so))", me, root));
    let("another's window", a, root, "org.a11y.atspi.Socket", "Embed", g_variant_new("((so))", ":1.0", root));
    let("who is there", d, dp, d, "ListNames", NULL);
    let("the windows there are", a, root, FACE, "GetChildren", NULL);
    let("another program", ":1.0", root, FACE, "GetChildren", NULL);
    let("a key press", a, "/org/a11y/atspi/registry/deviceeventcontroller", "org.a11y.atspi.DeviceEventController", "GenerateKeyboardEvent", g_variant_new("(isu)", 36, "", 3u));
    let("the keys pressed", a, "/org/a11y/atspi/registry/deviceeventcontroller", "org.a11y.atspi.DeviceEventController", "GetKeystrokeListeners", NULL);
    let("others' events", d, dp, d, "AddMatch", g_variant_new("(s)", "type='signal',interface='org.a11y.atspi.Event.Object'"));
    let("others' messages", d, dp, d, "AddMatch", g_variant_new("(s)", "sender='org.a11y.atspi.Registry',eavesdrop='true'"));
    let("all messages", d, dp, "org.freedesktop.DBus.Monitoring", "BecomeMonitor", g_variant_new("(asu)", NULL, 0u));
    let("a name", d, dp, d, "RequestName", g_variant_new("(su)", "org.example.Reader", 0u));
    return 0;
  }
  GDBusConnection *desk = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
  GVariant *r = desk ? g_dbus_connection_call_sync(desk, "org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus", "GetAddress", NULL, NULL, 0, 5000, NULL, NULL) : NULL;
  if (!r) { fprintf(stderr, "no accessibility bus\n"); return 1; }
  const char *at, *n = NULL, *p = NULL;
  g_variant_get(r, "(&s)", &at);
  bus = g_dbus_connection_new_for_address_sync(at, G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT | G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION, NULL, NULL, NULL);
  if (!bus) return 1;
  for (int i = 0; i < 100 && !n; i++) {
    GVariantIter *it;
    if (!(r = ask("org.a11y.atspi.Registry", "/org/a11y/atspi/accessible/root", FACE, "GetChildren", NULL))) return 1;
    g_variant_get(r, "(a(so))", &it);
    /* the desktop's settings service, where there is one, is on the bus too */
    while (g_variant_iter_next(it, "(&s&o)", &n, &p) && strncmp(name_of(n, p), "xdg-desktop-portal", 18) == 0) n = NULL;
    if (!n) g_usleep(100000);
  }
  if (!n) { fprintf(stderr, "no program to read\n"); return 1; }
  if (argc != 3) { walk(n, p, 0, NULL); return 0; }
  int heard = 0;
  g_dbus_connection_signal_subscribe(bus, n, "org.a11y.atspi.Event.Object", NULL, NULL, NULL, G_DBUS_SIGNAL_FLAGS_NONE, told, &heard, NULL);
  ask("org.a11y.atspi.Registry", "/org/a11y/atspi/registry", "org.a11y.atspi.Registry", "RegisterEvent", g_variant_new("(sass)", "object:", NULL, ""));
  g_usleep(300000);
  if (!walk(n, p, 0, argv[2])) return 1;
  for (int i = 0; i < 50 && !heard; i++) { g_main_context_iteration(NULL, FALSE); g_usleep(50000); }
  if (heard) puts("told");
  return !heard;
}
