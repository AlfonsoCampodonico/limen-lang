// The std `ui` module's screens on iOS: UIKit, for `limen build --target
// ios-simulator`. dev/ui/ios.sh also builds a program for iOS's frameworks
// on a Mac (Mac Catalyst), which needs no Xcode.
//
// UIKit runs on the process's first thread alone; Limen's tasks run on
// others. What they call here, the events they get back and the operations
// on widgets are those of limen_ui_gtk.c, which describes them.
//
// A phone has no windows, no menu bar and no toolbar, so of a window's parts
//   its sidebar is the tabs at the bottom, on an iPad a sidebar again,
//   its toolbar is buttons in the bar at the top,
//   its menus are behind a button at that bar's end, and their keys work,
//   the windows beside the first are sheets over it,
//   the field over the sidebar is in the bar at the top.
//
// A finger is not a pointer. On a canvas a tap is a click, one held still is
// the other button, and one drawn along is the wheel, but where the program has
// something to take hold of (the operation g).
#import <objc/runtime.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <pthread.h>
#include <setjmp.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct { void (*help)(const char *name, void (*allow)(const char *dir)); void (*files)(const char *(*picked)(const char *token, const char *dir), int far, bool recent); void (*connect)(int sandboxed); void (*loop)(void); void (*done)(void); char **(*args)(int *argc, char **argv); } WUiHooks;
extern const WUiHooks *w_ui_hooks;
#define UI_NO_HELPER   // iOS shows its dialogs for the program itself
#include "limen_ui_files.h"
#include "limen_ui_clip.h"
#include "limen_ui_font.h"
#include "limen_ui_look.h"
#include "limen_ui_draw.h"
#include "limen_ui_page.h"
#include "limen_ui_media.h"
#include "limen_ui_photo.h"
#include "limen_ui_ink.h"
#include "limen_ui_app.h"
typedef void (*UiEvent)(int64_t id, int64_t seq, int64_t value, const char *text);

static pthread_mutex_t ui_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t ui_cv = PTHREAD_COND_INITIALIZER;
static BOOL ui_wanted, ui_over, ui_isopen;   // under ui_mu
static UiEvent ui_event;
static BOOL ui_applying, ui_live;            // a batch is being done; there is a first window
static uint64_t ui_acked, ui_nth;            // when, and which window this is
#include "limen_ui_board.h"
#include "limen_ui_ask.h"

static NSString *ui_string(const char *p, size_t len) {
  NSString *s = [[NSString alloc] initWithBytes:p length:len encoding:NSUTF8StringEncoding];
  // what is not UTF-8 is shown as Latin-1 rather than not at all
  return s ?: [[NSString alloc] initWithBytes:p length:len encoding:NSISOLatin1StringEncoding] ?: @"";
}

// A widget: what stands on the page, and the part that holds the text or the
// rows, where that is another.
@interface LimenUi : NSObject <UITextFieldDelegate, UITextViewDelegate, UITableViewDataSource, UITableViewDelegate, UIContextMenuInteractionDelegate>
@property int ident;
@property char kind;
@property BOOL grow, off;
@property BOOL fresh, telling, bare;   // an editor's: it waits for another text, or to say what changed, or its colours again
@property int texts;                   // how many it has had
@property int64_t seq, typed;   // the last change, and an editor's last one of its text
@property UIView *outer, *inner;
@property NSLayoutConstraint *whole;   // a Scroll's height, that of what it holds; a picture's, from its width
@property NSInteger value;             // a Choice's
@property NSMutableArray<NSString *> *rows;
@property NSMutableArray<LimenUi *> *kids;
@property (weak) LimenUi *box;
@property NSString *asks;              // what of it the program is to be asked for (limen_ui_ask.h)
@property UIContextMenuInteraction *aside;
@property NSMutableArray<NSLayoutConstraint *> *place;
- (void)did:(int64_t)value text:(const char *)text;
@end
static NSMutableDictionary<NSNumber *, LimenUi *> *ui_all;

// The first of an icon's two names is Apple's.
static UIImage *ui_icon(NSString *names) {
  if ([names hasPrefix:@"="]) return nil;   // letters: its words say it
  return [UIImage systemImageNamed:[names componentsSeparatedByString:@" "].firstObject];
}
// a place's title without the tabs that say how far in it is
static NSString *ui_flat(NSString *s) { return [s stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\t\x02\x03\x04\x05\x06"]]; }

// ---------- windows ----------

// Where a window's page is shown: it has the program's keys too.
@interface LimenScreen : UIViewController
@property int win;
@end
// A window: its page, and the fields of its menus, its toolbar and its
// sidebar as they came. The first is the screen, the others sheets, or screens
// that slide in over one of them.
@interface LimenWin : NSObject <UISearchResultsUpdating, UITabBarControllerDelegate, UIAdaptivePresentationControllerDelegate, UINavigationControllerDelegate>
@property int ident, over;                      // over: of a screen, what it is over; else -1
@property BOOL shown;                           // a screen that has slid in, and that the user has not left
@property NSString *title;
@property UIView *page;
@property UIColor *ground;   // behind the page: another where there are lists and groups
@property NSArray<NSString *> *menus, *tools, *marks, *places;
@property NSArray<NSString *> *searched;        // the search field's text and hint, or nothing
@property UISearchController *search;
@property NSArray<NSString *> *seeks;           // the toolbar's field: its text, and how often the keys were to go there
@property int sent;                             // of those
@property NSInteger at;
@property UIViewController *root;               // the tabs, or the one screen
@property NSArray<UINavigationController *> *screens;   // one for each tab, or one; none of a screen's own
@end
static NSMutableDictionary<NSNumber *, LimenWin *> *ui_wins;
static BOOL ui_stacked;           // screens came or went, or are to come back
// The number of the place it is at.
static NSUInteger ui_at(LimenWin *w) { return w.at >= 0 && w.at < (NSInteger)w.screens.count ? (NSUInteger)w.at : 0; }
// Where its page is shown.
static UIViewController *ui_front(LimenWin *w) { return w.over >= 0 ? w.root : w.screens[ui_at(w)].viewControllers.firstObject; }
static UIWindow *ui_glass;        // iOS's own window, once there is a scene
static UIWindowScene *ui_scene;

static LimenWin *ui_win_of(UIView *v) {
  for (LimenWin *w in ui_wins.allValues) if ([v isDescendantOfView:w.page]) return w;
  return nil;
}

// ---------- drawings ----------

// The program's own colour for an ink (limen_ui_ink.h), or `els`.
static UIColor *ui_ink(int which, UIColor *els) {
  static UIColor *had[14];
  if (!ui_has_ink(which)) return els;
  if (!had[-which]) had[-which] = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *t) {
    uint32_t c = uk_own[-which][t.userInterfaceStyle == UIUserInterfaceStyleDark];
    return [UIColor colorWithRed:(c >> 16 & 255) / 255.0 green:(c >> 8 & 255) / 255.0 blue:(c & 255) / 255.0 alpha:1];
  }];
  return had[-which];
}
static UIColor *sketch_color(const UiMark *m) {
  UIColor *c = m->color < 0 ? ui_ink(m->color, nil) : nil;
  if (!c) switch (m->color) {
    case UI_PLAIN: c = UIColor.labelColor; break;
    case UI_FAINT: c = UIColor.secondaryLabelColor; break;
    case UI_ACCENT: c = UIColor.tintColor; break;
    case UI_RED: c = UIColor.systemRedColor; break;
    case UI_ORANGE: c = UIColor.systemOrangeColor; break;
    case UI_YELLOW: c = UIColor.systemYellowColor; break;
    case UI_GREEN: c = UIColor.systemGreenColor; break;
    case UI_BLUE: c = UIColor.systemBlueColor; break;
    case UI_PURPLE: c = UIColor.systemPurpleColor; break;
    case UI_GREY: c = UIColor.systemGrayColor; break;
    case UI_PAPER: c = UIColor.systemBackgroundColor; break;
    case UI_PINK: c = UIColor.systemPinkColor; break;
    case UI_TEAL: c = UIColor.systemTealColor; break;
    default: c = [UIColor colorWithRed:(m->color >> 16 & 255) / 255.0 green:(m->color >> 8 & 255) / 255.0 blue:(m->color & 255) / 255.0 alpha:1];
  }
  if (m->much >= 1) return c;
  // of what the colour is now, which may be seen through itself
  c = [c resolvedColorWithTraitCollection:UITraitCollection.currentTraitCollection];
  return [c colorWithAlphaComponent:CGColorGetAlpha(c.CGColor) * MAX(m->much, 0)];
}
// The fixed-width font of code: the program's own (limen_ui_font.h), or the
// system's.
static UIFont *ui_fixed(double size, int face) {
  UIFont *f = CFBridgingRelease(ui_own_font(size, face));
  if (f) return f;
  f = [UIFont monospacedSystemFontOfSize:size weight:face & 1 ? UIFontWeightBold : UIFontWeightRegular];
  UIFontDescriptor *d = face & 2 ? [f.fontDescriptor fontDescriptorWithSymbolicTraits:f.fontDescriptor.symbolicTraits | UIFontDescriptorTraitItalic] : nil;
  return d ? [UIFont fontWithDescriptor:d size:size] : f;
}
static UIFont *sketch_font(double size, int face) {
  if (face & 4) return ui_fixed(size, face);
  UIFont *f = face & 1 ? [UIFont boldSystemFontOfSize:size] : [UIFont systemFontOfSize:size];
  UIFontDescriptor *d = face & 2 ? [f.fontDescriptor fontDescriptorWithSymbolicTraits:f.fontDescriptor.symbolicTraits | UIFontDescriptorTraitItalic] : nil;
  return d ? [UIFont fontWithDescriptor:d size:size] : f;
}
static void sketch_marks(const UiSketch *k) {
  CGContextRef g = UIGraphicsGetCurrentContext();
  int deep = 0;
  for (int i = 0; i < k->n; i++) {
    UiMark *m = &k->marks[i];
    CGRect box = CGRectStandardize(CGRectMake(m->x, m->y, m->w, m->h));
    if (m->kind == 'p') {
      CGContextSaveGState(g);
      UIRectClip(box);
      CGContextTranslateCTM(g, m->x, m->y);
      sketch_marks(ui_sketch_inner(m));
      CGContextRestoreGState(g);
      continue;
    }
    if (m->kind == 'i') { ui_photo_draw(g, m); continue; }
    if (m->kind == '(') { CGContextSaveGState(g); UIRectClip(box); deep++; continue; }
    if (m->kind == ')') { if (deep) { CGContextRestoreGState(g); deep--; } continue; }
    UIColor *c = sketch_color(m);
    [c set];
    if (m->kind == 'b') { UIRectFillUsingBlendMode(box, kCGBlendModeNormal); continue; }
    if (m->kind == 'w') {
      if (m->w <= 0) continue;
      NSAttributedString *s = [[NSAttributedString alloc] initWithString:ui_string(m->text, strlen(m->text))
                                                              attributes:@{ NSFontAttributeName: sketch_font(m->w, m->face), NSForegroundColorAttributeName: c }];
      CGSize z = s.size;
      [s drawAtPoint:CGPointMake(m->x - z.width * m->side / 2, m->y - z.height / 2)];
      continue;
    }
    double r = MAX(m->w, 0);
    UIBezierPath *p = [UIBezierPath bezierPath];
    if (m->kind == 'd' || m->kind == 'o') p = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(m->x - r, m->y - r, r * 2, r * 2)];
    else for (int j = 0; j < m->n; j++) {
      CGPoint at = CGPointMake(m->at[j * 2], m->at[j * 2 + 1]);
      if (j) [p addLineToPoint:at]; else [p moveToPoint:at];
    }
    p.lineCapStyle = kCGLineCapRound;
    p.lineJoinStyle = kCGLineJoinRound;
    p.lineWidth = m->size;
    if (p.empty) continue;
    if (m->kind == 'f' || m->kind == 'd') [p fill]; else if (m->size > 0) [p stroke];
  }
  while (deep--) CGContextRestoreGState(g);
}

// A drawing: as large as it says, or smaller where there is less room, and
// larger when it grows.
@interface LimenSketch : UIView
@property UiSketch *sketch;
@property BOOL grows, hears, off;
@property (weak) LimenUi *of;
@end
@implementation LimenSketch
- (CGSize)intrinsicContentSize { return self.sketch ? CGSizeMake(self.sketch->width, self.sketch->height) : CGSizeMake(UIViewNoIntrinsicMetric, UIViewNoIntrinsicMetric); }
- (void)dealloc { ui_sketch_free(_sketch); }
- (void)drawRect:(CGRect)dirty {
  UiSketch *k = self.sketch;
  CGSize z = self.bounds.size;
  double x = 0, y = 0, by = k ? ui_sketch_fit(k, z.width, z.height, self.grows, &x, &y) : 0;
  if (by <= 0) return;
  CGContextRef g = UIGraphicsGetCurrentContext();
  CGContextSaveGState(g);
  UIRectClip(CGRectMake(x, y, k->width * by, k->height * by));
  CGContextTranslateCTM(g, x, y);
  CGContextScaleCTM(g, by, by);
  sketch_marks(k);
  CGContextRestoreGState(g);
}
- (void)tapped:(UITapGestureRecognizer *)t { [self hit:[t locationInView:self]]; }
- (void)hit:(CGPoint)p {
  char at[64];
  if (self.hears && !self.off && self.sketch && ui_sketch_hit(self.sketch, self.bounds.size.width, self.bounds.size.height, self.grows, p.x, p.y, at, sizeof at)) [self.of did:0 text:at];
}
@end

// ---------- a canvas ----------

static int ui_held(UIKeyModifierFlags f) {
  return (f & UIKeyModifierShift ? UI_SHIFT : 0) | (f & UIKeyModifierAlternate ? UI_ALT : 0) | (f & UIKeyModifierCommand ? UI_COMMAND : 0);
}
// The keys that type nothing: the name the program knows each by, the number a
// keyboard gives it, what a UIKeyCommand calls it, and its picture on a strip.
typedef struct { const char *name; long code; CFStringRef input; const char *icon; } UiKey;
static const UiKey *ui_keys(int *n) {
  static UiKey all[27];
  static dispatch_once_t once;
#define K(s) (__bridge CFStringRef)(s)
  dispatch_once(&once, ^{
    UiKey some[] = {
      { "Left", UIKeyboardHIDUsageKeyboardLeftArrow, K(UIKeyInputLeftArrow), "arrow.left" },
      { "Right", UIKeyboardHIDUsageKeyboardRightArrow, K(UIKeyInputRightArrow), "arrow.right" },
      { "Up", UIKeyboardHIDUsageKeyboardUpArrow, K(UIKeyInputUpArrow), "arrow.up" },
      { "Down", UIKeyboardHIDUsageKeyboardDownArrow, K(UIKeyInputDownArrow), "arrow.down" },
      { "Home", UIKeyboardHIDUsageKeyboardHome, K(UIKeyInputHome), "arrow.up.to.line" },
      { "End", UIKeyboardHIDUsageKeyboardEnd, K(UIKeyInputEnd), "arrow.down.to.line" },
      { "PageUp", UIKeyboardHIDUsageKeyboardPageUp, K(UIKeyInputPageUp), "chevron.up.2" },
      { "PageDown", UIKeyboardHIDUsageKeyboardPageDown, K(UIKeyInputPageDown), "chevron.down.2" },
      { "Delete", UIKeyboardHIDUsageKeyboardDeleteForward, K(UIKeyInputDelete), "delete.right" },
      { "Backspace", UIKeyboardHIDUsageKeyboardDeleteOrBackspace, CFSTR("\b"), "delete.left" },
      { "Enter", UIKeyboardHIDUsageKeyboardReturnOrEnter, CFSTR("\r"), "return" },
      { "Enter", UIKeyboardHIDUsageKeypadEnter, NULL, "return" },
      { "Tab", UIKeyboardHIDUsageKeyboardTab, CFSTR("\t"), "arrow.right.to.line" },
      { "Escape", UIKeyboardHIDUsageKeyboardEscape, K(UIKeyInputEscape), "xmark" },
      { "F1", UIKeyboardHIDUsageKeyboardF1, K(UIKeyInputF1) }, { "F2", UIKeyboardHIDUsageKeyboardF2, K(UIKeyInputF2) },
      { "F3", UIKeyboardHIDUsageKeyboardF3, K(UIKeyInputF3) }, { "F4", UIKeyboardHIDUsageKeyboardF4, K(UIKeyInputF4) },
      { "F5", UIKeyboardHIDUsageKeyboardF5, K(UIKeyInputF5) }, { "F6", UIKeyboardHIDUsageKeyboardF6, K(UIKeyInputF6) },
      { "F7", UIKeyboardHIDUsageKeyboardF7, K(UIKeyInputF7) }, { "F8", UIKeyboardHIDUsageKeyboardF8, K(UIKeyInputF8) },
      { "F9", UIKeyboardHIDUsageKeyboardF9, K(UIKeyInputF9) }, { "F10", UIKeyboardHIDUsageKeyboardF10, K(UIKeyInputF10) },
      { "F11", UIKeyboardHIDUsageKeyboardF11, K(UIKeyInputF11) }, { "F12", UIKeyboardHIDUsageKeyboardF12, K(UIKeyInputF12) },
    };
    memcpy(all, some, sizeof some);
  });
#undef K
  *n = 26;
  return all;
}
static const UiKey *ui_key_named(NSString *s) {
  int n;
  const UiKey *all = ui_keys(&n);
  for (int i = 0; i < n; i++) if (strcmp(all[i].name, s.UTF8String) == 0) return &all[i];
  return NULL;
}
// A key by the name the program knows it by, or the text it types, or nil.
static NSString *ui_key(UIKey *k) {
  int n;
  const UiKey *all = ui_keys(&n);
  for (int i = 0; i < n; i++) if (all[i].code == k.keyCode) return @(all[i].name);
  if (k.modifierFlags & (UIKeyModifierCommand | UIKeyModifierControl)) return nil;
  NSString *s = k.characters;
  return s.length && [s characterAtIndex:0] >= 0x20 && ![s hasPrefix:@"UIKeyInput"] ? s : nil;
}

