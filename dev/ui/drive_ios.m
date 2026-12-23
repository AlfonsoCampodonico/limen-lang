// limen_ui_ios.m with a hand that works its widgets: drive_gtk.c's steps, of
// which a canvas has c, g and u here. "l" at the end turns a phone's screen into
// an iPad's, or back, "y" goes back from a screen of a Stack, and "n1" puts the
// program aside until "n0".
#import <UIKit/UIKit.h>
static void drive_choose(char kind, NSString *name, void (^then)(NSURL *));
#define UI_CHOOSE drive_choose
#define UI_BOARD [UIPasteboard pasteboardWithName:@"limen-ui-drive" create:YES]   // the user's clipboard stays as it is
#import "../../src/runtime/limen_ui_ios.m"
static int shot;
static BOOL ipad;
static char *picks;
// what the user picks: UI_PICK has the paths, "" for none
static void drive_choose(char kind, NSString *name, void (^then)(NSURL *)) {
  char *end = strchr(picks, ';');
  if (end) *end = 0;
  NSString *path = @(picks);
  picks = end ? end + 1 : picks + strlen(picks);
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ then(path.length ? [NSURL fileURLWithPath:path] : nil); });
}
static LimenUi *nth(char k, int n) {
  for (NSNumber *i in [ui_all.allKeys sortedArrayUsingSelector:@selector(compare:)])
    if (ui_all[i].kind == k && n-- == 0) return ui_all[i];
  return nil;
}
// window n, in the order they opened
static LimenWin *window(int n) {
  NSArray<NSNumber *> *all = [ui_wins.allKeys sortedArrayUsingSelector:@selector(compare:)];
  return n < (int)all.count ? ui_wins[all[(NSUInteger)n]] : nil;
}
// Window n's screen. On a Mac a sheet is a window of its own.
static void picture(int n) {
  UIView *w = window(n).root.view;
  if (!n || !w) w = ui_glass;
  UIGraphicsImageRendererFormat *f = [UIGraphicsImageRendererFormat preferredFormat];
  f.scale = 2;
  NSData *d = [[[UIGraphicsImageRenderer alloc] initWithBounds:w.bounds format:f] PNGDataWithActions:^(UIGraphicsImageRendererContext *c) {
    [w drawViewHierarchyInRect:w.bounds afterScreenUpdates:YES];
  }];
  NSString *to = [NSString stringWithFormat:@"%s-%d.png", getenv("UI_SHOT") ?: "shot", shot++];
  if (!d.length || ![d writeToFile:to atomically:NO]) fprintf(stderr, "ui drive: no picture at %s\n", to.UTF8String);
}
static void shape(void) {
#if TARGET_OS_MACCATALYST
  CGSize z = ipad ? CGSizeMake(1024, 768) : CGSizeMake(390, 844);
  ui_scene.sizeRestrictions.minimumSize = ui_scene.sizeRestrictions.maximumSize = z;
  ui_glass.traitOverrides.horizontalSizeClass = ipad ? UIUserInterfaceSizeClassRegular : UIUserInterfaceSizeClassCompact;
  ui_glass.tintAdjustmentMode = UIViewTintAdjustmentModeNormal;   // though another window is in front
  // a Mac would have the bar at the top in the window's own
  ui_scene.titlebar.titleVisibility = UITitlebarTitleVisibilityHidden;
  for (LimenWin *w in ui_wins.allValues) for (UINavigationController *n in w.screens) n.navigationBar.preferredBehavioralStyle = UIBehavioralStylePad;
#endif   // a simulator is a phone, or an iPad, already
}
static void on_canvas(LimenCanvas *v, char step, const char *text) {
  double at[4] = { 0 };
  sscanf(text, "%lf %lf %lf %lf", &at[0], &at[1], &at[2], &at[3]);
  if (step == 'u') { ui_board_wheel(&v->board, at[0], at[1]); return; }
  if (step != 'c' && step != 'g') { fprintf(stderr, "ui drive: a canvas has no step %c here\n", step); return; }
  ui_board_down(&v->board, at[0], at[1], 1, 0);
  if (step == 'g') ui_board_move(&v->board, at[2], at[3]);
  ui_board_at(&v->board, UI_UP, at[step == 'g' ? 2 : 0], at[step == 'g' ? 3 : 1]);
}
// what the user's choice of a menu's line does
static void line(int n) {
  NSArray<NSString *> *f = ui_wins[@0].menus;
  if ((NSUInteger)n * 4 + 3 < f.count && [f[(NSUInteger)n * 4 + 3] containsString:@"u"]) ui_event(-4, 0, n, f[(NSUInteger)n * 4 + 1].UTF8String);
  else fprintf(stderr, "ui drive: no menu line %d\n", n);
}
static void press(UIControl *b) {
  if (b.enabled) [b sendActionsForControlEvents:UIControlEventPrimaryActionTriggered];
}
static void act(const char *c) {
  LimenWin *first = ui_wins[@0];
  if (c[0] == 'l') { ipad = !ipad; shape(); return; }
  if (c[0] == 'm') { line(atoi(c + 1)); return; }
  if (c[0] == 'b') {
    for (UIBarButtonItem *b in first.screens[ui_at(first)].viewControllers.lastObject.navigationItem.rightBarButtonItems)
      if (b.tag == atoi(c + 1) + 1 && b.enabled) { [b.primaryAction performWithSender:b target:nil]; return; }
    fprintf(stderr, "ui drive: no button %s\n", c + 1);
    return;
  }
  if (c[0] == 'y') { [first.screens[ui_at(first)] popViewControllerAnimated:YES]; return; }
  if (c[0] == 'n') {
    if (c[1] == '1') [ui_scene.delegate sceneDidEnterBackground:ui_scene]; else [ui_scene.delegate sceneWillEnterForeground:ui_scene];
    return;
  }
  if (c[0] == 's') { [first tabBarController:(UITabBarController *)first.root shouldSelectViewController:first.screens[(NSUInteger)atoi(c + 1)]]; return; }
  if (strcmp(c, "e") == 0) c = "ef0";
  LimenUi *u = nil;
  NSString *text = @"";
  if (c[1] && c[0] != 'p' && c[0] != 'q') {
    text = c[3] ? @(c + 3 + (c[3] == ' ')) : @"";
    if (!(u = nth(c[1], c[2] - '0'))) { fprintf(stderr, "ui drive: no widget for %s\n", c); return; }
    if (c[1] == 'v') { on_canvas((LimenCanvas *)u.inner, c[0], text.UTF8String); return; }
  }
  switch (c[0]) {
    case 'c':
      if (c[1] == 'd') {
        const char *y = strchr(c + 4, ' ');
        [(LimenSketch *)u.inner hit:CGPointMake(atof(c + 4), y ? atof(y) : 0)];
      } else press((UIControl *)u.inner);
      break;
    case 'k': {
      UISwitch *s = (UISwitch *)u.inner;
      [s setOn:!s.on animated:NO];
      [s sendActionsForControlEvents:UIControlEventValueChanged];
      break;
    }
    case 'x': case 't': {
      if (c[1] == 'e') { [u.inner becomeFirstResponder]; [(UITextView *)u.inner insertText:text]; break; }
      UITextField *f = (UITextField *)u.inner;
      [f becomeFirstResponder];
      [f insertText:text];
      if (c[0] == 'x') act((char[]){ 'e', c[1], c[2], 0 });
      break;
    }
    case 'o':
      u.value = text.integerValue;
      ui_choices(u);
      [u did:text.intValue text:""];
      break;
    case 'w': [u tableView:(UITableView *)u.inner didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:text.integerValue inSection:0]]; break;
    case 'e': [u textFieldShouldReturn:(UITextField *)u.inner]; break;
    case 'z': [((UITextView *)u.inner).undoManager undo]; break;
    case 'p': picture(c[1] ? c[1] - '0' : 0); break;
    case 'q': ui_event(0, 0, window(c[1] ? c[1] - '0' : 0).ident, ""); break;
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
  if (!ui_glass || !ui_acked) return;
  static BOOL shaped;
  if (!shaped) { shaped = YES; shape(); acted = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); return; }
  // a line that cannot be used may be waiting for a dialog's end
  NSArray<NSString *> *m = ui_wins[@0].menus;
  NSUInteger at = op[1] == 'm' ? (NSUInteger)atoi(op + 2) * 4 + 3 : m.count;
  if (at < m.count && since < 20 * NSEC_PER_SEC && ![m[at] containsString:@"u"]) return;
  char *end = strchr(op, ';');
  left = end ? end + 1 : op + strlen(op);
  if (end) *end = 0;
  before = ms;
  waits = op[1] != 'p' && op[1] != 'l' && strcmp(op + 1, "q") != 0;
  acted = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  act(op + 1);
}
__attribute__((constructor)) static void drive(void) {
  // a window that nobody sees is put to sleep otherwise
  static __unused id awake;
  awake = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical reason:@"a script works it"];
  ipad = getenv("UI_WIDE") != NULL;
  picks = strdup(getenv("UI_PICK") ?: "");
  left = strdup(getenv("UI_SCRIPT") ?: "");
  acted = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  dispatch_async(dispatch_get_main_queue(), ^{ tick(); });
}
