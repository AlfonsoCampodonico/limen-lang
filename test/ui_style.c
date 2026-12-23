/* A desktop's settings portal for test/ui_style.sh: windows are light and in
   a large font, and dark a second after someone asked. */
#include <gio/gio.h>
#include <stdio.h>
static GDBusConnection *bus;
static const char *const at = "/org/freedesktop/portal/desktop", *const face = "org.freedesktop.portal.Settings";
static const char *const xml =
  "<node><interface name='org.freedesktop.portal.Settings'>"
  "<method name='ReadAll'><arg type='as' direction='in'/><arg type='a{sa{sv}}' direction='out'/></method>"
  "<signal name='SettingChanged'><arg type='s'/><arg type='s'/><arg type='v'/></signal></interface></node>";
static void changed(const char *space, const char *name, GVariant *v) {
  g_dbus_connection_emit_signal(bus, NULL, at, face, "SettingChanged", g_variant_new("(ssv)", space, name, v), NULL);
}
static gboolean dark(gpointer d) {
  (void)d;
  changed("org.gnome.desktop.interface", "color-scheme", g_variant_new_string("prefer-light"));   /* not the one that counts */
  changed("org.gnome.desktop.interface", "font-name", g_variant_new_string("Sans 9\nicon-theme no"));   /* nor a line of its own */
  changed("org.freedesktop.appearance", "color-scheme", g_variant_new_uint32(1));
  return G_SOURCE_REMOVE;
}
static void called(GDBusConnection *c, const char *from, const char *path, const char *f, const char *what, GVariant *args, GDBusMethodInvocation *call, gpointer d) {
  (void)c; (void)from; (void)path; (void)f; (void)what; (void)args; (void)d;
  g_dbus_method_invocation_return_value(call, g_variant_new_parsed(
    "({'org.freedesktop.appearance': {'color-scheme': <uint32 2>, 'contrast': <uint32 0>},"
    "  'org.gnome.desktop.interface': {'font-name': <'Sans 14'>, 'color-scheme': <'prefer-dark'>, 'text-scaling-factor': <1.25>}},)"));
  g_timeout_add(1000, dark, NULL);
}
int main(void) {
  bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
  if (!bus) return 1;
  static const GDBusInterfaceVTable table = { .method_call = called };
  g_dbus_connection_register_object(bus, at, g_dbus_node_info_new_for_xml(xml, NULL)->interfaces[0], &table, NULL, NULL, NULL);
  GVariant *r = g_dbus_connection_call_sync(bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
                                            g_variant_new("(su)", "org.freedesktop.portal.Desktop", 4u), NULL, G_DBUS_CALL_FLAGS_NONE, 5000, NULL, NULL);
  if (!r) return 1;
  puts("there");
  fflush(stdout);
  g_main_loop_run(g_main_loop_new(NULL, FALSE));
}