@class LimenCanvas;
// The field of a canvas: the program can have a key before the text does.
@interface LimenEdit : UITextField
@property (weak) LimenCanvas *canvas;
@end
// The ground it stands on, which a finger does not go through.
@interface LimenPaper : UIView
@property BOOL bezel;                     // the field has an edge
@end
@implementation LimenPaper
- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {}
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {}
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {}
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {}
@end

#define UI_FAR 1e6   // how much there is to scroll either way
@interface LimenCanvas : UIView <UIScrollViewDelegate, UIGestureRecognizerDelegate, UITextFieldDelegate, UIEditMenuInteractionDelegate> {
@public
  UiBoard board;
}
@property (nonatomic) UiSketch *sketch;
@property BOOL off;
@property (weak) LimenUi *of;
// A finger drawn along is this one's, which nobody sees and which has nothing
// in it: it knows how far that goes and how it goes on after.
@property UIScrollView *wheel;
@property CGPoint looked;                 // where that was
@property NSTimeInterval rolled;          // and when it last went on
@property NSArray<NSString *> *grips;     // x, y, width, height of each
@property (weak) UITouch *finger;         // the one that is down
@property BOOL pressing, tapping;         // it is the pointer; it is a tap unless it moves
@property CGPoint last, aside;            // where it was, and the menu goes
@property NSTimer *still;
@property NSTimeInterval moved;
@property UILongPressGestureRecognizer *hold;
@property UIEditMenuInteraction *popup;
@property NSArray<NSString *> *lines;     // the menu's
@property LimenPaper *paper;              // the field and its ground, while there
@property LimenEdit *edit;
@property UIView *none;                   // in place of the phone's keyboard
@property NSArray<NSString *> *takes, *keys;
@property NSMutableDictionary<NSNumber *, UIView *> *controls;   // its buttons and tabs
@property NSInteger from, to;             // what the program has selected, in bytes
@property NSString *was;                  // the field's text as last said or given
@property NSRange at;                     // and what is selected in it
@property BOOL changed, telling;          // since then; and it will be said
@property int64_t asking;                 // the key the program has yet to answer, by its number
@property NSString *ahead;                // and what is typed until then
@property NSTimer *again;                 // while a key is down
@property NSInteger code;                 // which
- (void)focus;
- (void)pressed:(NSString *)key held:(int)held;
- (void)place:(NSArray<NSString *> *)f late:(BOOL)late;
- (void)strip:(NSArray<NSString *> *)keys;
- (void)controls:(NSArray<NSString *> *)f;
- (void)heard:(int64_t)nth;
- (BOOL)waits:(NSString *)s;
- (void)pop:(NSArray<NSString *> *)f;
- (void)tap:(CGPoint)p times:(int)times held:(int)held;
- (void)press:(CGPoint)p times:(int)times held:(int)held;
- (void)drag:(CGPoint)p;
- (void)lifts;
- (void)asked:(CGPoint)p;
- (BOOL)gripped:(CGPoint)p;
@end

@implementation LimenEdit
// Those of a keyboard that is there; the phone's own says Enter in
// textFieldShouldReturn:.
- (NSArray<UIKeyCommand *> *)keyCommands {
  if (self.markedTextRange) return super.keyCommands;   // it may be at a word that is not finished
  NSMutableArray<UIKeyCommand *> *all = [NSMutableArray array];
  static const UIKeyModifierFlags with[] = { 0, UIKeyModifierShift, UIKeyModifierAlternate, UIKeyModifierCommand, UIKeyModifierShift | UIKeyModifierCommand };
  for (NSString *s in self.canvas.takes) {
    const UiKey *k = ui_key_named(s);
    for (int i = 0; i < (k ? 5 : 1); i++) {
      UIKeyCommand *c = [UIKeyCommand commandWithTitle:@"" image:nil action:@selector(key:) input:k ? (__bridge NSString *)k->input : s modifierFlags:with[i] propertyList:s];
      c.wantsPriorityOverSystemBehavior = YES;
      [all addObject:c];
    }
  }
  return all;
}
- (void)key:(UIKeyCommand *)c {
  NSString *k = c.propertyList;
  int held = ui_held(c.modifierFlags);
  NSString *s = held ? nil : [k isEqual:@"Enter"] ? @"\n" : [k isEqual:@"Tab"] ? @"\t" : nil;
  if (!s || ![self.canvas waits:s]) [self.canvas pressed:k held:held];
}
@end

typedef void (^UiTook)(NSUInteger line, NSString *says);
static NSArray<UIMenuElement *> *ui_menu(NSArray<NSString *> *f, NSUInteger *i, UiTook took);

static NSHashTable<LimenCanvas *> *ui_canvases;   // those in a window, for a film's next picture
@implementation LimenCanvas
- (instancetype)init {
  if (!(self = [super initWithFrame:CGRectZero])) return nil;
  self.clipsToBounds = YES;
  self.grips = self.takes = self.keys = @[];
  UIScrollView *s = self.wheel = [[UIScrollView alloc] init];
  s.hidden = YES;
  s.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
  s.contentSize = CGSizeMake(2 * UI_FAR, 2 * UI_FAR);
  s.contentOffset = self.looked = CGPointMake(UI_FAR, UI_FAR);
  s.directionalLockEnabled = YES;
  s.scrollsToTop = NO;
  s.delegate = self;
  s.panGestureRecognizer.allowedTouchTypes = @[@(UITouchTypeDirect), @(UITouchTypePencil)];
  [self addSubview:s];
  [self addGestureRecognizer:s.panGestureRecognizer];
  self.hold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(holds:)];
  self.hold.delegate = self;
  self.hold.allowedTouchTypes = s.panGestureRecognizer.allowedTouchTypes;
  [self addGestureRecognizer:self.hold];
  self.popup = [[UIEditMenuInteraction alloc] initWithDelegate:self];
  [self addInteraction:self.popup];
  return self;
}
- (void)dealloc {
  [_still invalidate];
  [_again invalidate];
  ui_sketch_free(_sketch);
}
- (void)layoutSubviews {
  [super layoutSubviews];
  self.wheel.frame = self.bounds;
  [self styled];
  ui_board_size(&board, self.bounds.size.width, self.bounds.size.height);
}
- (void)traitCollectionDidChange:(UITraitCollection *)was { [super traitCollectionDidChange:was]; [self styled]; }
- (void)styled { if (self.window) ui_board_style(&board, self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark); }
- (void)didMoveToWindow {
  [super didMoveToWindow];
  if (!self.window) { [ui_canvases removeObject:self]; [self stops]; [self.still invalidate]; self.still = nil; return; }
  if (!ui_canvases) ui_canvases = [NSHashTable weakObjectsHashTable];
  [ui_canvases addObject:self];
  // the way back from the screen's edge goes first
  for (UIResponder *r = self.nextResponder; r; r = r.nextResponder)
    if ([r isKindOfClass:UIViewController.class]) {
      UIGestureRecognizer *back = ((UIViewController *)r).navigationController.interactivePopGestureRecognizer;
      if (back) [self.wheel.panGestureRecognizer requireGestureRecognizerToFail:back];
      break;
    }
  dispatch_async(dispatch_get_main_queue(), ^{ [self focus]; });
}
- (void)drawRect:(CGRect)dirty { if (self.sketch) sketch_marks(self.sketch); }
- (BOOL)films:(int64_t)id in:(const UiSketch *)k {
  for (int i = 0; k && i < k->n; i++) if ((k->marks[i].kind == 'i' && k->marks[i].n == id) || (k->marks[i].kind == 'p' && [self films:id in:k->marks[i].inner])) return YES;
  return NO;
}

// ---------- a finger

- (BOOL)gripped:(CGPoint)p {
  NSArray<NSString *> *g = self.grips;
  for (NSUInteger i = 0; i + 3 < g.count; i += 4)
    if (CGRectContainsPoint(CGRectMake(g[i].doubleValue, g[i + 1].doubleValue, g[i + 2].doubleValue, g[i + 3].doubleValue), p)) return YES;
  return NO;
}
- (void)press:(CGPoint)p times:(int)times held:(int)held {
  [self focus];
  [self tell];
  self.last = p;
  self.pressing = YES;
  self.moved = NSProcessInfo.processInfo.systemUptime;
  ui_board_down(&board, p.x, p.y, times, held);
  // Held still outside, it says where it is again and again; and at the edge,
  // since a finger cannot go further than the screen.
  [self.still invalidate];
  __weak LimenCanvas *me = self;
  self.still = [NSTimer timerWithTimeInterval:0.04 repeats:YES block:^(NSTimer *t) {
    LimenCanvas *c = me;
    if (!c) { [t invalidate]; return; }
    if (!CGRectContainsPoint(CGRectInset(c.bounds, 24, 24), c.last) && NSProcessInfo.processInfo.systemUptime - c.moved > 0.03) ui_board_move(&c->board, c.last.x, c.last.y);
  }];
  [NSRunLoop.mainRunLoop addTimer:self.still forMode:NSRunLoopCommonModes];
}
- (void)drag:(CGPoint)p {
  if (!self.pressing) return;
  self.last = p;
  self.moved = NSProcessInfo.processInfo.systemUptime;
  ui_board_move(&board, p.x, p.y);
}
- (void)lifts {
  if (!self.pressing) return;
  self.pressing = NO;
  [self.still invalidate];
  self.still = nil;
  ui_board_at(&board, UI_UP, self.last.x, self.last.y);
}
- (void)tap:(CGPoint)p times:(int)times held:(int)held {
  [self press:p times:times held:held];
  [self lifts];
}
- (void)asked:(CGPoint)p {
  [self focus];
  [self tell];
  self.aside = p;
  ui_board_at(&board, UI_ASIDE, p.x, p.y);
}
- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
  if (self.off || self.finger) return;
  UITouch *t = self.finger = ts.anyObject;
  CGPoint p = [t locationInView:self];
  self.tapping = NO;
  if (t.type == UITouchTypeIndirectPointer) {   // a mouse or a trackpad
    if (e.buttonMask & UIEventButtonMaskSecondary) [self asked:p];
    else [self press:p times:(int)t.tapCount held:ui_held(e.modifierFlags)];
  } else if (self.wheel.decelerating || NSProcessInfo.processInfo.systemUptime - self.rolled < 0.06) [self.wheel setContentOffset:self.wheel.contentOffset animated:NO];   // it stops what goes on, and is no tap
  else if ([self gripped:p]) [self press:p times:(int)t.tapCount held:0];
  else {
    self.tapping = YES;
    self.last = p;
  }
}
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
  if (self.finger && [ts containsObject:self.finger]) [self drag:[self.finger locationInView:self]];
}
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
  UITouch *t = self.finger;
  if (!t || ![ts containsObject:t]) return;
  self.finger = nil;
  if (self.pressing) { self.last = [t locationInView:self]; [self lifts]; }
  else if (self.tapping && !self.off) [self tap:self.last times:(int)t.tapCount held:ui_held(e.modifierFlags)];
  self.tapping = NO;
}
// it is drawn along, or held
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
  if (self.finger && ![ts containsObject:self.finger]) return;
  self.finger = nil;
  self.tapping = NO;
  [self lifts];
}
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
  if (g == self.wheel.panGestureRecognizer) return !self.off && !self.pressing && !(self.paper && CGRectContainsPoint(self.paper.frame, [g locationInView:self]));
  if (g == self.hold) return !self.off && !self.pressing;
  return [super gestureRecognizerShouldBegin:g];
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)t { return t.view == self; }
- (void)scrollViewDidScroll:(UIScrollView *)s {
  CGPoint p = s.contentOffset, was = self.looked;
  self.looked = p;
  self.rolled = NSProcessInfo.processInfo.systemUptime;
  if (self.off || (p.x == was.x && p.y == was.y)) return;
  // where the finger is, or was when it let go
  if (s.dragging && !s.decelerating) { CGPoint at = [s.panGestureRecognizer locationInView:self]; ui_board_over(&board, at.x, at.y); }
  ui_board_wheel(&board, p.x - was.x, p.y - was.y);
}
// at rest it goes back to the middle, so that there is always more
- (void)rests {
  self.looked = CGPointMake(UI_FAR, UI_FAR);
  NSTimeInterval was = self.rolled;
  self.wheel.contentOffset = self.looked;
  self.rolled = was;
}
- (void)scrollViewDidEndDecelerating:(UIScrollView *)s { [self rests]; }
- (void)scrollViewDidEndDragging:(UIScrollView *)s willDecelerate:(BOOL)on { if (!on) [self rests]; }

// ---------- the menu

- (void)holds:(UILongPressGestureRecognizer *)g { if (g.state == UIGestureRecognizerStateBegan) [self asked:[g locationInView:self]]; }
- (void)pop:(NSArray<NSString *> *)f {
  self.lines = f;
  if (self.window) [self.popup presentEditMenuWithConfiguration:[UIEditMenuConfiguration configurationWithIdentifier:nil sourcePoint:self.aside]];
}
- (UIMenu *)editMenuInteraction:(UIEditMenuInteraction *)m menuForConfiguration:(UIEditMenuConfiguration *)c suggestedActions:(NSArray<UIMenuElement *> *)had {
  NSUInteger i = 0;
  int64_t whom = board.id;
  return [UIMenu menuWithChildren:ui_menu(self.lines, &i, ^(NSUInteger n, NSString *says) { ui_event(-7, whom, (int64_t)n, says.UTF8String); })];
}

// ---------- a keyboard that is there

// While the field is there it has the keyboard, also after a tap beside it.
- (BOOL)canBecomeFirstResponder { return !self.off && !self.edit; }
// It hears a keyboard that is there. The phone's own is for the field: a menu
// that opens would bring it up here too.
- (UIView *)inputView {
  if (!self.none) self.none = [[UIView alloc] init];
  return self.none;
}
- (void)focus {
  if (!self.window || self.off) return;
  if (!self.edit) { if (!self.isFirstResponder) [self becomeFirstResponder]; return; }
  if (self.edit.isFirstResponder) return;
  BOOL was = ui_applying;
  ui_applying = YES;
  [self.edit becomeFirstResponder];
  [self select];
  ui_applying = was;
}
- (void)pressed:(NSString *)key held:(int)held {
  [self tell];
  if (self.edit) self.asking = ++board.sent;
  ui_board_text(&board, UI_PRESSED, self.edit ? self.asking : 0, held, 0, key.UTF8String);
}
- (void)stops { [self.again invalidate]; self.again = nil; }
- (void)pressesBegan:(NSSet<UIPress *> *)ps withEvent:(UIPressesEvent *)e {
  UIKey *k = ps.anyObject.key;
  NSString *s = k && !self.off && !self.edit ? ui_key(k) : nil;
  if (!s) { [super pressesBegan:ps withEvent:e]; return; }
  int held = ui_held(k.modifierFlags);
  self.code = k.keyCode;
  [self stops];
  [self pressed:s held:held];
  // held down, it comes again and again
  __weak LimenCanvas *me = self;
  self.again = [NSTimer timerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *t) {
    LimenCanvas *c = me;
    if (!c.isFirstResponder) { [t invalidate]; return; }
    [c pressed:s held:held];
  }];
  self.again.fireDate = [NSDate dateWithTimeIntervalSinceNow:0.4];
  [NSRunLoop.mainRunLoop addTimer:self.again forMode:NSRunLoopCommonModes];
}
- (void)pressesEnded:(NSSet<UIPress *> *)ps withEvent:(UIPressesEvent *)e {
  for (UIPress *p in ps) if (p.key.keyCode == self.code) [self stops];
  [super pressesEnded:ps withEvent:e];
}
- (void)pressesCancelled:(NSSet<UIPress *> *)ps withEvent:(UIPressesEvent *)e {
  [self stops];
  [super pressesCancelled:ps withEvent:e];
}

