// limen_ui_mac.m with a hand that works its widgets: drive_gtk.c's steps.
#import "../../src/runtime/limen_ui_mac.m"
#include <fcntl.h>
#include <unistd.h>
static int shots[8], shot;   // opened before the sandbox
static LimenUi *nth(char k, int n) {
  for (NSNumber *i in [ui_all.allKeys sortedArrayUsingSelector:@selector(compare:)])
    if (ui_all[i].kind == k && n-- == 0) return ui_all[i];
  return nil;
}
static void picture(void) {
  NSView *v = ui_window.contentView.superview ?: ui_window.contentView;   // the title bar too
  NSBitmapImageRep *r = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
  [v cacheDisplayInRect:v.bounds toBitmapImageRep:r];
  NSData *d = [r representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  if (shot < 8 && write(shots[shot++], d.bytes, d.length) < 0) perror("picture");
}
static void act(const char *c) {
  if (c[0] == 'e') c = "ef0";
  LimenUi *u = nil;
  NSString *text = @"";
  if (c[1]) {
    text = @(c + 3 + (c[3] == ' '));
    if (!(u = nth(c[1], c[2] - '0'))) { fprintf(stderr, "ui drive: no widget for %s\n", c); return; }
  }
  switch (c[0]) {
    case 'c': case 'k': [(NSButton *)u.inner performClick:nil]; break;
    case 't':
      if (!((NSTextField *)u.inner).currentEditor) [ui_window makeFirstResponder:u.inner];
      [(NSTextView *)((NSTextField *)u.inner).currentEditor insertText:text replacementRange:NSMakeRange(NSNotFound, 0)];
      break;
    case 'o': [(NSPopUpButton *)u.inner selectItemAtIndex:text.intValue]; [u act:u.inner]; break;
    case 'w': [(NSTableView *)u.inner selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)text.intValue] byExtendingSelection:NO]; break;
    case 'e': {
      NSEvent *e = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:ui_window.windowNumber context:nil
                                  characters:@"\r" charactersIgnoringModifiers:@"\r" isARepeat:NO keyCode:36];
      if (![ui_window performKeyEquivalent:e]) [ui_window sendEvent:e];
      break;
    }
    case 'p': picture(); break;
    case 'q': [ui_window performClose:nil]; break;
  }
}
__attribute__((constructor)) static void drive(void) {
  char *s = getenv("UI_SCRIPT"), *shot_name = getenv("UI_SHOT"), f[4096];
  for (int i = 0; i < 8 && shot_name; i++) {
    snprintf(f, sizeof f, "%s-%d.png", shot_name, i);
    shots[i] = open(f, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0644);
  }
  s = strdup(s ? s : "");
  for (char *p = strtok(s, ";"); p; p = strtok(NULL, ";")) {
    char *op;
    long ms = strtol(p, &op, 10);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ act(op + 1); });
  }
}
