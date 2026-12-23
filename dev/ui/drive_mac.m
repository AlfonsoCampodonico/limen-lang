// limen_ui_mac.m with a hand that works its widgets: drive_gtk.c's steps.
#define UI_BOARD [NSPasteboard pasteboardWithName:@"limen-ui-drive"]   // the user's clipboard stays as it is
#import "../../src/runtime/limen_ui_mac.m"
#include <objc/runtime.h>
#include <fcntl.h>
#include <unistd.h>
static int shots[8], shot;   // opened before the sandbox
static LimenUi *nth(char k, int n) {
  for (NSNumber *i in [ui_all.allKeys sortedArrayUsingSelector:@selector(compare:)])
    if (ui_all[i].kind == k && n-- == 0) return ui_all[i];
  return nil;
}
// window n, in the order they opened
static NSWindow *window(int n) {
  NSArray<NSNumber *> *all = [ui_wins.allKeys sortedArrayUsingSelector:@selector(compare:)];
  return n < (int)all.count ? ui_wins[all[(NSUInteger)n]].window : ui_window;
}
static void picture(NSWindow *w) {
  NSView *v = w.contentView.superview ?: w.contentView;   // the title bar too
  NSBitmapImageRep *r = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
  [v cacheDisplayInRect:v.bounds toBitmapImageRep:r];
  NSData *d = [r representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  if (shot < 8 && write(shots[shot++], d.bytes, d.length) < 0) perror("picture");
}
static NSMenuItem *line(NSMenu *m, NSInteger tag) {
  for (NSMenuItem *it in m.itemArray) {
    if (it.representedObject && it.tag == tag) return it;
    NSMenuItem *in = it.submenu ? line(it.submenu, tag) : nil;
    if (in) return in;
  }
  return nil;
}
static void act(const char *c) {
  if (c[0] == 'm') {
    NSMenuItem *it = line(NSApp.mainMenu, atoi(c + 1));
    if (it) [it.menu performActionForItemAtIndex:[it.menu indexOfItem:it]];
    else fprintf(stderr, "ui drive: no menu line %s\n", c + 1);
    return;
  }
  if (c[0] == 'b') {
    for (NSToolbarItem *it in ui_window.toolbar.items)
      if (it.action == @selector(tool:) && it.tag == atoi(c + 1) && it.enabled) { [NSApp sendAction:it.action to:it.target from:it]; return; }
    fprintf(stderr, "ui drive: no button %s\n", c + 1);
    return;
  }
  if (c[0] == 's') {
    [ui_wins[@0].side selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)atoi(c + 1)] byExtendingSelection:NO];
    return;
  }
  if (strcmp(c, "e") == 0) c = "ef0";
  LimenUi *u = nil;
  NSString *text = @"";
  if (c[1] && c[0] != 'p' && c[0] != 'q') {
    text = c[3] ? @(c + 3 + (c[3] == ' ')) : @"";
    if (!(u = nth(c[1], c[2] - '0'))) { fprintf(stderr, "ui drive: no widget for %s\n", c); return; }
  }
  switch (c[0]) {
    case 'c':
      if (c[1] == 'd') {
        const char *y = strchr(c + 4, ' ');
        [(LimenSketch *)u.inner hit:NSMakePoint(atof(c + 4), y ? atof(y) : 0)];
        break;
      }   // fallthrough
    case 'k': [(NSButton *)u.inner performClick:nil]; break;
    case 'x': case 't':
      if (!((NSTextField *)u.inner).currentEditor) [u.inner.window makeFirstResponder:u.inner];
      [(NSTextView *)((NSTextField *)u.inner).currentEditor insertText:text replacementRange:NSMakeRange(NSNotFound, 0)];
      if (c[0] == 'x') act((char[]){ 'e', c[1], c[2], 0 });
      break;
    case 'o': [(NSPopUpButton *)u.inner selectItemAtIndex:text.intValue]; [u act:u.inner]; break;
    case 'w': [(NSTableView *)u.inner selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)text.intValue] byExtendingSelection:NO]; break;
    case 'e': {
      NSWindow *x = u.inner.window;
      NSEvent *e = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:x.windowNumber context:nil
                                  characters:@"\r" charactersIgnoringModifiers:@"\r" isARepeat:NO keyCode:36];
      if (![x performKeyEquivalent:e]) [x sendEvent:e];
      break;
    }
    case 'p': picture(window(c[1] ? c[1] - '0' : 0)); break;
    case 'q': [window(c[1] ? c[1] - '0' : 0) performClose:nil]; break;
  }
}
// one step after another, as in drive_gtk.c
static char *left;
static uint64_t acted;
static long before;
static BOOL waits;
static void tick(void) {
  if (!*left) return;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ tick(); });
  uint64_t since = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - acted;
  char *op;
  long ms = strtol(left, &op, 10);
  if (since < (uint64_t)(ms - before) * NSEC_PER_MSEC || (waits && ui_acked <= acted && since < 5 * NSEC_PER_SEC)) return;
  if (!ui_window || !ui_acked) return;
  // a line that cannot be used may be waiting for a dialog's end
  if (op[1] == 'm' && since < 20 * NSEC_PER_SEC && !line(NSApp.mainMenu, atoi(op + 2)).enabled) return;
  char *end = strchr(op, ';');
  left = end ? end + 1 : op + strlen(op);
  if (end) *end = 0;
  before = ms;
  waits = op[1] != 'p' && strcmp(op + 1, "q") != 0;
  acted = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  act(op + 1);
}
// ---------- in the helper that shows file dialogs ----------
static char *picks;
static NSURL *picked;   // what a panel says was picked: a program can select nothing in one, nor press its button
static NSURL *said_url(id self, SEL op) { return picked; }
// the panel is another process's: only cancel: ends it, so its end is made to say OK
static void answers(Class c) {
  Method m = class_getInstanceMethod(c, @selector(beginWithCompletionHandler:));
  void (*was)(id, SEL, id) = (void (*)(id, SEL, id))method_getImplementation(m);
  IMP now = imp_implementationWithBlock(^(id p, void (^then)(NSModalResponse)) {
    was(p, @selector(beginWithCompletionHandler:), ^(NSModalResponse r) { then(picked ? NSModalResponseOK : r); });
  });
  if (!class_addMethod(c, @selector(beginWithCompletionHandler:), now, method_getTypeEncoding(m))) method_setImplementation(m, now);
  m = class_getInstanceMethod(c, @selector(URL));
  if (!class_addMethod(c, @selector(URL), (IMP)said_url, method_getTypeEncoding(m))) method_setImplementation(m, (IMP)said_url);
}
static void pick(void) {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ pick(); });
  static uint64_t seen;
  uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  for (NSWindow *w in NSApp.windows) {
    if (![w isKindOfClass:NSSavePanel.class] || !w.visible) continue;
    NSSavePanel *p = (NSSavePanel *)w;
    if (!seen) seen = now;
    if (now - seen < NSEC_PER_SEC) return;
    char *end = strchr(picks, ';');
    if (end) *end = 0;
    NSString *path = @(picks);
    picks = end ? end + 1 : picks + strlen(picks);
    seen = 0;
    picked = path.length ? [NSURL fileURLWithPath:path] : nil;
    [p cancel:nil];
    return;
  }
}
__attribute__((constructor)) static void drive(int argc, char **argv) {
  if (argc > 0 && strcmp(argv[0], UI_FILES_NAME) == 0) {
    picks = strdup(getenv("UI_PICK") ?: "");
    answers(NSOpenPanel.class);   // before the class it is one of
    answers(NSSavePanel.class);
    dispatch_async(dispatch_get_main_queue(), ^{ pick(); });
    return;
  }
  char *s = getenv("UI_SCRIPT"), *shot_name = getenv("UI_SHOT"), f[4096];
  for (int i = 0; i < 8 && shot_name; i++) {
    snprintf(f, sizeof f, "%s-%d.png", shot_name, i);
    shots[i] = open(f, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0644);
  }
  left = strdup(s ? s : "");
  acted = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  dispatch_async(dispatch_get_main_queue(), ^{ tick(); });
}