// ---------- the field

// What the program says of it: its place, what is selected, its face, its
// text and the keys the program takes; or nothing, and it goes. `late` when
// the user has changed it since the program last heard. While it stays from
// one view to the next, so does the phone's keyboard.
- (void)place:(NSArray<NSString *> *)f late:(BOOL)late {
  if (f.count < 9) {
    if (!self.edit) return;
    BOOL mine = self.edit.isFirstResponder;
    LimenPaper *paper = self.paper;
    self.edit.canvas = nil;
    self.edit.delegate = nil;
    self.edit = nil;
    self.paper = nil;
    self.asking = 0;
    self.ahead = nil;
    self.changed = NO;
    self.isAccessibilityElement = !self.controls.count;
    if (mine) [self focus];
    [paper removeFromSuperview];
    return;
  }
  BOOL bezel = (f[6].intValue & 8) != 0;
  if (self.edit && self.paper.bezel != bezel) [self place:@[] late:NO];
  BOOL new = !self.edit;
  if (new) {
    LimenEdit *e = [[LimenEdit alloc] init];
    e.borderStyle = bezel ? UITextBorderStyleRoundedRect : UITextBorderStyleNone;
    e.autocapitalizationType = UITextAutocapitalizationTypeNone;
    e.autocorrectionType = UITextAutocorrectionTypeNo;
    e.spellCheckingType = UITextSpellCheckingTypeNo;
    e.smartQuotesType = UITextSmartQuotesTypeNo;
    e.smartDashesType = UITextSmartDashesTypeNo;
    e.smartInsertDeleteType = UITextSmartInsertDeleteTypeNo;
    if (@available(iOS 17.0, *)) e.inlinePredictionType = UITextInlinePredictionTypeNo;
    e.delegate = self;
    e.canvas = self;
    self.edit = e;
    self.paper = [[LimenPaper alloc] init];
    self.paper.bezel = bezel;
    self.paper.backgroundColor = bezel ? UIColor.clearColor : ui_ink(UI_PAPER, UIColor.systemBackgroundColor);
    [self.paper addSubview:e];
    [self addSubview:self.paper];
    self.isAccessibilityElement = NO;   // or nobody finds the field
    e.inputAccessoryView = [self buttons];
  }
  LimenEdit *e = self.edit;
  UIFont *font = sketch_font(13, f[6].intValue & 7);
  if (![e.font isEqual:font]) e.font = font;
  CGRect r = CGRectStandardize(CGRectMake(f[0].doubleValue, f[1].doubleValue, f[2].doubleValue, f[3].doubleValue));
  self.paper.frame = r;
  e.frame = bezel ? self.paper.bounds : CGRectMake(2, 0, MAX(CGRectGetWidth(r) - 4, 0), CGRectGetHeight(r));
  e.placeholder = f[8];
  self.takes = [f subarrayWithRange:NSMakeRange(9, f.count - 9)];
  if (new || !late) {
    self.from = f[4].integerValue;
    self.to = f[5].integerValue;
    if (![e.text isEqual:f[7]]) {
      e.text = f[7];
      [e.undoManager removeAllActionsWithTarget:e];
    }
    self.was = f[7];
    self.changed = NO;
    [self select];
  }
  // it takes the keyboard as it comes, and not from another widget after
  if (new) [self focus];
}

// ---------- its buttons and tabs

- (UIButton *)made:(int)which closes:(BOOL)closes {
  __weak LimenCanvas *me = self;
  NSTimeInterval made = NSProcessInfo.processInfo.systemUptime;
  return [UIButton buttonWithType:UIButtonTypeSystem primaryAction:[UIAction actionWithHandler:^(UIAction *a) {
    LimenCanvas *c = me;
    // nor the second tap of a double one, whose first was for another
    if (!c || NSProcessInfo.processInfo.systemUptime - made < 0.25) return;
    [c tell];
    ui_board_control(&c->board, closes ? UI_CLOSED : UI_CLICKED, which);
  }]];
}
// They stay what they are from one view to the next, by their ids. A tab is
// two buttons: itself, and what closes it.
static char ui_style;
- (void)controls:(NSArray<NSString *> *)f {
  NSMutableDictionary<NSNumber *, UIView *> *old = self.controls, *now = [NSMutableDictionary dictionary];
  for (NSUInteger i = 0; i + UI_CONTROL <= f.count; i += UI_CONTROL) {
    int which = f[i].intValue, flags = f[i + 8].intValue;
    NSString *style = f[i + 5], *text = f[i + 6], *icon = f[i + 7];
    BOOL tab = [style isEqual:@"t"], on = flags & 1, words = !icon.length || flags & 4;
    UIView *v = old[@(which)];
    if (!v || ![objc_getAssociatedObject(v, &ui_style) isEqual:style]) {
      [v removeFromSuperview];
      v = [[UIView alloc] init];
      objc_setAssociatedObject(v, &ui_style, style, OBJC_ASSOCIATION_COPY);
      [v addSubview:[self made:which closes:NO]];
      if (tab) {
        UIButton *shut = [self made:which closes:YES];
        [shut setImage:[UIImage systemImageNamed:@"xmark" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:9]] forState:UIControlStateNormal];
        shut.accessibilityLabel = @"Close Tab";
        [v addSubview:shut];
      }
      [self addSubview:v];
    }
    [old removeObjectForKey:@(which)];
    now[@(which)] = v;
    v.frame = CGRectMake(f[i + 1].doubleValue, f[i + 2].doubleValue, MAX(f[i + 3].doubleValue, 0), MAX(f[i + 4].doubleValue, 0));
    UIButton *b = v.subviews[0];
    UIButtonConfiguration *c = [style isEqual:@"m"] ? UIButtonConfiguration.filledButtonConfiguration : [style isEqual:@"p"] || [style isEqual:@"f"] || on ? UIButtonConfiguration.grayButtonConfiguration : UIButtonConfiguration.plainButtonConfiguration;
    c.contentInsets = NSDirectionalEdgeInsetsMake(0, 6, 0, 6);
    c.imagePadding = 4;
    c.titleLineBreakMode = NSLineBreakByTruncatingTail;
    BOOL field = [style isEqual:@"f"], empty = field && !text.length;
    NSMutableDictionary *as = [@{ NSFontAttributeName: [UIFont systemFontOfSize:13] } mutableCopy];
    if (field) as[NSForegroundColorAttributeName] = empty ? UIColor.placeholderTextColor : UIColor.labelColor;
    if (words) c.attributedTitle = [[NSAttributedString alloc] initWithString:empty ? f[i + 9] : text attributes:as];
    b.contentHorizontalAlignment = field ? UIControlContentHorizontalAlignmentLeading : UIControlContentHorizontalAlignmentCenter;
    if (icon.length) c.image = ui_icon(icon);
    c.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:13];
    b.configuration = c;
    b.accessibilityLabel = text;
    b.accessibilityTraits = on ? b.accessibilityTraits | UIAccessibilityTraitSelected : b.accessibilityTraits & ~UIAccessibilityTraitSelected;
    b.enabled = !(flags & 2);
    CGRect in = v.bounds;
    b.frame = in;
    if (tab) v.subviews[1].frame = CGRectMake(CGRectGetWidth(in) - 24, 0, 24, CGRectGetHeight(in));
  }
  for (UIView *v in old.allValues) [v removeFromSuperview];
  self.controls = now;
  self.isAccessibilityElement = !self.edit && !now.count;   // or nobody finds them
}
- (NSRange)selected {
  UITextField *e = self.edit;
  UITextRange *r = e.selectedTextRange;
  if (!r) return self.at;
  return NSMakeRange((NSUInteger)[e offsetFromPosition:e.beginningOfDocument toPosition:r.start], (NSUInteger)[e offsetFromPosition:r.start toPosition:r.end]);
}
- (void)select {
  UITextField *e = self.edit;
  NSUInteger a = ui_units(e.text, MIN(self.from, self.to)), b = ui_units(e.text, MAX(self.from, self.to));
  self.at = NSMakeRange(a, b - a);
  if (!e.isFirstResponder || NSEqualRanges([self selected], self.at)) return;
  UITextPosition *p = [e positionFromPosition:e.beginningOfDocument offset:(NSInteger)a], *q = [e positionFromPosition:e.beginningOfDocument offset:(NSInteger)b];
  if (p && q) e.selectedTextRange = [e textRangeFromPosition:p toPosition:q];
}
// The text or what is selected changed. The two come one after the other, so
// the program hears of both a moment later, and of what an input method is
// at once that is done.
- (void)textFieldDidChangeSelection:(UITextField *)e {
  if (ui_applying || e != self.edit) return;
  if (!self.changed && NSEqualRanges([self selected], self.at) && [e.text isEqual:self.was]) return;
  self.of.seq++;   // what the program says from before this is late
  self.changed = YES;
  if (self.telling) return;
  self.telling = YES;
  __weak LimenCanvas *me = self;
  dispatch_async(dispatch_get_main_queue(), ^{ LimenCanvas *c = me; c.telling = NO; [c tell]; });
}
- (void)tell {
  UITextField *e = self.edit;
  if (!self.changed || !e || e.markedTextRange) return;
  self.changed = NO;
  self.was = [e.text copy];
  self.at = [self selected];
  ui_board_text(&board, UI_EDITED, self.of.seq, ui_bytes(self.was, self.at.location), ui_bytes(self.was, NSMaxRange(self.at)), self.was.UTF8String);
}
// A key may put another text in the field, or the field in another place, so
// what is typed before the program has answered waits: it is for that one.
- (BOOL)waits:(NSString *)s {
  if (!self.asking) return NO;
  self.ahead = [self.ahead ?: @"" stringByAppendingString:s];
  return YES;
}
- (BOOL)textFieldShouldReturn:(UITextField *)e {
  if (![self waits:@"\n"] && [self.takes containsObject:@"Enter"]) [self pressed:@"Enter" held:0];
  return NO;
}
- (BOOL)textField:(UITextField *)e shouldChangeCharactersInRange:(NSRange)r replacementString:(NSString *)s {
  return ![self waits:s.length ? s : @"\b"];
}
- (void)heard:(int64_t)nth {
  ui_board_heard(&board, nth);
  if (!self.asking || nth < self.asking) return;
  __weak LimenCanvas *me = self;
  dispatch_async(dispatch_get_main_queue(), ^{ [me goOn:nth]; });
}
- (void)goOn:(int64_t)nth {
  if (!self.asking || nth < self.asking) return;
  NSString *s = self.ahead;
  self.ahead = nil;
  self.asking = 0;
  for (NSUInteger i = 0; i < s.length && self.edit;) {
    NSRange c = [s rangeOfComposedCharacterSequenceAtIndex:i];
    NSString *one = [s substringWithRange:c];
    i = NSMaxRange(c);
    if ([one isEqual:@"\n"]) [self textFieldShouldReturn:self.edit];
    else if ([one isEqual:@"\t"] && [self.takes containsObject:@"Tab"]) [self pressed:@"Tab" held:0];
    else if ([one isEqual:@"\b"]) [self.edit deleteBackward];
    else [self.edit insertText:one];
    if (self.asking) { self.ahead = [s substringFromIndex:i]; return; }
  }
}

// ---------- the buttons over the phone's keyboard

