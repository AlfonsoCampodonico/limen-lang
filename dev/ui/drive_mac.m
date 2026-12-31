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
  // the colours as the program says them, not as this screen has them
  r = [r bitmapImageRepByConvertingToColorSpace:NSColorSpace.sRGBColorSpace renderingIntent:NSColorRenderingIntentDefault] ?: r;
  NSData *d = [r representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  if (shot < 8 && write(shots[shot++], d.bytes, d.length) < 0) perror("picture");
}
static NSMenuItem *line(NSMenu *m, NSInteger tag) {
  if ([m isKindOfClass:LimenLater.class]) [(LimenLater *)m menuNeedsUpdate:m];   // as when it opens
  for (NSMenuItem *it in m.itemArray) {
    if (it.representedObject && it.tag == tag) return it;
    NSMenuItem *in = it.submenu ? line(it.submenu, tag) : nil;
    if (in) return in;
  }
  return nil;
}
// The line that a step names, by its number or its words.
static NSMenuItem *titled(NSMenu *m, NSString *s) {
  if ([m isKindOfClass:LimenLater.class]) [(LimenLater *)m menuNeedsUpdate:m];   // as when it opens
  for (NSMenuItem *it in m.itemArray) {
    if (it.representedObject && [it.title isEqual:s]) return it;
    NSMenuItem *in = it.submenu ? titled(it.submenu, s) : nil;
    if (in) return in;
  }
  return nil;
}
static NSMenuItem *said(const char *c) {
  if (*c >= '0' && *c <= '9') return line(NSApp.mainMenu, atoi(c));
  size_t n = strcspn(c, ";");
  return titled(NSApp.mainMenu, [[NSString alloc] initWithBytes:c length:n encoding:NSUTF8StringEncoding]);
}
// Choose the line of a toolbar's menu that is line n of the toolbar.
static BOOL tagged(NSMenu *m, NSInteger n) {
  if ([m isKindOfClass:LimenLater.class]) [(LimenLater *)m menuNeedsUpdate:m];   // as when it opens
  for (NSMenuItem *it in m.itemArray)
    if (it.submenu) { if (tagged(it.submenu, n)) return YES; }
    else if (it.action && it.enabled && it.tag == n) { [m performActionForItemAtIndex:[m indexOfItem:it]]; return YES; }
  return NO;
}
// A key pressed in the window: a canvas's step "n", as "S-Left" or "a", with
// S- for shift, A- for option and C- for command before it.
static void key(NSWindow *x, const char *name) {
  static const struct { const char *name; unichar c; } keys[] = {
    { "Left", NSLeftArrowFunctionKey }, { "Right", NSRightArrowFunctionKey }, { "Up", NSUpArrowFunctionKey }, { "Down", NSDownArrowFunctionKey },
    { "Home", NSHomeFunctionKey }, { "End", NSEndFunctionKey }, { "PageUp", NSPageUpFunctionKey }, { "PageDown", NSPageDownFunctionKey },
    { "Delete", NSDeleteFunctionKey }, { "Backspace", NSDeleteCharacter }, { "Enter", NSCarriageReturnCharacter }, { "Tab", NSTabCharacter },
    { "Escape", 0x1b }, { "F2", NSF2FunctionKey } };
  NSEventModifierFlags with = 0;
  for (; name[0] && name[1] == '-'; name += 2) with |= name[0] == 'S' ? NSEventModifierFlagShift : name[0] == 'A' ? NSEventModifierFlagOption : NSEventModifierFlagCommand;
  NSString *s = @(name);
  for (size_t i = 0; i < sizeof keys / sizeof *keys; i++) if (strcmp(keys[i].name, name) == 0) s = [NSString stringWithCharacters:&keys[i].c length:1];
  NSEvent *e = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:with timestamp:0 windowNumber:x.windowNumber context:nil
                              characters:s charactersIgnoringModifiers:s isARepeat:NO keyCode:0];
  // the application gives a key only to a window that has the keys
  if (!getenv("UI_BEHIND")) [NSApp sendEvent:e];
  else if (!(with & NSEventModifierFlagCommand) || ![x performKeyEquivalent:e]) [x sendEvent:e];
}
// To the view itself: a window behind others takes the first press for
// coming to the front.
static void mouse(NSView *v, NSEventType type, double x, double y) {
  NSEvent *e = [NSEvent mouseEventWithType:type location:[v convertPoint:NSMakePoint(x, y) toView:nil] modifierFlags:0 timestamp:0 windowNumber:v.window.windowNumber
                                   context:nil eventNumber:0 clickCount:1 pressure:1];
  switch (type) {
    case NSEventTypeLeftMouseDown: [v mouseDown:e]; break;
    case NSEventTypeLeftMouseDragged: [v mouseDragged:e]; break;
    case NSEventTypeLeftMouseUp: [v mouseUp:e]; break;
    default: [v rightMouseDown:e];
  }
}
static void on_canvas(LimenCanvas *v, char step, const char *text) {
  double at[4] = { 0 };
  sscanf(text, "%lf %lf %lf %lf", &at[0], &at[1], &at[2], &at[3]);
  switch (step) {
    case 'c': mouse(v, NSEventTypeLeftMouseDown, at[0], at[1]); mouse(v, NSEventTypeLeftMouseUp, at[0], at[1]); break;
    case 'g':
      mouse(v, NSEventTypeLeftMouseDown, at[0], at[1]);
      mouse(v, NSEventTypeLeftMouseDragged, at[2], at[3]);
      mouse(v, NSEventTypeLeftMouseUp, at[2], at[3]);
      break;
    case 'r': mouse(v, NSEventTypeRightMouseDown, at[0], at[1]); break;
    case 'u': ui_board_wheel(&v->board, at[0], at[1]); break;
    case 'h':
      if (!*text) { ui_board_unhover(&v->board); break; }
      [v mouseMoved:[NSEvent mouseEventWithType:NSEventTypeMouseMoved location:[v convertPoint:NSMakePoint(at[0], at[1]) toView:nil] modifierFlags:0 timestamp:0
                                   windowNumber:v.window.windowNumber context:nil eventNumber:0 clickCount:0 pressure:0]];
      break;
    case 'n': key(v.window, text); break;
    case 'p': {   // as a screen reader: "pvN" asks what is there, "pvN I" presses it I, "pvN I at" goes to it
      NSMutableArray<LimenSpoken *> *all = [NSMutableArray array];
      for (id c in v.accessibilityChildren) if ([c isKindOfClass:LimenSpoken.class]) [all addObject:c];
      NSUInteger i = (NSUInteger)atoi(text);
      if (!*text) {
        for (LimenSpoken *s in all) {
          NSRect r = [v convertRect:[v.window convertRectFromScreen:s.accessibilityFrame] fromView:nil];
          printf("%s %s=%s %g %g %g %g\n", s.accessibilityRole.UTF8String, s.accessibilityLabel.UTF8String ?: "", [[s.accessibilityValue description] UTF8String] ?: "", NSMinX(r), NSMinY(r), NSWidth(r), NSHeight(r));
        }
        fflush(stdout);
      } else if (i >= all.count) fprintf(stderr, "ui drive: nothing is read out as %s\n", text);
      else if (strstr(text, "at")) all[i].accessibilityFocused = YES;
      else if (![all[i] accessibilityPerformPress]) fprintf(stderr, "ui drive: %s cannot be pressed\n", text);
      break;
    }
    case 't': [(NSTextView *)v.edit.currentEditor insertText:@(text) replacementRange:NSMakeRange(NSNotFound, 0)]; break;
    case 'i': {
      NSMenu *m = ui_popped;
      NSMenuItem *it = m ? line(m, atoi(text)) : nil;
      if (!it) { fprintf(stderr, "ui drive: no line %s\n", text); break; }
      [m cancelTracking];
      [it.menu performActionForItemAtIndex:[it.menu indexOfItem:it]];
      break;
    }
  }
}
// What is dragged over an editor, as far as it asks.
@interface LimenDropped : NSObject
@property NSPoint draggingLocation;
@end
@implementation LimenDropped
- (NSPasteboard *)draggingPasteboard { return UI_BOARD; }
@end
// The menu that the other button brings up on a widget, or on a line of a list.
static __weak NSMenu *aside;
static NSInteger clicked;
static void stead(Class k, SEL s, id block);
static void act(const char *c) {
  if (c[0] == 'F') {
    LimenWin *w = ui_win_of(ui_window);
    if (!w.seeker) { fprintf(stderr, "ui drive: no field in the toolbar\n"); return; }
    w.seeker.stringValue = @(c + 1 + (c[1] == ' '));
    [w seek:w.seeker];
    return;
  }
  if (c[0] == 'i' && c[1] == ' ') {
    NSMenuItem *it = aside ? line(aside, atoi(c + 2)) : nil;
    if (it) [it.menu performActionForItemAtIndex:[it.menu indexOfItem:it]];
    else fprintf(stderr, "ui drive: no line %s\n", c + 2);
    return;
  }
  if (c[0] == 'm') {
    NSMenuItem *it = said(c + 1);
    if (it) [it.menu performActionForItemAtIndex:[it.menu indexOfItem:it]];
    else fprintf(stderr, "ui drive: no menu line %s\n", c + 1);
    return;
  }
  if (c[0] == 'j') {
    for (NSView *k in nth('e', 0).inner.subviews)
      if ([k isKindOfClass:LimenBar.class] && !k.hidden)
        for (NSButton *b in ((LimenBar *)k).row.arrangedSubviews) if ([b isKindOfClass:NSButton.class] && b.tag == atoi(c + 1)) { [b performClick:nil]; return; }
    fprintf(stderr, "ui drive: no button %s beside a selection\n", c + 1);
    return;
  }
  if (c[0] == 'f') {
    LimenWin *w = ui_win_of(ui_window);
    NSString *key = @{ @"Enter": @"insertNewline:", @"Down": @"moveDown:", @"Up": @"moveUp:", @"Escape": @"cancelOperation:" }[@(c + 2)];
    if (key) [w sought:NSSelectorFromString(key)];
    else { w.search.stringValue = @(c + 2); ui_event(-8, w.ident, 0, c + 2); }
    return;
  }
  if (c[0] == 'a') {
    if (!ui_offer_key((NSTextView *)nth('e', 0).inner, @(c + 2))) fprintf(stderr, "ui drive: nothing is offered\n");
    return;
  }
  if (c[0] == 'W') {   // the window as wide as that, "W 900 600" as tall too, and what its toolbar then has no room for
    NSRect r = ui_window.frame;
    double wide = 0, tall = 0;
    sscanf(c + 1, "%lf %lf", &wide, &tall);
    r.size.width = wide;
    if (tall) r.size.height = tall;
    [ui_window setFrame:r display:YES];
    [ui_window layoutIfNeeded];
    for (NSToolbarItem *it in ui_window.toolbar.items) if (![ui_window.toolbar.visibleItems containsObject:it]) fprintf(stderr, "no room: %s\n", it.label.UTF8String);
    return;
  }
  if (c[0] == 'b' && c[1] && (c[1] < '0' || c[1] > '9')) {   // by its words
    NSArray<NSString *> *f = ui_win_of(ui_window).tools;
    for (NSUInteger i = 0; i * 4 < f.count; i++)
      if ([f[i * 4 + 2] isEqual:@(c + 1)] || (([f[i * 4] isEqual:@"i"] || [f[i * 4] isEqual:@"k"]) && [f[i * 4 + 1] isEqual:@(c + 1)])) { char n[24]; snprintf(n, sizeof n, "b%lu", (unsigned long)i); act(n); return; }
    fprintf(stderr, "ui drive: no button %s\n", c + 1);
    return;
  }
  if (c[0] == 'b') {
    for (NSToolbarItem *it in ui_window.toolbar.items)
      if ([it isKindOfClass:NSToolbarItemGroup.class]) {
        NSToolbarItemGroup *g = (NSToolbarItemGroup *)it;
        NSInteger k = atoi(c + 1) - ui_win_of(ui_window).heads[(NSUInteger)g.itemIdentifier.integerValue].integerValue;
        if (k < 0 || k >= (NSInteger)g.subitems.count) continue;
        g.selectedIndex = k;
        [NSApp sendAction:g.action to:g.target from:g];
        return;
      } else if (it.action == @selector(tool:) && ui_win_of(ui_window).heads[(NSUInteger)it.tag].integerValue == atoi(c + 1) && it.enabled) { [NSApp sendAction:it.action to:it.target from:it]; return; }
    for (NSToolbarItem *it in ui_window.toolbar.items) {   // one with its words, and a line of a menu there
      NSButton *b = [it.view isKindOfClass:NSButton.class] && it.view.tag >= 0 ? (NSButton *)it.view : nil;
      if (b && ui_win_of(ui_window).heads[(NSUInteger)b.tag].integerValue == atoi(c + 1) && b.enabled && ![b isKindOfClass:NSPopUpButton.class]) { [b performClick:nil]; return; }
      NSMenu *m = [b isKindOfClass:NSPopUpButton.class] ? b.menu : [it isKindOfClass:NSMenuToolbarItem.class] ? ((NSMenuToolbarItem *)it).menu : [it.view isKindOfClass:LimenTrail.class] ? ((LimenTrail *)it.view).last.menu : nil;
      if (m && tagged(m, atoi(c + 1))) return;
    }
    fprintf(stderr, "ui drive: no button %s\n", c + 1);
    return;
  }
  if (c[0] == 'y') {   // the place being named: its name and Enter, or "y" alone to give up
    LimenWin *w = ui_wins[@0];
    NSTextView *t = (NSTextView *)w.namer.currentEditor;
    if (!t) { fprintf(stderr, "ui drive: nothing is being named\n"); return; }
    if (c[1]) {
      [t insertText:@(c + 1 + (c[1] == ' ')) replacementRange:NSMakeRange(0, t.string.length)];
      [t insertNewline:nil];
    } else [t doCommandBySelector:@selector(cancelOperation:)];
    return;
  }
  if (c[0] == 'l' && !c[1]) {   // where each widget stands, from the top left of the window
    for (NSNumber *i in [ui_all.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
      LimenUi *k = ui_all[i];
      NSRect r = [k.outer convertRect:k.outer.bounds toView:nil];
      printf("%d %c %g %g %g %g\n", i.intValue, k.kind, NSMinX(r), NSHeight(ui_window.frame) - NSMaxY(r), NSWidth(r), NSHeight(r));
    }
    return;
  }
  if (c[0] == 'l' && c[1] == '+') {   // "l+N K": button K of those at the end of the sidebar's place N, the first without K
    int row = 0, k = 0;
    sscanf(c + 2, "%d %d", &row, &k);
    LimenLine *v = [ui_win_of(ui_window).side viewAtColumn:0 row:row makeIfNecessary:YES];
    [v hover:YES];
    if (k < (int)v.plus.arrangedSubviews.count) [(NSButton *)v.plus.arrangedSubviews[(NSUInteger)k] performClick:nil];
    else fprintf(stderr, "ui drive: no button %d at place %d\n", k, row);
    return;
  }
  // what is written over the sidebar: "T TEXT" types there, "K KEY" presses a key, and "D WORDS" a button under it
  if (c[0] == 'T' || c[0] == 'K' || c[0] == 'D') {
    LimenWin *w = ui_win_of(ui_window);
    if (w.words.hidden || !w.words) { fprintf(stderr, "ui drive: nothing is written over the sidebar\n"); return; }
    if (c[0] == 'D') {
      for (NSButton *b in w.deeds.arrangedSubviews) if ([b.accessibilityLabel isEqual:@(c + 2)]) { [b performClick:nil]; return; }
      fprintf(stderr, "ui drive: no button %s\n", c + 2);
      return;
    }
    if (!w.words.currentEditor) [ui_window makeFirstResponder:w.words];
    if (c[0] == 'K') key(ui_window, c + 2);
    else [(NSTextView *)w.words.currentEditor insertText:@(c + 2) replacementRange:NSMakeRange(NSNotFound, 0)];
    return;
  }
  if (c[0] == 'l') {   // the sidebar's place N: "lN" its menu, "loN" the pointer over it, "liN" or "li WORDS" a line of the menu that is up
    LimenWin *w = ui_win_of(ui_window);
    if (c[1] == 'i') { NSMenuItem *it = !ui_popped ? nil : c[2] == ' ' ? titled(ui_popped, @(c + 3)) : line(ui_popped, atoi(c + 2)); if (!it) { fprintf(stderr, "ui drive: no line %s\n", c + 2); return; } [ui_popped cancelTracking]; [it.menu performActionForItemAtIndex:[it.menu indexOfItem:it]]; return; }
    LimenLine *v = [w.side viewAtColumn:0 row:atoi(c + (c[1] == 'o' ? 2 : 1)) makeIfNecessary:YES];
    [v hover:YES];
    if (c[1] != 'o') [w asks:atoi(c + 1) at:NSMakePoint(NSMaxX(v.frame), NSMaxY([w.side rectOfRow:atoi(c + 1)]))];
    return;
  }
  if (c[0] == 's' && ui_signs(ui_win_of(ui_window).places[(NSUInteger)atoi(c + 1) * 3 + 1]) & UI_FOLDS) { [ui_win_of(ui_window) press:atoi(c + 1)]; return; }
  if (c[0] == 's') {
    [ui_wins[@0].side selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)atoi(c + 1)] byExtendingSelection:NO];
    return;
  }
  if (strcmp(c, "e") == 0) c = "ef0";
  LimenUi *u = nil;
  NSString *text = @"";
  if (c[1] && (c[0] != 'p' || c[1] == 'v') && c[0] != 'q') {   // "p" and "pN" are pictures
    text = c[3] ? @(c + 3 + (c[3] == ' ')) : @"";
    if (!(u = nth(c[1], c[2] - '0'))) { fprintf(stderr, "ui drive: no widget for %s\n", c); return; }
    if (c[1] == 'v') { on_canvas((LimenCanvas *)u.inner, c[0], text.UTF8String); return; }
  }
  switch (c[0]) {
    case 'r': {
      stead(NSTableView.class, @selector(clickedRow), ^NSInteger(NSTableView *t) { return clicked; });
      clicked = text.length ? text.integerValue : -1;
      NSView *v = u.inner;
      while (v && !v.menu) v = v.superview;
      aside = v.menu;
      [aside.delegate menuNeedsUpdate:aside];
      if (!aside.numberOfItems) fprintf(stderr, "ui drive: no menu there\n");
      break;
    }
    case 'S': {
      static void (^does)(NSTableViewRowAction *, NSInteger);
      static NSMutableArray *all;
      all = [NSMutableArray array];
      Class meta = object_getClass(NSTableViewRowAction.class);
      SEL made = @selector(rowActionWithStyle:title:handler:);
      static id (*as)(id, SEL, NSInteger, NSString *, id);
      if (!as) {
        as = (id (*)(id, SEL, NSInteger, NSString *, id))method_getImplementation(class_getInstanceMethod(meta, made));
        stead(meta, made, ^id(id k, NSInteger style, NSString *title, id then) { [all addObject:[then copy]]; return as(k, made, style, title, then); });
      }
      int row = 0, k = 0;
      char edge = 0;
      sscanf(text.UTF8String, "%d %d%c", &row, &k, &edge);
      NSArray<NSTableViewRowAction *> *has = [u tableView:(NSTableView *)u.inner rowActionsForRow:row edge:edge == '-' ? NSTableRowActionEdgeLeading : NSTableRowActionEdgeTrailing];
      if ((NSUInteger)k >= has.count || (NSUInteger)k >= all.count) { fprintf(stderr, "ui drive: no button %d beside row %d\n", k, row); break; }
      does = all[(NSUInteger)k];
      does(has[(NSUInteger)k], row);
      break;
    }
    case 'c':
      if (c[1] == 'd') {
        const char *y = strchr(c + 4, ' ');
        [(LimenSketch *)u.inner hit:NSMakePoint(atof(c + 4), y ? atof(y) : 0)];
        break;
      }   // fallthrough
    case 'k': [(NSButton *)u.inner performClick:nil]; break;
    case 'x': case 't':
      if (c[1] == 'e') {
        [u.inner.window makeFirstResponder:u.inner];
        [(NSTextView *)u.inner insertText:text replacementRange:NSMakeRange(NSNotFound, 0)];
        break;
      }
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
    case 'h': {
      int a = 0, b = 0;
      sscanf(text.UTF8String, "%d %d", &a, &b);
      ((NSTextView *)u.inner).selectedRange = NSMakeRange((NSUInteger)a, (NSUInteger)(b - a));
      break;
    }
    case 'z': [(LimenEditor *)u.inner undo:nil]; break;
    case 'g': {   // the pointer at a part, by how far down in the editor, and what is taken there drawn to another place
      double y = 0, to = -1;
      sscanf(text.UTF8String, "%lf %lf", &y, &to);
      LimenEditor *t = (LimenEditor *)u.inner;
      NSEvent *(^at)(NSEventType, double, double) = ^(NSEventType k, double x, double y) {
        return [NSEvent mouseEventWithType:k location:[t convertPoint:NSMakePoint(x, y) toView:nil] modifierFlags:0 timestamp:0
                              windowNumber:t.window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1];
      };
      ui_grip(t, at(NSEventTypeMouseMoved, ui_text_left(t) + 20, y));
      LimenGrip *g = ui_grip_in(t);
      if (!g || g.hidden) { fprintf(stderr, "ui drive: no grip at %g\n", y); break; }
      if (to < 0) break;
      [g mouseDown:at(NSEventTypeLeftMouseDown, NSMinX(g.frame) + 8, y)];
      [g mouseDragged:at(NSEventTypeLeftMouseDragged, NSMinX(g.frame) + 8, to)];
      // seen for a while before it is let go
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 700 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [g mouseUp:at(NSEventTypeLeftMouseUp, NSMinX(g.frame) + 8, to)]; });
      break;
    }
    // paste: the file at that path, or "picture", one of 40 by 30, or else what
    // another program has put there; "d" drops it at the top left
    case 'v': case 'd': {
      NSPasteboard *b = UI_BOARD;
      if (text.length) [b clearContents];
      if ([text isEqual:@"picture"]) {
        NSImage *of = [NSImage imageWithSize:NSMakeSize(40, 30) flipped:NO drawingHandler:^BOOL(NSRect r) { [NSColor.systemOrangeColor set]; NSRectFill(r); return YES; }];
        [b setData:of.TIFFRepresentation forType:NSPasteboardTypeTIFF];
      } else if (text.length) [b writeObjects:@[[NSURL fileURLWithPath:text]]];
      if (c[0] == 'v') { [(NSTextView *)u.inner paste:nil]; break; }
      LimenDropped *d = [LimenDropped new];
      d.draggingLocation = [u.inner convertPoint:NSMakePoint(1, 1) toView:nil];
      [u.inner performDragOperation:(id)d];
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
  if (op[1] == 'm' && since < 20 * NSEC_PER_SEC && !said(op + 2).enabled) return;
  char *end = strchr(op, ';');
  left = end ? end + 1 : op + strlen(op);
  if (end) *end = 0;
  before = ms;
  // a grip says nothing to the program until it is let go
  waits = op[1] != 'p' && strcmp(op + 1, "q") != 0 && strncmp(op + 1, "ge", 2) != 0 && strncmp(op + 1, "lo", 2) != 0 && op[1] != 'W' && op[1] != 'D' && op[1] != 'K';
  acted = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  act(op + 1);
  // AppKit ends a step to undo when it has handled an event, and a timer is
  // none: without this one undo takes back all that was typed
  [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0
                                  windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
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
// With UI_BEHIND the windows open behind the others and never take the keys, for
// a Mac that someone is working on: macOS brings a program that is an
// application to the front by itself, so it is none; the program is told that it has them.
static void stead(Class k, SEL s, id block) {
  Method m = class_getInstanceMethod(k, s);
  if (!class_addMethod(k, s, imp_implementationWithBlock(block), method_getTypeEncoding(m))) method_setImplementation(m, imp_implementationWithBlock(block));
}
static void behind(void) {
  Method m = class_getInstanceMethod(NSApplication.class, @selector(setActivationPolicy:));
  BOOL (*as)(id, SEL, NSInteger) = (BOOL (*)(id, SEL, NSInteger))method_getImplementation(m);
  stead(NSApplication.class, @selector(setActivationPolicy:), ^BOOL(NSApplication *a, NSInteger p) { return as(a, @selector(setActivationPolicy:), NSApplicationActivationPolicyProhibited); });
  stead(NSApplication.class, @selector(activateIgnoringOtherApps:), ^(NSApplication *a, BOOL over) {});
  stead(NSApplication.class, @selector(activate), ^(NSApplication *a) {});
  stead(NSApplication.class, @selector(keyWindow), ^NSWindow *(NSApplication *a) { return ui_window; });
  stead(NSWindow.class, @selector(canBecomeKeyWindow), ^BOOL(NSWindow *w) { return NO; });
  stead(NSWindow.class, @selector(canBecomeMainWindow), ^BOOL(NSWindow *w) { return NO; });
  stead(NSWindow.class, @selector(makeKeyAndOrderFront:), ^(NSWindow *w, id from) { [w orderBack:from]; });
  // and drawn as it is in front, where macOS does not dim the text
  stead(NSWindow.class, @selector(isKeyWindow), ^BOOL(NSWindow *w) { return w == ui_window; });
  stead(NSWindow.class, @selector(isMainWindow), ^BOOL(NSWindow *w) { return w == ui_window; });
  stead(NSApplication.class, @selector(isActive), ^BOOL(NSApplication *a) { return YES; });
  // (AppKit's own names for it, where this macOS has them)
  for (NSString *n in @[@"hasKeyAppearance", @"hasMainAppearance", @"_hasActiveAppearance", @"_hasActiveAppearanceIgnoringKeyFocus", @"_hasActiveControls", @"_hasKeyAppearance", @"_hasMainAppearance"])
    if (class_getInstanceMethod(NSWindow.class, NSSelectorFromString(n))) stead(NSWindow.class, NSSelectorFromString(n), ^BOOL(NSWindow *w) { return w == ui_window; });
  stead(NSVisualEffectView.class, @selector(state), ^NSVisualEffectState(NSVisualEffectView *v) { return NSVisualEffectStateActive; });
  // a menu would come up over the others' windows: it is only held, for the steps
  // that choose from it, and with UI_TITLES its lines are said
  stead(NSMenu.class, @selector(popUpMenuPositioningItem:atLocation:inView:), ^BOOL(NSMenu *m, NSMenuItem *it, NSPoint at, NSView *v) {
    static NSMenu *held;
    held = m;
    if (getenv("UI_TITLES")) for (NSMenuItem *l in m.itemArray) fprintf(stderr, "menu: %s%s%s\n", l.separatorItem ? "---" : l.title.UTF8String, l.state == NSControlStateValueOn ? " [ticked]" : "", l.separatorItem || l.enabled ? "" : " [off]");
    return NO;
  });
}
// What the helper asks about files that were given: the next of UI_PICK says yes
// with anything, and no with "".
static void allows(void) {
  stead(NSAlert.class, @selector(runModal), ^NSModalResponse(NSAlert *q) {
    if (getenv("UI_TITLES")) fprintf(stderr, "ask: %s: %s\n", q.messageText.UTF8String, q.informativeText.UTF8String);
    char *end = strchr(picks, ';');
    if (end) *end = 0;
    BOOL yes = *picks != 0;
    picks = end ? end + 1 : picks + strlen(picks);
    return yes ? NSAlertFirstButtonReturn : NSAlertSecondButtonReturn;
  });
}
// What is printed goes to the next of UI_PICK, as a PDF, or nowhere with "".
static void prints(void) {
  // the class that AppKit makes one of has its own runOperation
  Class made = NSClassFromString(@"NSConcretePrintOperation") ?: NSPrintOperation.class;
  static BOOL (*was)(id, SEL);
  was = (BOOL (*)(id, SEL))class_getMethodImplementation(made, @selector(runOperation));
  stead(made, @selector(runOperation), ^BOOL(NSPrintOperation *o) {
    char *end = strchr(picks, ';');
    if (end) *end = 0;
    NSString *to = @(picks);
    picks = end ? end + 1 : picks + strlen(picks);
    if (!to.length) return NO;
    o.showsPrintPanel = o.showsProgressPanel = NO;
    o.printInfo.jobDisposition = NSPrintSaveJob;
    o.printInfo.dictionary[NSPrintJobSavingURL] = [NSURL fileURLWithPath:to];
    return was(o, @selector(runOperation));
  });
}
// The helper's dialogs too: none is shown, and each is answered as if it had been.
static void unseen(void) {
  stead(NSApplication.class, @selector(setActivationPolicy:), ^BOOL(NSApplication *a, NSInteger p) { return YES; });
  stead(NSApplication.class, @selector(activateIgnoringOtherApps:), ^(NSApplication *a, BOOL over) {});
  for (Class c in @[NSOpenPanel.class, NSSavePanel.class]) {   // before the class it is one of
    stead(c, @selector(beginWithCompletionHandler:), ^(id p, void (^then)(NSModalResponse)) {
      char *end = strchr(picks, ';');
      if (end) *end = 0;
      picked = *picks ? [NSURL fileURLWithPath:@(picks)] : nil;
      picks = end ? end + 1 : picks + strlen(picks);
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ then(picked ? NSModalResponseOK : NSModalResponseCancel); });
    });
    stead(c, @selector(URL), ^NSURL *(id p) { return picked; });
  }
}
__attribute__((constructor)) static void drive(int argc, char **argv) {
  if (argc > 0 && (strcmp(argv[0], UI_FILES_NAME) == 0 || strcmp(argv[0], UI_RECENT_NAME) == 0)) {
    picks = strdup(getenv("UI_PICK") ?: "");
    allows();
    prints();
    if (getenv("UI_BEHIND")) { unseen(); return; }
    answers(NSOpenPanel.class);   // before the class it is one of
    answers(NSSavePanel.class);
    dispatch_async(dispatch_get_main_queue(), ^{ pick(); });
    return;
  }
  if (getenv("UI_BEHIND")) behind();
  char *s = getenv("UI_SCRIPT"), *shot_name = getenv("UI_SHOT"), f[4096];
  for (int i = 0; i < 8 && shot_name; i++) {
    snprintf(f, sizeof f, "%s-%d.png", shot_name, i);
    shots[i] = open(f, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0644);
  }
  left = strdup(s ? s : "");
  acted = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  dispatch_async(dispatch_get_main_queue(), ^{
    char *as = getenv("UI_LOOK");   // "dark" or "light", whatever this Mac is
    if (as) NSApp.appearance = [NSAppearance appearanceNamed:*as == 'd' ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    tick();
  });
}