- (void)strip:(NSArray<NSString *> *)keys {
  self.keys = keys;
  if (!self.edit) return;
  self.edit.inputAccessoryView = [self buttons];
  [self.edit reloadInputViews];
}
- (void)button:(NSString *)s {
  if ([self.takes containsObject:s]) [self pressed:s held:0];
  else if (![self waits:s]) [self.edit insertText:s];
}
- (UIView *)buttons {
  if (!self.keys.count) return nil;
  UIInputView *v = [[UIInputView alloc] initWithFrame:CGRectMake(0, 0, 320, 48) inputViewStyle:UIInputViewStyleKeyboard];
  v.autoresizingMask = UIViewAutoresizingFlexibleWidth;
  UIScrollView *s = [[UIScrollView alloc] init];
  s.showsHorizontalScrollIndicator = NO;
  UIStackView *all = [[UIStackView alloc] init];
  all.spacing = 6;
  __weak LimenCanvas *me = self;
  for (NSString *key in self.keys) {
    const UiKey *k = ui_key_named(key);
    UIButtonConfiguration *c = UIButtonConfiguration.grayButtonConfiguration;
    c.contentInsets = NSDirectionalEdgeInsetsMake(0, 8, 0, 8);
    c.titleLineBreakMode = NSLineBreakByClipping;   // on one line
    c.baseForegroundColor = UIColor.labelColor;
    if (k && k->icon) {
      c.image = [UIImage systemImageNamed:@(k->icon)];
      c.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightMedium];
    } else c.attributedTitle = [[NSAttributedString alloc] initWithString:key attributes:@{ NSFontAttributeName: [UIFont systemFontOfSize:19] }];
    UIButton *b = [UIButton buttonWithConfiguration:c primaryAction:[UIAction actionWithHandler:^(UIAction *x) {
      [UIDevice.currentDevice playInputClick];
      [me button:key];
    }]];
    b.accessibilityLabel = key;
    [b.widthAnchor constraintGreaterThanOrEqualToConstant:40].active = YES;
    [b setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [all addArrangedSubview:b];
  }
  s.translatesAutoresizingMaskIntoConstraints = all.translatesAutoresizingMaskIntoConstraints = NO;
  [v addSubview:s];
  [s addSubview:all];
  UILayoutGuide *g = v.safeAreaLayoutGuide;
  [NSLayoutConstraint activateConstraints:@[
    [s.topAnchor constraintEqualToAnchor:v.topAnchor], [s.bottomAnchor constraintEqualToAnchor:v.bottomAnchor],
    [s.leadingAnchor constraintEqualToAnchor:g.leadingAnchor], [s.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
    [all.leadingAnchor constraintEqualToAnchor:s.contentLayoutGuide.leadingAnchor constant:8],
    [all.trailingAnchor constraintEqualToAnchor:s.contentLayoutGuide.trailingAnchor constant:-8],
    [all.topAnchor constraintEqualToAnchor:s.contentLayoutGuide.topAnchor constant:5],
    [all.bottomAnchor constraintEqualToAnchor:s.contentLayoutGuide.bottomAnchor constant:-5],
    [all.heightAnchor constraintEqualToAnchor:s.frameLayoutGuide.heightAnchor constant:-10]]];
  return v;
}
@end
static void ui_film_shown(int64_t id) {
  dispatch_async(dispatch_get_main_queue(), ^{
    for (LimenCanvas *c in ui_canvases) if ([c films:id in:c.sketch]) [c setNeedsDisplay];
  });
}

// ---------- widgets ----------

// A picture, or the words for it, which then give the size.
@interface LimenPicture : UIImageView
@property UILabel *words;
@end
@implementation LimenPicture
- (CGSize)intrinsicContentSize { return self.image ? super.intrinsicContentSize : CGSizeMake(UIViewNoIntrinsicMetric, UIViewNoIntrinsicMetric); }
@end

// A Check: its words, and a switch at the other end of the line.
@interface LimenCheck : UIView
@property UILabel *words;
@property UISwitch *on;
@end
@implementation LimenCheck
- (instancetype)initFor:(LimenUi *)u {
  self = [super init];
  self.words = [[UILabel alloc] init];
  self.words.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
  self.words.adjustsFontForContentSizeCategory = YES;
  self.words.numberOfLines = 0;
  self.words.isAccessibilityElement = NO;   // the switch says them
  [self.words setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
  self.on = [[UISwitch alloc] init];
  [self.on setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
  [self.on addTarget:u action:@selector(act:) forControlEvents:UIControlEventValueChanged];
  for (UIView *k in @[self.words, self.on]) {
    k.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:k];
    [k.centerYAnchor constraintEqualToAnchor:self.centerYAnchor].active = YES;
    [k.topAnchor constraintGreaterThanOrEqualToAnchor:self.topAnchor].active = YES;
    [k.bottomAnchor constraintLessThanOrEqualToAnchor:self.bottomAnchor].active = YES;
  }
  [NSLayoutConstraint activateConstraints:@[
    [self.heightAnchor constraintGreaterThanOrEqualToConstant:44],   // what a finger needs
    [self.words.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
    [self.on.leadingAnchor constraintEqualToAnchor:self.words.trailingAnchor constant:12],
    [self.on.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-2]]];
  return self;
}
@end

// The ground of a Group, with a line between each of its nodes and the next,
// and its title over it.
@interface LimenCard : UIView
@end
@implementation LimenCard
- (instancetype)init {
  self = [super init];
  self.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
  self.layer.cornerRadius = UI_ROUND;
  self.layer.cornerCurve = kCACornerCurveContinuous;
  self.clipsToBounds = YES;   // what it draws is square
  self.contentMode = UIViewContentModeRedraw;
  return self;
}
- (void)layoutSubviews { [super layoutSubviews]; [self setNeedsDisplay]; }
- (void)drawRect:(CGRect)dirty {
  [UIColor.separatorColor set];
  CGFloat was = -1, thin = 1 / MAX(self.traitCollection.displayScale, 1);
  for (UIView *k in [self.subviews sortedArrayUsingComparator:^(UIView *a, UIView *b) { return CGRectGetMinY(a.frame) < CGRectGetMinY(b.frame) ? NSOrderedAscending : NSOrderedDescending; }]) {
    if (was >= 0) UIRectFillUsingBlendMode(CGRectMake(UI_CARD_SIDE, round((was + CGRectGetMinY(k.frame)) / 2), self.bounds.size.width - UI_CARD_SIDE * 2, thin), kCGBlendModeNormal);
    was = CGRectGetMaxY(k.frame);
  }
}
@end
@interface LimenGroup : UIView
@property UILabel *title;
@property LimenCard *card;
@property NSLayoutConstraint *close;   // the card at the top, without a title
@end
@implementation LimenGroup
- (instancetype)init {
  self = [super init];
  self.title = [[UILabel alloc] init];
  self.title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
  self.title.adjustsFontForContentSizeCategory = YES;
  self.title.textColor = UIColor.secondaryLabelColor;
  self.title.accessibilityTraits |= UIAccessibilityTraitHeader;
  self.card = [[LimenCard alloc] init];
  for (UIView *k in @[self.title, self.card]) {
    k.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:k];
  }
  NSLayoutConstraint *apart = [self.card.topAnchor constraintEqualToAnchor:self.title.bottomAnchor constant:UI_NEAR];
  apart.priority = UILayoutPriorityRequired - 2;
  NSLayoutConstraint *none = [self.card.heightAnchor constraintEqualToConstant:0];
  none.priority = 5;   // with nothing in it
  self.close = [self.card.topAnchor constraintEqualToAnchor:self.topAnchor];
  [NSLayoutConstraint activateConstraints:@[
    [self.title.topAnchor constraintEqualToAnchor:self.topAnchor],
    [self.title.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:UI_CARD_SIDE],
    [self.title.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-UI_CARD_SIDE],
    [self.card.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
    [self.card.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
    [self.card.bottomAnchor constraintEqualToAnchor:self.bottomAnchor], apart, none]];
  [self named:@""];
  return self;
}
- (void)named:(NSString *)s {
  self.title.text = s;
  self.title.hidden = !s.length;
  self.close.active = !s.length;
}
@end

// A field: on a ground as round as the buttons beside it, or, in a Group,
// whose line is its ground, with none.
@interface LimenField : UITextField
@property (nonatomic) BOOL bare;
@end
@implementation LimenField
- (void)setBare:(BOOL)b {
  _bare = b;
  self.backgroundColor = b ? UIColor.clearColor : UIColor.secondarySystemGroupedBackgroundColor;
  self.layer.cornerRadius = b ? 0 : UI_ROUND;
  [self setNeedsLayout];
}
- (CGRect)room:(CGRect)r { return self.bare ? r : CGRectInset(r, UI_CARD_SIDE, 0); }
- (CGRect)textRectForBounds:(CGRect)b { return [super textRectForBounds:[self room:b]]; }
- (CGRect)editingRectForBounds:(CGRect)b { return [super editingRectForBounds:[self room:b]]; }
- (CGRect)clearButtonRectForBounds:(CGRect)b { return [super clearButtonRectForBounds:[self room:b]]; }
@end

// An editor. What is undone it keeps itself: UIKit makes one step of all that
// was typed and of what the program changed in between, and nothing it lets a
// program do ends that step. It keeps its steps in a manager of its own, and
// leaves alone the one that undoManager gives.
@interface LimenStep : NSObject
@property NSUInteger at;
@property NSString *gone, *come;   // what was there, and what is
@end
@implementation LimenStep
@end
@interface LimenEditor : UITextView
@property NSUndoManager *steps;
@property NSString *was;      // the text at the last step
@property LimenStep *typed;   // a step that what is typed next may join
@end
@implementation LimenEditor
- (NSUndoManager *)undoManager { return self.steps; }
- (void)start:(NSString *)s {
  if (!self.steps) {
    self.steps = [[NSUndoManager alloc] init];
    self.steps.groupsByEvent = NO;
  }
  [self.steps removeAllActions];
  self.was = [s copy];
  self.typed = nil;
}
- (void)put:(NSString *)s in:(NSRange)at {
  [self.textStorage replaceCharactersInRange:at withAttributedString:[[NSAttributedString alloc] initWithString:s attributes:self.typingAttributes]];
}
- (void)keep:(LimenStep *)k {
  [self.steps beginUndoGrouping];
  [self.steps registerUndoWithTarget:self handler:^(LimenEditor *t) { [t back:k]; }];
  [self.steps endUndoGrouping];
}
- (void)back:(LimenStep *)k {
  [self put:k.gone in:NSMakeRange(k.at, k.come.length)];
  self.selectedRange = NSMakeRange(k.at + k.gone.length, 0);
  LimenStep *again = [[LimenStep alloc] init];
  again.at = k.at;
  again.gone = k.come;
  again.come = k.gone;
  [self keep:again];
  self.was = [self.text copy];
  self.typed = nil;
  [self.delegate textViewDidChange:self];
}
// The text changed: that is a step, or more of one while a line is typed.
- (void)step:(BOOL)typed {
  NSRange with, gone = ui_differs(self.was, self.text, &with);
  if (!gone.length && !with.length) return;
  NSString *new = [self.text substringWithRange:with];
  LimenStep *k = self.typed;
  BOOL line = [new rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound;
  if (typed && k && !gone.length && !line && gone.location == k.at + k.come.length) k.come = [k.come stringByAppendingString:new];
  else {
    k = [[LimenStep alloc] init];
    k.at = gone.location;
    k.gone = [self.was substringWithRange:gone];
    k.come = new;
    [self keep:k];
    self.typed = typed ? k : nil;
  }
  self.was = [self.text copy];
}
@end
@implementation LimenUi
- (void)did:(int64_t)value text:(const char *)text {
  if (ui_applying) return;
  if (!strchr("bad", self.kind)) self.seq++;   // a click changes nothing
  ui_event(self.ident, self.seq, value, text);
}
- (void)act:(id)sender { [self did:self.kind == 'k' ? ((UISwitch *)sender).on : 0 text:""]; }
- (void)typed:(UITextField *)f { [self did:0 text:f.text.UTF8String ?: ""]; }
// Return in a field, while the button it presses may show as not for use:
// what was just typed may change that, so the program says
- (BOOL)textFieldShouldReturn:(UITextField *)f {
  LimenWin *w = ui_win_of(f);
  if (w) ui_event(-3, 0, w.ident, "");
  return NO;
}
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return (NSInteger)self.rows.count; }
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)i {
  UITableViewCell *v = [t dequeueReusableCellWithIdentifier:@"row" forIndexPath:i];
  // its text alone, or an icon, a title and a note, which without an icon is
  // under the title
  NSString *s = self.rows[(NSUInteger)i.row];
  NSArray<NSString *> *p = [s componentsSeparatedByString:@"\x1f"];
  if (p.count != 3) p = @[@"", s, @""];
  UIListContentConfiguration *c = p[0].length ? UIListContentConfiguration.valueCellConfiguration : UIListContentConfiguration.subtitleCellConfiguration;
  c.text = ui_flat(p[1]);
  c.textProperties.numberOfLines = 1;
  c.secondaryText = p[2].length ? p[2] : nil;
  c.secondaryTextProperties.numberOfLines = 1;
  c.secondaryTextProperties.color = UIColor.secondaryLabelColor;
  if (p[0].length) {
    c.image = ui_icon(p[0]);
    c.imageProperties.tintColor = UIColor.secondaryLabelColor;
    c.imageProperties.reservedLayoutSize = CGSizeMake(24, 0);
  }
  // a list's own margin is none on an iPhone
  c.axesPreservingSuperviewLayoutMargins = UIAxisNeither;
  NSDirectionalEdgeInsets m = c.directionalLayoutMargins;
  m.leading = m.trailing = UI_CARD_SIDE;
  c.directionalLayoutMargins = m;
  v.contentConfiguration = c;
  v.backgroundColor = UIColor.clearColor;   // the list has one
  return v;
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)i { [self did:i.row text:""]; }
// What is beside a line that is drawn aside.
- (UISwipeActionsConfiguration *)beside:(NSIndexPath *)i what:(const char *)what {
  if (![self.asks containsString:@"s"] || !((UITableView *)self.inner).allowsSelection || (NSUInteger)i.row >= self.rows.count) return nil;
  NSString *title = self.rows[(NSUInteger)i.row];
  int n;
  char **f = ui_ask(self.ident, i.row, what, title.UTF8String, &n);
  NSMutableArray *all = [NSMutableArray array];
  int64_t whom = self.ident, row = i.row;
  for (int k = 0; k + 3 < n; k += 4) {
    NSString *icon = ui_string(f[k], strlen(f[k])), *says = ui_string(f[k + 1], strlen(f[k + 1]));
    // (one that destroys would take the line away itself: that is the program's to do)
    UIContextualAction *a = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:says handler:^(UIContextualAction *x, UIView *v, void (^done)(BOOL)) {
      ui_took(whom, what, row, title.UTF8String, k / 4, says.UTF8String);
      done(YES);
    }];
    a.image = ui_icon(icon);
    a.image.accessibilityLabel = says;
    UiMark m = { 0 };
    if (sscanf(f[k + 2], "%d %lf", &m.color, &m.much) == 2) a.backgroundColor = sketch_color(&m);
    [all addObject:a];
  }
  ui_asked_free(f);
  return all.count ? [UISwipeActionsConfiguration configurationWithActions:all] : nil;
}
- (UISwipeActionsConfiguration *)tableView:(UITableView *)t trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)i { return [self beside:i what:"e"]; }
- (UISwipeActionsConfiguration *)tableView:(UITableView *)t leadingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)i { return [self beside:i what:"b"]; }
// The menu of a line of the list, or of the widget, which the program says as
// it is held; one that has none stands for what it is in.
- (UIContextMenuConfiguration *)menuOf:(NSInteger)row {
  if (row >= 0 && (NSUInteger)row < self.rows.count && [self.asks containsString:@"r"]) {
    UIContextMenuConfiguration *c = [self lines:row title:self.rows[(NSUInteger)row]];
    if (c) return c;
  }
  for (LimenUi *u = self; u; u = u.box) if ([u.asks containsString:@"m"]) {
    UIContextMenuConfiguration *c = [u lines:-1 title:@""];
    if (c) return c;
  }
  return nil;
}
- (UIContextMenuConfiguration *)lines:(NSInteger)row title:(NSString *)title {
  int n;
  const char *what = row < 0 ? "m" : "r";
  char **f = ui_ask(self.ident, row, what, title.UTF8String, &n);
  if (!f) return nil;
  NSMutableArray<NSString *> *all = [NSMutableArray array];
  for (int i = 0; i < n; i++) [all addObject:ui_string(f[i], strlen(f[i]))];
  ui_asked_free(f);
  int64_t whom = self.ident;
  return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^(NSArray<UIMenuElement *> *had) {
    NSUInteger i = 0;
    return [UIMenu menuWithChildren:ui_menu(all, &i, ^(NSUInteger k, NSString *says) { ui_took(whom, what, row, title.UTF8String, (int)k, says.UTF8String); })];
  }];
}
- (UIContextMenuConfiguration *)tableView:(UITableView *)t contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)i point:(CGPoint)p { return [self menuOf:i.row]; }
- (UIContextMenuConfiguration *)contextMenuInteraction:(UIContextMenuInteraction *)m configurationForMenuAtLocation:(CGPoint)p { return [self menuOf:-1]; }
// An editor's text or what is selected in it changed: said once for the two,
// a moment later, and of what an input method is at once that is done.
- (void)textViewDidChange:(UITextView *)t {
  if (self.kind != 'e') return;
  if (!t.markedTextRange) [(LimenEditor *)t step:YES];
  [self wrote];
  if (!ui_applying) self.typed = self.seq;
}
- (void)textViewDidChangeSelection:(UITextView *)t { [self wrote]; }
// The buttons beside a selection are in the menu that iOS shows there.
- (UIMenu *)textView:(UITextView *)t editMenuForTextInRange:(NSRange)r suggestedActions:(NSArray<UIMenuElement *> *)had API_AVAILABLE(ios(16.0)) {
  LimenWin *w = ui_win_of(t);
  if (self.kind != 'e' || !r.length || w.marks.count < 4) return nil;
  NSMutableArray<UIMenuElement *> *all = [NSMutableArray array];
  int win = w.ident;
  for (NSUInteger i = 0; i * 4 + 3 < w.marks.count; i++) {
    NSString *text = w.marks[i * 4 + 2], *how = w.marks[i * 4 + 3];
    if ([w.marks[i * 4] isEqual:@"-"]) continue;
    UIAction *x = [UIAction actionWithTitle:text image:ui_icon(w.marks[i * 4 + 1]) identifier:nil handler:^(UIAction *a) { ui_event(-10, win, (int64_t)i, text.UTF8String); }];
    if ([how containsString:@"t"]) x.state = UIMenuElementStateOn;
    if (![how containsString:@"u"]) x.attributes = UIMenuElementAttributesDisabled;
    [all addObject:x];
  }
  UIMenu *format = [UIMenu menuWithTitle:@"Format" children:all];
  return [UIMenu menuWithChildren:[had arrayByAddingObject:format]];
}
- (void)wrote {
  if (ui_applying || self.kind != 'e') return;
  self.seq++;   // what the program says from before this is late
  if (self.telling) return;
  self.telling = YES;
  __weak LimenUi *me = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    LimenUi *u = me;
    UITextView *t = (UITextView *)u.inner;
    if (!u.telling) return;
    u.telling = NO;
    if (t.markedTextRange) return;
    ui_wrote(u.ident, u.seq, u.texts, [t.text copy], t.selectedRange);
    if (u.bare) ui_event(-23, u.ident, 0, "");
    u.bare = NO;
  });
}
@end

// The choices of a Choice, with a tick at the one it is at.
static void ui_choices(LimenUi *u) {
  UIButton *b = (UIButton *)u.inner;
  NSMutableArray<UIAction *> *all = [NSMutableArray array];
  __weak LimenUi *weak = u;
  [u.rows enumerateObjectsUsingBlock:^(NSString *s, NSUInteger i, BOOL *stop) {
    UIAction *a = [UIAction actionWithTitle:s image:nil identifier:nil handler:^(UIAction *x) {
      LimenUi *v = weak;
      if (!v || v.value == (NSInteger)i) return;
      v.value = (NSInteger)i;
      ui_choices(v);
      [v did:(int64_t)i text:""];
    }];
    a.state = (NSInteger)i == u.value ? UIMenuElementStateOn : UIMenuElementStateOff;
    [all addObject:a];
  }];
  b.menu = [UIMenu menuWithChildren:all];
  UIButtonConfiguration *c = b.configuration;
  c.title = u.value >= 0 && u.value < (NSInteger)u.rows.count ? u.rows[(NSUInteger)u.value] : @"";
  b.configuration = c;
}
// The text of an editor, of which only what differs changes, so that the rest
// stays where it is and the change can be undone, and what is selected: f as
// for K.
static void ui_write(LimenUi *u, NSArray<NSString *> *f, BOOL late) {
  if (late && !u.fresh) return;
  LimenEditor *t = (LimenEditor *)u.inner;
  NSString *new = f[7];
  BOOL changed = u.fresh || ![t.text isEqual:new];
  if (u.fresh) {
    u.fresh = u.telling = NO;
    t.text = new;
    [t start:new];
    t.contentOffset = CGPointZero;
  } else if (changed) {
    NSRange with, gone = ui_differs(t.text, new, &with);
    [t put:[new substringWithRange:with] in:gone];
    [t step:NO];
  }
  NSUInteger a = ui_units(new, f[4].integerValue), b = ui_units(new, f[5].integerValue);
  NSRange at = NSMakeRange(MIN(a, b), MAX(a, b) - MIN(a, b));
  if (!NSEqualRanges(t.selectedRange, at)) t.selectedRange = at;
  if (changed) [t scrollRangeToVisible:at];
}
// A button's shape, which a new configuration does not have.
static void ui_capsule(UIButton *b) {
  UIButtonConfiguration *c = b.configuration;
  c.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
  c.titleLineBreakMode = NSLineBreakByTruncatingTail;
  b.configuration = c;
}
// The colours of an editor's text, "FROM TO COLOUR MUCH " for each part, in
// bytes. Only what is in another than it should be is touched. They are no
// change of the text, so there is nothing to undo.
static void ui_tint(LimenUi *u, const char *s, BOOL late) {
  UITextView *t = (UITextView *)u.inner;
  // once what is being written is done they are asked for again, or at once
  if (t.markedTextRange) { u.bare = YES; return; }
  if (late) { ui_event(-23, u.ident, 0, ""); return; }
  NSTextStorage *all = t.textStorage;
  NSString *text = all.string;
  NSUInteger i = 0, n = text.length;
  long long at = 0;
  UIColor *plain = ui_ink(UI_PLAIN, UIColor.labelColor);
  UiPage g = ui_page(s);
  [all beginEditing];
  for (int next = 0; i < n; next++) {
    long long part[2] = { LLONG_MAX, LLONG_MAX };
    UiMark m = { 0 };
    if (next < g.looks) {
      part[0] = g.look[next].from;
      part[1] = g.look[next].to;
      m = g.look[next].ink;
    }
    for (int k = 0; k < 2; k++) {
      NSUInteger from = i;
      while (i < n && at < part[k]) {
        unichar c = [text characterAtIndex:i];
        BOOL pair = CFStringIsSurrogateHighCharacter(c) && i + 1 < n;
        at += c < 0x80 ? 1 : c < 0x800 ? 2 : pair ? 4 : 3;
        i += pair ? 2 : 1;
      }
      if (i == from) continue;
      UIColor *want = k ? sketch_color(&m) : plain;
      NSRange in = NSMakeRange(from, i - from), had;
      for (NSUInteger j = from; j < i; j = NSMaxRange(had)) {
        UIColor *is = [all attribute:NSForegroundColorAttributeName atIndex:j longestEffectiveRange:&had inRange:in];
        if (![is isEqual:want]) [all addAttribute:NSForegroundColorAttributeName value:want range:had];
      }
    }
  }
  [all endEditing];
  ui_page_free(&g);
}
static void ui_new(int ident, char kind) {
  LimenUi *u = [[LimenUi alloc] init];
  u.ident = ident;
  u.kind = kind;
  u.kids = [NSMutableArray array];
  u.place = [NSMutableArray array];
  UIView *x;
  switch (kind) {
    case 'c': case 'r': x = [[UIView alloc] init]; break;
    case 's': {
      UIScrollView *s = [[UIScrollView alloc] init];
      UIView *page = [[UIView alloc] init];
      page.translatesAutoresizingMaskIntoConstraints = NO;
      s.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
      [s addSubview:page];
      UILayoutGuide *all = s.contentLayoutGuide;
      [NSLayoutConstraint activateConstraints:@[
        [page.topAnchor constraintEqualToAnchor:all.topAnchor],
        [page.bottomAnchor constraintEqualToAnchor:all.bottomAnchor],
        [page.leadingAnchor constraintEqualToAnchor:all.leadingAnchor],
        [page.trailingAnchor constraintEqualToAnchor:all.trailingAnchor],
        [page.widthAnchor constraintEqualToAnchor:s.frameLayoutGuide.widthAnchor],
        [s.heightAnchor constraintGreaterThanOrEqualToConstant:60]]];
      // as tall as what it holds, while there is room
      u.whole = [s.heightAnchor constraintEqualToAnchor:page.heightAnchor];
      u.whole.priority = UILayoutPriorityDefaultLow;
      u.whole.active = YES;
      u.inner = page;
      x = s;
      break;
    }
    case 'g': {
      LimenGroup *g = [[LimenGroup alloc] init];
      u.inner = g.card;
      x = g;
      break;
    }
    case 'h': case 'l': case 'n': {
      UILabel *l = [[UILabel alloc] init];
      l.numberOfLines = 0;
      l.font = [UIFont preferredFontForTextStyle:kind == 'n' ? UIFontTextStyleFootnote : UIFontTextStyleBody];
      if (kind == 'n') l.textColor = UIColor.secondaryLabelColor;
      if (kind == 'h') l.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleTitle2] scaledFontForFont:[UIFont boldSystemFontOfSize:22]];
      l.adjustsFontForContentSizeCategory = YES;
      if (kind == 'h') l.accessibilityTraits |= UIAccessibilityTraitHeader;
      x = l;
      break;
    }
    case 't': {
      UITextView *t = [[UITextView alloc] init];
      t.editable = NO;
      t.font = ui_fixed(13, 0);
      t.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
      t.textContainerInset = UIEdgeInsetsMake(14, UI_CARD_SIDE - 5, 14, UI_CARD_SIDE - 5);   // the container has 5 of its own
      t.layer.cornerRadius = UI_ROUND;
      [t.heightAnchor constraintGreaterThanOrEqualToConstant:120].active = YES;
      x = t;
      break;
    }
    case 'e': {
      LimenEditor *t = [[LimenEditor alloc] init];
      [t start:@""];
      t.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:ui_fixed(15, 0)];
      t.adjustsFontForContentSizeCategory = YES;
      t.backgroundColor = UIColor.clearColor;   // it is the page (ui_show)
      t.textContainerInset = UIEdgeInsetsMake(12, UI_CARD_SIDE - 5, 12, UI_CARD_SIDE - 5);
      t.alwaysBounceVertical = YES;
      t.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
      // it writes what is typed: no curly quotes in code
      t.smartQuotesType = UITextSmartQuotesTypeNo;
      t.smartDashesType = UITextSmartDashesTypeNo;
      t.delegate = u;
      [t.heightAnchor constraintGreaterThanOrEqualToConstant:120].active = YES;
      x = t;
      break;
    }
    case 'a': case 'b': case 'o': {
      UIButton *b = [UIButton buttonWithConfiguration:kind == 'a' ? UIButtonConfiguration.plainButtonConfiguration : UIButtonConfiguration.grayButtonConfiguration primaryAction:nil];
      ui_capsule(b);
      if (kind == 'o') {
        u.rows = [NSMutableArray array];
        u.value = -1;
        UIButtonConfiguration *c = b.configuration;
        c.indicator = UIButtonConfigurationIndicatorPopup;
        b.configuration = c;
        b.showsMenuAsPrimaryAction = YES;
      } else [b addTarget:u action:@selector(act:) forControlEvents:UIControlEventPrimaryActionTriggered];
      if (kind == 'a') {
        b.tintColor = UIColor.secondaryLabelColor;
        [b.widthAnchor constraintGreaterThanOrEqualToConstant:UI_LINE].active = YES;
      }
      [b.heightAnchor constraintGreaterThanOrEqualToConstant:UI_LINE].active = YES;
      x = b;
      break;
    }
    case 'k': {
      LimenCheck *k = [[LimenCheck alloc] initFor:u];
      u.inner = k.on;
      x = k;
      break;
    }
    case 'f': {
      LimenField *f = [[LimenField alloc] init];
      f.bare = NO;
      [f.heightAnchor constraintGreaterThanOrEqualToConstant:UI_LINE].active = YES;
      f.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
      f.adjustsFontForContentSizeCategory = YES;
      f.clearButtonMode = UITextFieldViewModeWhileEditing;
      f.returnKeyType = UIReturnKeyDone;
      f.delegate = u;
      [f addTarget:u action:@selector(typed:) forControlEvents:UIControlEventEditingChanged];
      [f.widthAnchor constraintGreaterThanOrEqualToConstant:80].active = YES;
      x = f;
      break;
    }
    case 'i': {
      LimenPicture *v = [[LimenPicture alloc] init];
      v.contentMode = UIViewContentModeScaleAspectFit;
      v.isAccessibilityElement = YES;
      v.accessibilityTraits = UIAccessibilityTraitImage;
      x = v;
      break;
    }
    case 'd': {
      LimenSketch *v = [[LimenSketch alloc] init];
      v.of = u;
      v.opaque = NO;
      v.contentMode = UIViewContentModeRedraw;
      v.isAccessibilityElement = YES;
      v.accessibilityTraits = UIAccessibilityTraitImage;
      [v addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:v action:@selector(tapped:)]];
      x = v;
      break;
    }
    case 'v': {
      LimenCanvas *v = [[LimenCanvas alloc] init];
      v->board.id = ident;
      v.of = u;
      v.opaque = NO;
      v.contentMode = UIViewContentModeRedraw;
      v.isAccessibilityElement = YES;
      [v.heightAnchor constraintGreaterThanOrEqualToConstant:80].active = YES;
      x = v;
      break;
    }
    case 'p': x = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault]; break;
    default: {   // 'w'
      UITableView *t = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
      [t registerClass:UITableViewCell.class forCellReuseIdentifier:@"row"];
      t.separatorInset = UIEdgeInsetsMake(0, UI_CARD_SIDE, 0, UI_CARD_SIDE);
      u.rows = [NSMutableArray array];
      t.dataSource = u;
      t.delegate = u;
      t.layer.cornerRadius = UI_ROUND;
      t.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
      [t.heightAnchor constraintGreaterThanOrEqualToConstant:160].active = YES;   // three lines, which are taller than UI_LINE in larger text
      x = t;
    }
  }
  x.translatesAutoresizingMaskIntoConstraints = NO;
  u.outer = x;
  if (!u.inner) u.inner = x;
  // only a widget that says so takes the space left
  if (strchr("abkoidlhnfp", kind)) [x setContentHuggingPriority:UILayoutPriorityRequired - 1 forAxis:UILayoutConstraintAxisVertical];
  if (strchr("lhnk", kind)) [x setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
  // a picture gives way to the page's width, before a label does; in height
  // the page scrolls first (ui_show)
  if (strchr("id", kind)) {
    [x setContentCompressionResistancePriority:UILayoutPriorityDefaultLow - 10 forAxis:UILayoutConstraintAxisHorizontal];
    [x setContentCompressionResistancePriority:UILayoutPriorityDefaultLow + 20 forAxis:UILayoutConstraintAxisVertical];
  }
  ui_all[@(ident)] = u;
}
static LimenUi *ui_get(NSString *ident) { return ui_all[@(ident.intValue)]; }

// How a picture's height goes with its width: as in the picture, though one
// that grows is only as tall as that at most, or, growing downwards, as tall
// as its place, and the picture is in the middle.
static void ui_shape(LimenUi *u) {
  UIView *v = u.inner;
  CGSize z = CGSizeZero;
  if (u.kind == 'd') {
    LimenSketch *k = (LimenSketch *)v;
    k.grows = u.grow;
    if (k.sketch) z = CGSizeMake(k.sketch->width, k.sketch->height);
    [k setNeedsDisplay];
  } else if (((UIImageView *)v).image) z = ((UIImageView *)v).image.size;
  BOOL down = u.grow && u.box && u.box.kind != 'r';
  u.whole.active = NO;
  u.whole = nil;
  [v setContentHuggingPriority:down ? 1 : UILayoutPriorityRequired - 1 forAxis:UILayoutConstraintAxisVertical];
  if (down || z.width <= 0) return;
  u.whole = u.grow ? [v.heightAnchor constraintLessThanOrEqualToAnchor:v.widthAnchor multiplier:z.height / z.width]
                   : [v.heightAnchor constraintEqualToAnchor:v.widthAnchor multiplier:z.height / z.width];
  u.whole.priority = UILayoutPriorityRequired - 1;
  u.whole.active = YES;
}
// Whether it fills the window to its edges: there is an editor in it, beside or
// above other things, or a canvas above them.
static BOOL ui_writes(LimenUi *u) {
  if (u.kind == 'e' || (u.kind == 'c' && u.kids.firstObject.kind == 'v')) return YES;
  if (u.kind == 'c' || u.kind == 'r') for (LimenUi *k in u.kids) if (ui_writes(k)) return YES;
  return NO;
}
// Where a container's children stand, said again after each change of them:
// one after the other, by limen_ui_look.h, and those that grow share alike
// what the rest leave.
static void ui_arrange(LimenUi *box) {
  [NSLayoutConstraint deactivateConstraints:box.place];
  [box.place removeAllObjects];
  UIView *in = box.inner, *last = nil;
  NSMutableArray<NSLayoutConstraint *> *cs = box.place;
  if (box.kind == 's') {
    for (LimenUi *k in box.kids) [cs addObjectsFromArray:@[
      [k.outer.topAnchor constraintEqualToAnchor:in.topAnchor],
      [k.outer.bottomAnchor constraintEqualToAnchor:in.bottomAnchor],
      [k.outer.leadingAnchor constraintEqualToAnchor:in.leadingAnchor],
      [k.outer.trailingAnchor constraintEqualToAnchor:in.trailingAnchor]]];
    [NSLayoutConstraint activateConstraints:cs];
    return;
  }
  BOOL row = box.kind == 'r', card = box.kind == 'g', wide = box.kind == 'c' && ui_writes(box);
  CGFloat gap = row ? UI_NEAR : card ? UI_CARD_LINE * 2 : UI_GAP, foot = card ? UI_CARD_LINE : 0;
  if (card) [in setNeedsLayout];
  LimenUi *grown = nil;
  for (LimenUi *k in box.kids) {
    UIView *v = k.outer;
    BOOL picture = k.kind == 'i' || k.kind == 'd', small = strchr("abo", k.kind) || picture, line = small || strchr("lhnfpk", k.kind);
    // one that grows does not hold on to its own size
    BOOL fills = k.grow && (row || picture);
    if (small || k.grow) [v setContentHuggingPriority:fills ? 1 : UILayoutPriorityRequired - 1 forAxis:UILayoutConstraintAxisHorizontal];
    if (picture) ui_shape(k);
    // nor does a Scroll that grows downwards ask for the height of what it holds
    if (k.kind == 's') k.whole.active = row || !k.grow;
    if (row) {
      [cs addObject:last ? [v.leadingAnchor constraintEqualToAnchor:last.trailingAnchor constant:gap] : [v.leadingAnchor constraintEqualToAnchor:in.leadingAnchor]];
      if (line) {
        [cs addObject:[v.centerYAnchor constraintEqualToAnchor:in.centerYAnchor]];
        [cs addObject:[v.topAnchor constraintGreaterThanOrEqualToAnchor:in.topAnchor]];
      } else {
        [cs addObject:[v.topAnchor constraintEqualToAnchor:in.topAnchor]];
        [cs addObject:[v.bottomAnchor constraintEqualToAnchor:in.bottomAnchor]];
      }
      if (k.grow && grown) [cs addObject:[v.widthAnchor constraintEqualToAnchor:grown.outer.widthAnchor]];
    } else {
      // what is over or under one that goes to the edges keeps off them
      BOOL off = wide && k.kind != 'v' && !ui_writes(k);
      CGFloat side = card ? UI_CARD_SIDE : off ? UI_CARD_SIDE : 0;
      if (!card) foot = off ? 10 : 0;
      [cs addObject:last ? [v.topAnchor constraintEqualToAnchor:last.bottomAnchor constant:gap] : [v.topAnchor constraintEqualToAnchor:in.topAnchor constant:foot]];
      [cs addObject:[v.leadingAnchor constraintEqualToAnchor:in.leadingAnchor constant:side]];
      [cs addObject:small && !fills ? [v.trailingAnchor constraintLessThanOrEqualToAnchor:in.trailingAnchor constant:-side] : [v.trailingAnchor constraintEqualToAnchor:in.trailingAnchor constant:-side]];
      if (card && strchr("lnr", k.kind)) [cs addObject:[v.heightAnchor constraintGreaterThanOrEqualToConstant:UI_LINE]];
      if (k.grow && grown) [cs addObject:[v.heightAnchor constraintEqualToAnchor:grown.outer.heightAnchor]];
    }
    // the rest keep to what they need, though not at the price of the page
    if (!k.grow) {
      NSLayoutConstraint *least = row ? [v.widthAnchor constraintEqualToConstant:0] : [v.heightAnchor constraintEqualToConstant:0];
      least.priority = 20;
      [cs addObject:least];
    }
    if (k.grow && !grown) grown = k;
    last = v;
  }
  if (last) {
    NSLayoutConstraint *end = row ? [last.trailingAnchor constraintEqualToAnchor:in.trailingAnchor] : [last.bottomAnchor constraintEqualToAnchor:in.bottomAnchor constant:-foot];
    // with nothing to take it, the space left is after the last
    if (!grown) {
      [cs addObject:row ? [last.trailingAnchor constraintLessThanOrEqualToAnchor:in.trailingAnchor] : [last.bottomAnchor constraintLessThanOrEqualToAnchor:in.bottomAnchor constant:-foot]];
      end.priority = 10;   // below `least`: a Row before it does not take that space
    }
    [cs addObject:end];
  }
  [NSLayoutConstraint activateConstraints:cs];
}
static void ui_forget(LimenUi *u) {
  for (LimenUi *k in u.kids) ui_forget(k);
  [ui_all removeObjectForKey:@(u.ident)];
}
static void ui_draw(LimenUi *u, const char *data, size_t len) {
  LimenSketch *v = (LimenSketch *)u.inner;
  double w = v.sketch ? v.sketch->width : 0, h = v.sketch ? v.sketch->height : 0;
  ui_sketch_free(v.sketch);
  v.sketch = ui_sketch(data, len);
  [v setNeedsDisplay];
  if (v.sketch->width == w && v.sketch->height == h) return;
  [v invalidateIntrinsicContentSize];
  if (u.box) ui_arrange(u.box); else ui_shape(u);
}
// A file's bytes, or the words for it when they are not a picture.
static void ui_picture(LimenUi *u, const char *data, size_t len) {
  LimenPicture *v = (LimenPicture *)u.inner;
  v.image = len ? [UIImage imageWithData:[NSData dataWithBytes:data length:len]] : nil;   // a pixel is a point
  ui_shape(u);
  [v.words removeFromSuperview];
  v.words = nil;
  if (v.image) return;
  UILabel *l = v.words = [[UILabel alloc] init];
  l.numberOfLines = 0;
  l.text = v.accessibilityLabel;
  l.translatesAutoresizingMaskIntoConstraints = NO;
  [v addSubview:l];
  [NSLayoutConstraint activateConstraints:@[
    [l.topAnchor constraintEqualToAnchor:v.topAnchor],
    [l.bottomAnchor constraintEqualToAnchor:v.bottomAnchor],
    [l.leadingAnchor constraintEqualToAnchor:v.leadingAnchor],
    [l.trailingAnchor constraintEqualToAnchor:v.trailingAnchor]]];
}
static void ui_text(LimenUi *u, NSString *s, BOOL more) {
  switch (u.kind) {
    case 'b': {
      UIButtonConfiguration *c = ((UIButton *)u.inner).configuration;
      c.title = s;
      ((UIButton *)u.inner).configuration = c;
      break;
    }
    case 'k': ((LimenCheck *)u.outer).words.text = u.inner.accessibilityLabel = s; break;
    case 'f': {
      UITextField *f = (UITextField *)u.inner;
      if ([f.text isEqual:s]) break;
      // the cursor stays where it is
      NSInteger at = [f offsetFromPosition:f.beginningOfDocument toPosition:f.selectedTextRange.end ?: f.beginningOfDocument];
      f.text = s;
      UITextPosition *p = [f positionFromPosition:f.beginningOfDocument offset:MIN(at, (NSInteger)s.length)];
      if (f.editing && p) f.selectedTextRange = [f textRangeFromPosition:p toPosition:p];
      break;
    }
    case 't': {
      // it stays at its end as it grows, unless the user has scrolled up
      UITextView *t = (UITextView *)u.inner;
      BOOL end = t.contentOffset.y + t.bounds.size.height >= t.contentSize.height - 24;
      if (more) [t.textStorage appendAttributedString:[[NSAttributedString alloc] initWithString:s attributes:@{ NSFontAttributeName: t.font, NSForegroundColorAttributeName: UIColor.labelColor }]];
      else {
        t.text = s;
        t.textColor = UIColor.labelColor;
      }
      if (end) [t scrollRangeToVisible:NSMakeRange(t.textStorage.length, 0)];
      break;
    }
    case 'g': [(LimenGroup *)u.outer named:s]; break;
    case 'h': case 'l': case 'n': ((UILabel *)u.inner).text = s; break;
    case 'i': ((LimenPicture *)u.inner).words.text = s;   // fallthrough
    case 'a': case 'd': case 'e': case 'v': u.inner.accessibilityLabel = s; break;
  }
}
static void ui_value(LimenUi *u, NSInteger v) {
  switch (u.kind) {
    case 'b': {   // the one Return presses stands out
      UIButton *b = (UIButton *)u.inner;
      UIButtonConfiguration *c = v ? UIButtonConfiguration.filledButtonConfiguration : UIButtonConfiguration.grayButtonConfiguration;
      c.title = b.configuration.title;
      b.configuration = c;
      ui_capsule(b);
      break;
    }
    case 'd': ((LimenSketch *)u.inner).hears = v != 0; break;
    case 'k': [(UISwitch *)u.inner setOn:v != 0 animated:u.inner.window != nil]; break;
    case 'o': u.value = v; ui_choices(u); break;
    case 'p': ((UIProgressView *)u.inner).progress = (float)v / 1000; break;
    case 'w': {
      UITableView *t = (UITableView *)u.inner;
      NSIndexPath *was = t.indexPathForSelectedRow;
      if (v < 0 || v >= (NSInteger)u.rows.count) { if (was) [t deselectRowAtIndexPath:was animated:NO]; }
      else if (!was || was.row != v) [t selectRowAtIndexPath:[NSIndexPath indexPathForRow:v inSection:0] animated:NO scrollPosition:UITableViewScrollPositionNone];
      break;
    }
  }
}
static void ui_rows(LimenUi *u, NSUInteger at, NSUInteger gone, NSArray<NSString *> *new) {
  [u.rows replaceObjectsInRange:NSMakeRange(at, gone) withObjectsFromArray:new];
  if (u.kind == 'o') { ui_choices(u); return; }
  UITableView *t = (UITableView *)u.inner;
  if (!t.window) { [t reloadData]; return; }
  NSMutableArray<NSIndexPath *> *out = [NSMutableArray array], *in = [NSMutableArray array];
  for (NSUInteger i = 0; i < gone; i++) [out addObject:[NSIndexPath indexPathForRow:(NSInteger)(at + i) inSection:0]];
  for (NSUInteger i = 0; i < new.count; i++) [in addObject:[NSIndexPath indexPathForRow:(NSInteger)(at + i) inSection:0]];
  [UIView performWithoutAnimation:^{
    [t performBatchUpdates:^{
      [t deleteRowsAtIndexPaths:out withRowAnimation:UITableViewRowAnimationNone];
      [t insertRowsAtIndexPaths:in withRowAnimation:UITableViewRowAnimationNone];
    } completion:nil];
  }];
}
// what a container is not for use, nothing in it is; and what it is in, which
// this is asked again for, decides a field's ground
static void ui_usable(LimenUi *u) {
  BOOL yes = YES;
  BOOL card = NO;
  for (LimenUi *b = u; b; b = b.box) {
    yes = yes && !b.off;
    card = card || b.kind == 'g';
  }
  if (u.kind == 'f' && ((LimenField *)u.inner).bare != card) ((LimenField *)u.inner).bare = card;
  if ([u.inner isKindOfClass:UIControl.class]) ((UIControl *)u.inner).enabled = yes;
  if (u.kind == 'k') ((LimenCheck *)u.outer).words.enabled = yes;
  if (u.kind == 'w') ((UITableView *)u.inner).allowsSelection = yes;
  if (u.kind == 'd') ((LimenSketch *)u.inner).off = !yes;
  if (u.kind == 'v') ((LimenCanvas *)u.inner).off = !yes;
  if (u.kind == 'e') ((UITextView *)u.inner).editable = yes;
  if (strchr("devw", u.kind)) u.inner.alpha = yes ? 1 : 0.5;
  for (LimenUi *k in u.kids) ui_usable(k);
}

// ---------- menus and the toolbar ----------

// The lines from *i on, to the end of the menu they are in. A line between
// others starts a group, which iOS sets apart as a menu shown in place.
static NSArray<UIMenuElement *> *ui_menu(NSArray<NSString *> *f, NSUInteger *i, UiTook took) {
  NSMutableArray<UIMenuElement *> *all = [NSMutableArray array], *group = [NSMutableArray array];
  for (; *i * 4 + 3 < f.count; (*i)++) {
    NSString *kind = f[*i * 4], *text = f[*i * 4 + 1], *state = f[*i * 4 + 3];
    if ([kind isEqual:@">"]) break;
    if ([kind isEqual:@"-"]) {
      if (group.count) [all addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:group]];
      group = [NSMutableArray array];
      continue;
    }
    if ([kind isEqual:@"<"]) {
      (*i)++;
      [group addObject:[UIMenu menuWithTitle:text children:ui_menu(f, i, took)]];
      continue;
    }
    NSUInteger nth = *i;
    UIAction *a = [UIAction actionWithTitle:text image:nil identifier:nil handler:^(UIAction *x) { took(nth, text); }];
    if (![state containsString:@"u"]) a.attributes = UIMenuElementAttributesDisabled;
    if ([state containsString:@"t"]) a.state = UIMenuElementStateOn;
    [group addObject:a];
  }
  if (!all.count) return group;
  if (group.count) [all addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:group]];
  return all;
}
// The bar at the top of the screen that has the page.
static void ui_top(LimenWin *w) {
  if (!w.root) return;
  UINavigationItem *top = ui_front(w).navigationItem;
  NSMutableArray<UIBarButtonItem *> *all = [NSMutableArray array];
  int win = w.ident;
  for (NSUInteger i = 0; i * 4 + 3 < w.tools.count; i++) {
    if ([w.tools[i * 4] isEqual:@"p"]) continue;   // the title says it
    if ([w.tools[i * 4] isEqual:@"f"]) continue;   // ui_search
    if ([w.tools[i * 4] isEqual:@"o"]) {   // the menus have them
      for (int in = 1; in && ++i * 4 + 3 < w.tools.count;) if ([w.tools[i * 4] isEqual:@"<"]) in++; else if ([w.tools[i * 4] isEqual:@">"]) in--;
      continue;
    }
    if ([w.tools[i * 4] isEqual:@"-"]) { [all addObject:[UIBarButtonItem fixedSpaceItemOfWidth:0]]; continue; }
    NSString *text = w.tools[i * 4 + 2];
    UIBarButtonItem *b = [[UIBarButtonItem alloc] initWithPrimaryAction:[UIAction actionWithTitle:text image:ui_icon(w.tools[i * 4 + 1]) identifier:nil handler:^(UIAction *x) { ui_event(-5, win, (int64_t)i, text.UTF8String); }]];
    b.accessibilityLabel = text;
    b.selected = [w.tools[i * 4 + 3] containsString:@"t"];   // the one of a group that is on
    b.enabled = [w.tools[i * 4 + 3] containsString:@"u"];
    b.tag = (NSInteger)i + 1;
    [all addObject:b];
  }
  if (w.menus.count) {
    NSUInteger i = 0;
    UIBarButtonItem *b = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis"] menu:[UIMenu menuWithChildren:ui_menu(w.menus, &i, ^(NSUInteger n, NSString *says) { ui_event(-4, win, (int64_t)n, says.UTF8String); })]];
    b.accessibilityLabel = @"More";
    if (all.count) [all addObject:[UIBarButtonItem fixedSpaceItemOfWidth:0]];
    [all addObject:b];
  }
  // they are said from the right
  top.rightBarButtonItems = all.reverseObjectEnumerator.allObjects;
}

// Those have menus of their own, and a list has its lines' (menuOf:).
static void ui_asks(LimenUi *u, NSString *what) {
  u.asks = what;
  BOOL has = [what containsString:@"m"] && !strchr("fevw", u.kind);
  if (has == (u.aside != nil)) return;
  if (has) {
    u.aside = [[UIContextMenuInteraction alloc] initWithDelegate:u];
    u.outer.userInteractionEnabled = YES;
    [u.outer addInteraction:u.aside];
  } else {
    [u.outer removeInteraction:u.aside];
    u.aside = nil;
  }
}

// What the search field has: the toolbar's text and hint, or else the ones for
// the places. iOS has room for one such field.
static NSArray<NSString *> *ui_sought(LimenWin *w, BOOL *tool) {
  for (NSUInteger i = 0; i * 4 + 3 < w.tools.count; i++)
    if ([w.tools[i * 4] isEqual:@"f"] && w.seeks.count > 1) { *tool = YES; return @[w.seeks[0], w.tools[i * 4 + 2]]; }
  *tool = NO;
  return w.searched;
}
// It moves with the page.
static void ui_search(LimenWin *w) {
  BOOL tool;
  NSArray<NSString *> *f = ui_sought(w, &tool);
  UINavigationItem *top = f.count > 1 && w.root ? ui_front(w).navigationItem : nil;
  if (!w.search && top) {
    w.search = [[UISearchController alloc] initWithSearchResultsController:nil];
    w.search.obscuresBackgroundDuringPresentation = NO;
    w.search.searchResultsUpdater = w;
  }
  for (UINavigationController *n in w.screens) {
    UINavigationItem *i = n.viewControllers.firstObject.navigationItem;
    if (i != top && i.searchController) i.searchController = nil;
  }
  if (!tool) w.sent = 0;
  if (!top) {
    if (w.over >= 0 && w.root.navigationItem.searchController) w.root.navigationItem.searchController = nil;
    return;
  }
  if (top.searchController != w.search) top.searchController = w.search;
  top.hidesSearchBarWhenScrolling = NO;
  UISearchBar *b = w.search.searchBar;
  if (![b.text isEqual:f[0]]) b.text = f[0];
  b.placeholder = f[1];
  if (tool && w.seeks[1].intValue != w.sent) {
    w.sent = w.seeks[1].intValue;
    // once the bar has it
    __weak LimenWin *me = w;
    dispatch_async(dispatch_get_main_queue(), ^{
      me.search.active = YES;
      dispatch_async(dispatch_get_main_queue(), ^{ [me.search.searchBar.searchTextField becomeFirstResponder]; });
    });
  }
}

// ---------- screens ----------

@implementation LimenScreen
- (void)viewDidLoad {
  [super viewDidLoad];
  self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
}
// the menus' keys, for a keyboard that is there
- (NSArray<UIKeyCommand *> *)keyCommands {
  NSMutableArray *all = [NSMutableArray array];
  NSArray<NSString *> *f = ui_wins[@(self.win)].menus;
  for (NSUInteger i = 0; i * 4 + 3 < f.count; i++) {
    NSString *keys = f[i * 4 + 2].lowercaseString;
    UIKeyModifierFlags with = UIKeyModifierCommand;
    for (;;) {
      if ([keys hasPrefix:@"shift+"] && keys.length > 6) { with |= UIKeyModifierShift; keys = [keys substringFromIndex:6]; }
      else if ([keys hasPrefix:@"alt+"] && keys.length > 4) { with |= UIKeyModifierAlternate; keys = [keys substringFromIndex:4]; }
      else break;
    }
    if (!keys.length || ![f[i * 4 + 3] containsString:@"u"]) continue;
    [all addObject:[UIKeyCommand commandWithTitle:f[i * 4 + 1] image:nil action:@selector(key:) input:keys modifierFlags:with propertyList:@[@(i), f[i * 4 + 1]]]];
  }
  return all;
}
- (void)key:(UIKeyCommand *)k { ui_event(-4, self.win, [k.propertyList[0] longLongValue], [k.propertyList[1] UTF8String]); }
- (void)close { ui_event(0, 0, self.win, ""); }
@end

static UINavigationController *ui_screen(LimenWin *w, NSString *title) {
  LimenScreen *s = [[LimenScreen alloc] init];
  s.win = w.ident;
  s.navigationItem.title = title;
  if (w.ident) s.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:s action:@selector(close)];
  UINavigationController *n = [[UINavigationController alloc] initWithRootViewController:s];
  n.delegate = w;
  return n;
}
// The screens over window w, from the lowest.
static NSArray<LimenWin *> *ui_above(LimenWin *w) {
  NSMutableArray<LimenWin *> *all = [NSMutableArray array];
  for (LimenWin *under = w, *next; under; under = next) {
    next = nil;
    for (LimenWin *s in ui_wins.allValues) if (s.over == under.ident) next = s;
    if (next) [all addObject:next];
  }
  return all;
}
// Have the window's screens be those that the program has, in the place that
// it is at; what comes or goes slides.
static void ui_stack(LimenWin *w) {
  NSArray<LimenWin *> *over = ui_above(w);
  NSUInteger at = ui_at(w);
  for (NSUInteger i = 0; i < w.screens.count; i++) {
    UINavigationController *n = w.screens[i];
    if (i != at && n.viewControllers.count > 1) [n setViewControllers:@[n.viewControllers.firstObject] animated:NO];
  }
  UINavigationController *n = w.screens[at];
  NSMutableArray<UIViewController *> *want = [NSMutableArray arrayWithObject:n.viewControllers.firstObject];
  for (LimenWin *s in over) { [want addObject:s.root]; s.shown = YES; }
  if (![n.viewControllers isEqualToArray:want]) [n setViewControllers:want animated:n.view.window != nil];
}
// The page is in the screen it is at, clear of the bars and of the keyboard.
static void ui_move(LimenWin *w) {
  NSUInteger at = ui_at(w);
  UIView *in = ui_front(w).view, *page = w.page;
  in.backgroundColor = w.ground ?: UIColor.systemGroupedBackgroundColor;
  if (page.superview != in) {
    [page removeFromSuperview];
    page.translatesAutoresizingMaskIntoConstraints = NO;
    [in addSubview:page];
    [NSLayoutConstraint activateConstraints:@[
      [page.topAnchor constraintEqualToAnchor:in.safeAreaLayoutGuide.topAnchor],
      [page.leadingAnchor constraintEqualToAnchor:in.safeAreaLayoutGuide.leadingAnchor],
      [page.trailingAnchor constraintEqualToAnchor:in.safeAreaLayoutGuide.trailingAnchor],
      [page.bottomAnchor constraintEqualToAnchor:in.keyboardLayoutGuide.topAnchor]]];
  }
  if ([w.root isKindOfClass:UITabBarController.class]) {
    UITabBarController *t = (UITabBarController *)w.root;
    if (t.selectedIndex != at) { t.selectedIndex = at; ui_stacked = YES; }
  }
  ui_top(w);
  ui_search(w);
}
static void ui_sheets(void);
// The first window is what iOS's own shows; that waits for a scene.
static void ui_attach(void) {
  LimenWin *w = ui_wins[@0];
  if (!w || !ui_scene) return;
  if (!ui_glass) ui_glass = [[UIWindow alloc] initWithWindowScene:ui_scene];
  if (ui_glass.rootViewController != w.root) ui_glass.rootViewController = w.root;
  [ui_glass makeKeyAndVisible];
  ui_sheets();
}
static void ui_root(LimenWin *w) {
  NSUInteger n = w.places.count / 3;
  NSMutableArray *all = [NSMutableArray array];
  for (NSUInteger i = 0; i < MAX(n, 1); i++) [all addObject:ui_screen(w, n ? ui_flat(w.places[i * 3 + 1]) : w.title)];
  w.screens = all;
  if (n) {
    UITabBarController *t = [[UITabBarController alloc] init];
    t.delegate = w;
    t.viewControllers = all;
    if (@available(iOS 18.0, *)) t.mode = UITabBarControllerModeTabSidebar;
    w.root = t;
  } else w.root = all[0];
  w.root.modalPresentationStyle = UIModalPresentationPageSheet;
  w.root.presentationController.delegate = w.ident ? w : nil;
  if (w.ident) ui_sheets(); else ui_attach();
}
// A place's name, icon and count, which come again when any changes; the
// screens are made again only when there are more of them, or fewer.
static void ui_side(LimenWin *w, NSInteger at, NSArray<NSString *> *f) {
  BOOL same = w.places.count == f.count;
  w.places = f;
  w.at = at;
  if (!same) ui_root(w);
  for (NSUInteger i = 0; i * 3 < f.count; i++) {
    UINavigationController *n = w.screens[i];
    UITabBarItem *b = n.tabBarItem;
    NSString *title = ui_flat(f[i * 3 + 1]), *note = [[f[i * 3 + 2] componentsSeparatedByString:@"\x1d"][0] componentsSeparatedByString:@"\x1c"][0];
    if (![b.title isEqual:title]) b.title = title;
    b.image = ui_icon(f[i * 3]);
    n.viewControllers.firstObject.navigationItem.title = title;
    // a count is no alarm, so it is not red
    b.badgeColor = UIColor.systemGrayColor;
    b.badgeValue = f[i * 3].length && note.length ? note : nil;
  }
  ui_move(w);
}

@implementation LimenWin
// The user has gone back, by the button or with a finger from the edge: iOS
// has let go of the screens by then, and the program hears of each, the last
// first. Those that it keeps come again (ui_stack).
- (void)navigationController:(UINavigationController *)n didShowViewController:(UIViewController *)v animated:(BOOL)animated {
  // a finger drawn along a canvas is the canvas's, and does not go back
  if (@available(iOS 26.0, *)) {
    BOOL board = NO;
    for (UIView *p in v.view.subviews) board = board || [p.subviews.firstObject isKindOfClass:LimenCanvas.class];
    n.interactiveContentPopGestureRecognizer.enabled = !board;
  }
  if (n != self.screens[ui_at(self)]) return;
  for (LimenWin *s in ui_above(self).reverseObjectEnumerator) {
    if (!s.shown || [n.viewControllers containsObject:s.root]) continue;
    s.shown = NO;
    ui_event(0, 0, s.ident, "");
  }
}
// iOS says this too when nothing was typed
- (void)updateSearchResultsForSearchController:(UISearchController *)c {
  NSString *s = c.searchBar.text ?: @"";
  BOOL tool;
  NSArray<NSString *> *f = ui_sought(self, &tool);
  if (ui_applying || f.count < 2 || [s isEqual:f[0]]) return;
  if (tool) self.seeks = @[s, self.seeks[1]]; else self.searched = @[s, self.searched[1]];
  ui_event(-8, self.ident, tool, s.UTF8String);
}
// The program says where it goes: this only asks.
- (BOOL)tabBarController:(UITabBarController *)t shouldSelectViewController:(UIViewController *)v {
  NSUInteger i = [self.screens indexOfObjectIdenticalTo:(UINavigationController *)v];
  if (i != NSNotFound && !ui_applying && (NSInteger)i != self.at) ui_event(-6, self.ident, (int64_t)i, self.places[i * 3 + 1].UTF8String);
  return NO;
}
// a sheet that is pulled down stays until the program has let it go
- (BOOL)presentationControllerShouldDismiss:(UIPresentationController *)p { return NO; }
- (void)presentationControllerDidAttemptToDismiss:(UIPresentationController *)p { ui_event(0, 0, self.ident, ""); }
@end

// Show the windows beside the first as sheets, each over the one before. One
// comes or goes at a time, and iOS says when it has.
static void ui_sheets(void) {
  static BOOL busy;
  if (busy || !ui_glass.rootViewController) return;
  UIViewController *over = ui_glass.rootViewController;
  for (NSNumber *i in [ui_wins.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
    if (!i.intValue || ui_wins[i].over >= 0) continue;
    UIViewController *want = ui_wins[i].root;
    if (over.presentedViewController == want) { over = want; continue; }
    if (over.presentedViewController) break;   // one that is gone: first that
    busy = YES;
    [over presentViewController:want animated:YES completion:^{ busy = NO; ui_sheets(); }];
    return;
  }
  if (!over.presentedViewController || [over.presentedViewController isKindOfClass:UIDocumentPickerViewController.class]) return;
  busy = YES;
  [over dismissViewControllerAnimated:YES completion:^{ busy = NO; ui_sheets(); }];
}
static void ui_win_new(int ident, NSString *title, int over) {
  LimenWin *w = [[LimenWin alloc] init];
  w.ident = ident;
  w.over = over;
  w.title = title;
  w.page = [[UIView alloc] init];
  ui_wins[@(ident)] = w;
  if (over >= 0) {
    LimenScreen *s = [[LimenScreen alloc] init];
    s.win = ident;
    s.navigationItem.title = title;
    s.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    w.root = s;
    ui_stacked = YES;
  } else ui_root(w);
  ui_move(w);
}
static void ui_empty(LimenWin *w) {
  for (LimenUi *u in ui_all.allValues) if (!u.box && [u.outer isDescendantOfView:w.page]) ui_forget(u);
  for (UIView *k in [w.page.subviews copy]) [k removeFromSuperview];
}
static void ui_win_end(LimenWin *w) {
  [ui_wins removeObjectForKey:@(w.ident)];
  if (w.over >= 0) {
    // what it shows is still in sight while it slides away
    for (LimenUi *u in ui_all.allValues) if (!u.box && [u.outer isDescendantOfView:w.page]) ui_forget(u);
    w.page.userInteractionEnabled = NO;
    ui_stacked = YES;
    return;
  }
  ui_empty(w);
  ui_sheets();
}
static void ui_show(LimenWin *w, LimenUi *u) {
  if (!u) return;
  ui_empty(w);
  UIView *page = w.page, *v = u.outer;
  BOOL whole = u.kind == 'v' || ui_writes(u);
  // the grounds of lists and groups stand out from the grouped one
  w.ground = whole ? UIColor.systemBackgroundColor : UIColor.systemGroupedBackgroundColor;
  if (w.over >= 0) w.root.view.backgroundColor = w.ground;
  for (UINavigationController *n in w.screens) n.viewControllers.firstObject.view.backgroundColor = w.ground;
  if (whole) {   // a canvas goes to the edges, and an editor
    [page addSubview:v];
    [NSLayoutConstraint activateConstraints:@[
      [v.topAnchor constraintEqualToAnchor:page.topAnchor],
      [v.leadingAnchor constraintEqualToAnchor:page.leadingAnchor],
      [v.trailingAnchor constraintEqualToAnchor:page.trailingAnchor],
      [v.bottomAnchor constraintEqualToAnchor:page.bottomAnchor]]];
    return;
  }
  // a screen cannot be made larger as a window can: what needs more height
  // than there is, as with the keyboard out, scrolls
  UIScrollView *s = [[UIScrollView alloc] init];
  s.translatesAutoresizingMaskIntoConstraints = NO;
  s.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
  [page addSubview:s];
  [s addSubview:v];
  UILayoutGuide *all = s.contentLayoutGuide, *seen = s.frameLayoutGuide;
  // what scrolls by itself gives way before this does
  NSLayoutConstraint *fits = [all.heightAnchor constraintEqualToAnchor:seen.heightAnchor];
  fits.priority = UILayoutPriorityDefaultLow + 10;
  [NSLayoutConstraint activateConstraints:@[
    [s.topAnchor constraintEqualToAnchor:page.topAnchor],
    [s.leadingAnchor constraintEqualToAnchor:page.leadingAnchor],
    [s.trailingAnchor constraintEqualToAnchor:page.trailingAnchor],
    [s.bottomAnchor constraintEqualToAnchor:page.bottomAnchor],
    [v.topAnchor constraintEqualToAnchor:all.topAnchor constant:UI_ROOM],
    [v.leadingAnchor constraintEqualToAnchor:all.leadingAnchor constant:UI_ROOM],
    [v.trailingAnchor constraintEqualToAnchor:all.trailingAnchor constant:-UI_ROOM],
    [v.bottomAnchor constraintEqualToAnchor:all.bottomAnchor constant:-UI_ROOM],
    [all.widthAnchor constraintEqualToAnchor:seen.widthAnchor],
    [all.heightAnchor constraintGreaterThanOrEqualToAnchor:seen.heightAnchor], fits]];
}

// The name of a place: iOS has no field in its tabs, so it asks over them.
static void ui_name(LimenWin *w, NSArray<NSString *> *f) {
  static __weak UIAlertController *up;
  if (up) [up dismissViewControllerAnimated:NO completion:nil];
  up = nil;
  if (f.count < 2) return;
  int win = w.ident;
  UIAlertController *a = [UIAlertController alertControllerWithTitle:f[1] message:nil preferredStyle:UIAlertControllerStyleAlert];
  [a addTextFieldWithConfigurationHandler:^(UITextField *t) { t.text = f[1]; t.clearButtonMode = UITextFieldViewModeAlways; }];
  __weak UIAlertController *it = a;
  [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { ui_event(-9, win, 0, ""); }]];
  UIAlertAction *ok = [UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { ui_event(-9, win, 1, it.textFields[0].text.UTF8String ?: ""); }];
  [a addAction:ok];
  a.preferredAction = ok;
  UIViewController *over = w.root;
  while (over.presentedViewController) over = over.presentedViewController;
  up = a;
  [over presentViewController:a animated:YES completion:nil];
}

// ---------- operations ----------

// raw is the third field, as it came
static void ui_do(NSArray<NSString *> *f, const char *raw, size_t len) {
  unichar op = [f[0] characterAtIndex:0];
  if (op == 'N') { ui_new(f[1].intValue, (char)[f[2] characterAtIndex:0]); return; }
  if (op == 'W' || op == 'X' || op == 'M' || op == 'C' || op == 'B' || op == 'S' || op == 'Q' || op == 'q' || op == 'L' || op == 'Z' || op == 'O' || op == 'w' || op == 'o' || op == 'h' || op == 't' || op == 'c' || op == 'b' || op == 'd') {   // a window's
    LimenWin *w = ui_wins[@(f[1].intValue)];
    NSArray<NSString *> *rest = [f subarrayWithRange:NSMakeRange(2, f.count - 2)];
    if (op == 'w') { if (!w) ui_win_new(f[1].intValue, f[2], f[3].intValue); return; }
    if (op == 'W') {
      if (!w) { ui_win_new(f[1].intValue, f[2], -1); return; }
      w.title = f[2];
      if (w.over >= 0) {
        w.root.navigationItem.title = f[2];
        ui_stacked = YES;   // it may be one that the user has left and the program keeps
      } else if (!w.places.count) w.screens[0].viewControllers.firstObject.navigationItem.title = f[2];
    } else if (!w) return;
    else if (op == 'X') ui_win_end(w);
    else if (op == 'C') ui_show(w, ui_get(f[2]));
    else if (op == 'B') { w.tools = rest; ui_top(w); ui_search(w); }
    else if (op == 'M') { w.menus = rest; ui_top(w); }
    else if (op == 'Z') w.marks = rest;
    else if (op == 'o') {}   // no files are dropped or pasted yet
    else if (op == 'O') {}   // nothing is offered at the caret yet
    else if (op == 'h' || op == 't' || op == 'c' || op == 'b' || op == 'd') {}   // nor are there grips or tabs, or what is over and under the sidebar's list
    else if (op == 'L') ui_name(w, rest);
    else if (op == 'Q') { w.searched = rest; ui_search(w); }
    else if (op == 'q') { w.seeks = rest; ui_search(w); }
    else if (op == 'S') ui_side(w, rest.count ? rest[0].integerValue : -1, rest.count > 1 ? [rest subarrayWithRange:NSMakeRange(1, rest.count - 1)] : @[]);
    return;
  }
  LimenUi *u = ui_get(f[1]);
  if (!u) return;
  switch (op) {
    case 'T': if (u.kind != 'f' || f[2].longLongValue >= u.seq) ui_text(u, f[3], NO); break;
    case 'V': if (f[2].longLongValue >= u.seq) ui_value(u, f[3].integerValue); break;
    case 'A': ui_text(u, f[2], YES); break;
    case 'P':
      if (u.kind == 'v') {
        LimenCanvas *c = (LimenCanvas *)u.inner;
        ui_sketch_free(c.sketch);
        c.sketch = ui_sketch(raw, len);
        [c setNeedsDisplay];
      } else if (u.kind == 'd') ui_draw(u, raw, len);
      else ui_picture(u, raw, len);
      break;
    case 'H':
      if (u.kind == 'e') { u.fresh = YES; u.typed = 0; u.texts++; break; }
      if (u.kind == 'a') {
        UIButtonConfiguration *c = ((UIButton *)u.inner).configuration;
        c.image = ui_icon(f[2]);
        ((UIButton *)u.inner).configuration = c;
      } else ((UITextField *)u.inner).placeholder = f[2];
      break;
    case 'R': ui_rows(u, (NSUInteger)f[2].integerValue, (NSUInteger)f[3].integerValue, [f subarrayWithRange:NSMakeRange(4, f.count - 4)]); break;
    case 'J': ui_tint(u, f[3].UTF8String, f[2].longLongValue < u.typed); break;
    case 'K': {
      BOOL late = f[2].longLongValue < u.seq;
      if (u.kind == 'e') { ui_write(u, [f subarrayWithRange:NSMakeRange(3, f.count - 3)], late); break; }
      [(LimenCanvas *)u.inner place:[f subarrayWithRange:NSMakeRange(3, f.count - 3)] late:late];
      break;
    }
    case 'U': [(LimenCanvas *)u.inner pop:[f subarrayWithRange:NSMakeRange(2, f.count - 2)]]; break;
    case 'g': ((LimenCanvas *)u.inner).grips = [f subarrayWithRange:NSMakeRange(2, f.count - 2)]; break;
    case 'j': [(LimenCanvas *)u.inner strip:[f subarrayWithRange:NSMakeRange(2, f.count - 2)]]; break;
    case 'x': [(LimenCanvas *)u.inner controls:[f subarrayWithRange:NSMakeRange(2, f.count - 2)]]; break;
    case 'Y': [(LimenCanvas *)u.inner heard:f[2].longLongValue]; break;
    case 'm': ui_asks(u, f[2]); break;
    case 'E': u.off = !f[2].boolValue; ui_usable(u); break;
    case 'G': u.grow = f[2].boolValue; if (u.box) ui_arrange(u.box); break;
    case 'I': {
      LimenUi *k = ui_get(f[2]);
      if (!k) break;
      [u.kids insertObject:k atIndex:MIN((NSUInteger)f[3].integerValue, u.kids.count)];
      k.box = u;
      [u.inner addSubview:k.outer];
      ui_arrange(u);
      ui_usable(k);
      break;
    }
    case 'D': {
      LimenUi *k = ui_get(f[2]);
      if (!k) break;
      ui_forget(k);
      [u.kids removeObjectIdenticalTo:k];
      [k.outer removeFromSuperview];
      ui_arrange(u);
      break;
    }
  }
}
// The next batch may come. No more than 120 a second are asked for, so a
// program that changes all the time leaves the screen time to draw.
static void ui_ack(void) {
  uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), next = ui_acked + NSEC_PER_SEC / 120, nth = ui_nth;
  dispatch_block_t ack = ^{
    if (!ui_live || ui_nth != nth) return;
    ui_acked = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    ui_event(-1, 0, 0, "");
  };
  if (now >= next) ack();
  else dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(next - now)), dispatch_get_main_queue(), ack);
}
static void ui_batch(char *ops, size_t len) {
  if (ui_live) {
    ui_applying = YES;
    char *p = ops, *end = ops + len;
    while (p < end) {
      long n = strtol(p, &p, 10);
      p++;
      NSMutableArray<NSString *> *f = [NSMutableArray array];
      const char *raw = NULL;
      size_t raw_len = 0;
      for (long i = 0; i < n; i++) {
        size_t k = strtoul(p, &p, 10);
        p++;
        if (i == 2) { raw = p; raw_len = k; }
        [f addObject:i == 2 && [f[0] isEqualToString:@"P"] ? @"" : ui_string(p, k)];
        p += k;
      }
      ui_do(f, raw, raw_len);
    }
    if (ui_stacked) {
      ui_stacked = NO;
      for (LimenWin *w in ui_wins.allValues) if (w.over < 0) ui_stack(w);
    }
    ui_applying = NO;
    ui_ack();
  }
  free(ops);
}
static void ui_begin(NSString *title, UiEvent event) {
  ui_event = event;
  ui_nth++;
  ui_live = YES;
  ui_win_new(0, title, -1);
}
static void ui_end(void) {
  ui_applying = YES;   // a widget that goes says nothing
  ui_live = NO;
  for (LimenWin *w in ui_wins.allValues) ui_empty(w);
  [ui_wins removeAllObjects];
  [ui_all removeAllObjects];
  ui_applying = NO;
}

// ---------- from Limen's tasks ----------

int64_t limen_ui_stacks(void) { return 1; }
// 0, or 1 when there is a window already
void limen_ui_soon(const char *title) { (void)title; }   // UIKit starts with the window
int limen_ui_open(const char *title, UiEvent event) {
  pthread_mutex_lock(&ui_mu);
  BOOL busy = ui_isopen;
  if (!busy) {
    NSString *t = ui_string(title, strlen(title));
    ui_isopen = ui_wanted = YES;
    dispatch_async(dispatch_get_main_queue(), ^{ ui_begin(t, event); });
    pthread_cond_signal(&ui_cv);
  }
  pthread_mutex_unlock(&ui_mu);
  return busy;
}
void limen_ui_apply(const char *ops, int64_t len) {
  char *own = malloc((size_t)len + 1);
  if (!own) abort();
  memcpy(own, ops, (size_t)len);
  own[len] = 0;
  dispatch_async(dispatch_get_main_queue(), ^{ ui_batch(own, (size_t)len); });
}
// another can be opened at once: the first thread takes these in order
void limen_ui_close(void) {
  pthread_mutex_lock(&ui_mu);
  ui_isopen = NO;
  dispatch_async(dispatch_get_main_queue(), ^{ ui_end(); });
  pthread_mutex_unlock(&ui_mu);
}

// ---------- the clipboard ----------

// On the task's own thread: iOS may ask the user first whether the program
// may paste, and the screen goes on meanwhile.
#ifndef UI_BOARD   // dev/ui/drive_ios.m has one that is not the user's
#define UI_BOARD UIPasteboard.generalPasteboard
#endif
static pthread_mutex_t uc_turn = PTHREAD_MUTEX_INITIALIZER;
static BOOL ui_clip_shut(void) {
  pthread_mutex_lock(&ui_mu);
  BOOL shut = !ui_isopen;
  pthread_mutex_unlock(&ui_mu);
  return shut;
}
int64_t limen_ui_copy(const char *text, int64_t len) {
  if (ui_clip_shut()) return UI_CLIP_SHUT;
  @autoreleasepool {
    pthread_mutex_lock(&uc_turn);
    UI_BOARD.string = ui_string(text, (size_t)len);
    pthread_mutex_unlock(&uc_turn);
    return 0;
  }
}
int64_t limen_ui_paste(void) {
  if (ui_clip_shut()) return UI_CLIP_SHUT;
  @autoreleasepool {
    pthread_mutex_lock(&uc_turn);
    NSString *s = UI_BOARD.string;
    pthread_mutex_unlock(&uc_turn);
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
    return d ? ui_clip_keep(d.bytes ?: "", d.length) : UI_CLIP_NONE;
  }
}

// ---------- file dialogs ----------

// iOS shows them for the program, which then may open what was picked and
// nothing else.
@interface LimenPick : NSObject <UIDocumentPickerDelegate>
@property (copy) void (^then)(NSURL *);
@end
static LimenPick *ui_picking;   // the picker does not keep it
@implementation LimenPick
- (void)documentPicker:(UIDocumentPickerViewController *)p didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls { self.then(urls.firstObject); }
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)p { self.then(nil); }
@end
// On the first thread. To save, iOS moves a file the program has made to
// where the user says, so there is an empty one with the name.
static void ui_choose(char kind, NSString *name, NSArray<UTType *> *types, void (^then)(NSURL *)) {
#ifdef UI_CHOOSE   // dev/ui/drive_ios.m picks for the user
  UI_CHOOSE(kind, name, then);
#else
  UIDocumentPickerViewController *p;
  if (kind == 's') {
    NSURL *dir = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString] isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSURL *file = [dir URLByAppendingPathComponent:name.length ? name.lastPathComponent : @"Untitled"];
    [NSData.data writeToURL:file atomically:NO];
    p = [[UIDocumentPickerViewController alloc] initForExportingURLs:@[file]];
  } else p = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types];
  ui_picking = [[LimenPick alloc] init];
  ui_picking.then = then;
  p.delegate = ui_picking;
  UIViewController *over = ui_glass.rootViewController;
  while (over.presentedViewController) over = over.presentedViewController;
  if (over) [over presentViewController:p animated:YES completion:nil]; else then(nil);
#endif
}
static const char *(*ui_folder_picked)(const char *token, const char *dir);
// A folder is the program's until it ends, with all that is in it: iOS lets the
// app in as long as it does not say that it is done there.
static int64_t ui_folder(NSURL *u) {
  BOOL held = [u startAccessingSecurityScopedResource];
  char *at = realpath(u.fileSystemRepresentation, NULL), text[1200];
  int fd = at ? open(at, O_RDONLY | O_DIRECTORY | O_CLOEXEC) : -1;
  const char *why = fd < 0 ? strerror(errno) : ui_folder_picked ? ui_folder_picked("", at) : "not granted";
  if (fd >= 0) close(fd);
  if (why) {
    snprintf(text, sizeof text, "%s: %s", u.lastPathComponent.UTF8String, why);
    if (held) [u stopAccessingSecurityScopedResource];
    free(at);
    return ui_files_keep('e', -1, strdup(text));
  }
  size_t n = strlen(at) + 2;
  char *all = malloc(n);
  if (!all) abort();
  snprintf(all, n, "\x1f%s", at);   // no file in it was pointed at
  free(at);
  return ui_files_keep('d', -1, all);
}
int64_t limen_ui_pick(const char *kind, const char *title, const char *name, const char *kinds) {
  (void)title;   // iOS's dialogs have none
  static pthread_mutex_t turn = PTHREAD_MUTEX_INITIALIZER;   // one dialog at a time
  @autoreleasepool {
    char k = kind[0];
    if (k == 'r' || k == 'x' || k == 'a') return ui_files_keep(k != 'a' ? 't' : 'e', -1, strdup(k != 'a' ? "" : "iOS keeps no folders that were picked before"));
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    for (NSString *s in [ui_string(kinds, strlen(kinds)) componentsSeparatedByString:@"\n"]) {
      UTType *t = s.length ? [UTType typeWithFilenameExtension:s] : nil;
      if (t) [types addObject:t];
    }
    if (k == 'd') types = [NSMutableArray arrayWithObject:UTTypeFolder];   // one of its files would not bring it
    if (!types.count) [types addObject:UTTypeItem];
    NSString *called = ui_string(name, strlen(name));
    __block NSURL *got = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    pthread_mutex_lock(&turn);
    dispatch_async(dispatch_get_main_queue(), ^{
      ui_choose(k, called, types, ^(NSURL *u) { got = u; dispatch_semaphore_signal(done); });
    });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    pthread_mutex_unlock(&turn);
    if (!got) return ui_files_keep('n', -1, strdup(""));
    if (k == 'd') return ui_folder(got);
    // the descriptor stays good after the access to its place has ended
    BOOL held = [got startAccessingSecurityScopedResource];
    int fd = open(got.fileSystemRepresentation, (k == 'o' ? O_RDONLY : k == 'e' ? O_RDWR : O_RDWR | O_CREAT) | O_CLOEXEC | O_NONBLOCK | O_NOCTTY, 0666);
    int why = errno;
    if (held) [got stopAccessingSecurityScopedResource];
    const char *file = got.lastPathComponent.UTF8String;
    struct stat st;
    if (fd >= 0 && fstat(fd, &st) == 0 && S_ISREG(st.st_mode)) {
      fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK);
      return ui_files_keep('f', fd, strdup(file));
    }
    char text[1200];
    snprintf(text, sizeof text, "%s: %s", file, fd < 0 ? strerror(why) : "not a file");
    if (fd >= 0) close(fd);
    return ui_files_keep('e', -1, strdup(text));
  }
}
int64_t limen_ui_print(const char *title, const char *data, int64_t n) {
  @autoreleasepool {
    NSData *d = n > 0 ? [NSData dataWithBytes:data length:(NSUInteger)n] : nil;
    NSString *called = ui_string(title, strlen(title));
    __block char kind = 'n';
    __block char *why = NULL;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!d || ![UIPrintInteractionController canPrintData:d]) {
        kind = 'e';
        why = strdup("this is not a PDF that can be printed");
        dispatch_semaphore_signal(done);
        return;
      }
      UIPrintInteractionController *p = UIPrintInteractionController.sharedPrintController;
      UIPrintInfo *i = [UIPrintInfo printInfo];
      i.jobName = called;
      p.printInfo = i;
      p.printingItem = d;
      if (![p presentAnimated:YES completionHandler:^(UIPrintInteractionController *c, BOOL completed, NSError *e) {
        c.printingItem = nil;
        kind = completed ? 't' : e ? 'e' : 'n';
        if (e) why = strdup(e.localizedDescription.UTF8String);
        dispatch_semaphore_signal(done);
      }]) {
        kind = 'e';
        why = strdup("there is another dialog");
        dispatch_semaphore_signal(done);
      }
    });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return ui_files_keep(kind, -1, why ?: strdup(""));
  }
}

// ---------- the first thread ----------

@interface LimenScene : UIResponder <UIWindowSceneDelegate>
@end
@implementation LimenScene
- (void)scene:(UIScene *)s willConnectToSession:(UISceneSession *)x options:(UISceneConnectionOptions *)o {
  ui_scene = (UIWindowScene *)s;
  ui_attach();
}
// The program has some seconds to save what it has: iOS stops it once this
// says that it is done, and may end it later without a word.
static BOOL ui_aside;
- (void)sceneDidEnterBackground:(UIScene *)s {
  if (s != ui_scene || !ui_live || ui_aside) return;
  ui_aside = YES;
  UIApplication *a = UIApplication.sharedApplication;
  __block UIBackgroundTaskIdentifier t = UIBackgroundTaskInvalid;
  dispatch_block_t done = ^{
    if (t == UIBackgroundTaskInvalid) return;
    UIBackgroundTaskIdentifier it = t;
    t = UIBackgroundTaskInvalid;
    [a endBackgroundTask:it];
  };
  t = [a beginBackgroundTaskWithExpirationHandler:done];
  ui_event(-12, 0, 1, "");
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * (int64_t)NSEC_PER_SEC), dispatch_get_main_queue(), done);
}
// (iOS says this at the start too)
- (void)sceneWillEnterForeground:(UIScene *)s {
  if (!ui_aside) return;
  ui_aside = NO;
  if (ui_live) ui_event(-12, 0, 0, "");
}
// iOS may let go of the screen of a program it has put aside, and bring
// another later: the widgets stay, in a window that is made again
- (void)sceneDidDisconnect:(UIScene *)s {
  if (s != ui_scene) return;
  ui_glass.rootViewController = nil;
  ui_glass = nil;
  ui_scene = nil;
}
@end
@interface LimenApp : UIResponder <UIApplicationDelegate>
@end
@implementation LimenApp
- (UISceneConfiguration *)application:(UIApplication *)a configurationForConnectingSceneSession:(UISceneSession *)s options:(UISceneConnectionOptions *)o {
  UISceneConfiguration *c = [[UISceneConfiguration alloc] initWithName:nil sessionRole:s.role];
  c.delegateClass = LimenScene.class;
  return c;
}
@end
// What the runtime takes for the command line (w_init). The app's files are in
// its Documents.
static char **ui_args(int *argc, char **argv) {
#if TARGET_OS_MACCATALYST   // dev/ui/ios.sh gives them on the command line
  return argv;
#endif
  NSString *home = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject.path;
  return ui_app_args(ui_app_grants() ?: @[], home, argc, argv);
}
static void ui_connect(int sandboxed) { (void)sandboxed; }
static void ui_nothing(void) {}
static void ui_no_files(const char *(*picked)(const char *token, const char *dir), int far, bool recent) { (void)far; (void)recent; ui_folder_picked = picked; }
static void ui_help(const char *name, void (*allow)(const char *dir)) { (void)name; (void)allow; }
static jmp_buf ui_out;
static void ui_run(void) {
  pthread_mutex_lock(&ui_mu);
  while (!ui_wanted && !ui_over) pthread_cond_wait(&ui_cv, &ui_mu);
  BOOL over = !ui_wanted;
  pthread_mutex_unlock(&ui_mu);
  if (over) return;
  ui_all = [NSMutableDictionary dictionary];
  ui_wins = [NSMutableDictionary dictionary];
  char *argv[] = { "limen", NULL };
  // UIApplicationMain never returns. When the program ends, the runtime still
  // has its error to print and its status to give, and then the process ends:
  // nothing of UIKit's runs again.
  if (setjmp(ui_out) == 0) UIApplicationMain(1, argv, nil, NSStringFromClass(LimenApp.class));
}
static void ui_done(void) {
  pthread_mutex_lock(&ui_mu);
  ui_over = YES;
  if (ui_wanted) dispatch_async(dispatch_get_main_queue(), ^{ longjmp(ui_out, 1); });
  pthread_cond_signal(&ui_cv);
  pthread_mutex_unlock(&ui_mu);
}
static const WUiHooks ui_hooks = { ui_help, ui_no_files, ui_connect, ui_run, ui_done, ui_args };
__attribute__((constructor)) static void ui_register(void) { w_ui_hooks = &ui_hooks; }
