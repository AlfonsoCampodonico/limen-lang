// The std `ui` module's windows on macOS: AppKit. Compiled only for
// programs that use the module (selfhost/native.lmn, ui_flags), apart from
// the program and the runtime, and linked with it.
//
// AppKit runs on the process's first thread alone; Limen's tasks run on
// others. What they call here, the events they get back and the operations
// on widgets are those of limen_ui_gtk.c, which describes them.
#import <objc/runtime.h>
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct { void (*help)(const char *name, void (*allow)(const char *dir)); void (*files)(const char *(*picked)(const char *token, const char *dir), int far, bool recent); void (*connect)(int sandboxed); void (*loop)(void); void (*done)(void); char **(*args)(int *argc, char **argv); } WUiHooks;
extern const WUiHooks *w_ui_hooks;
#ifndef UI_BOARD   // dev/ui/drive_mac.m has one that is not the user's
#define UI_BOARD NSPasteboard.generalPasteboard
#endif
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
static NSString *ui_name;                    // too: the first window's title
static UiEvent ui_event;
static BOOL ui_applying;
#include "limen_ui_board.h"
#include "limen_ui_ask.h"
static NSWindow *ui_window;   // the first, number 0
static uint64_t ui_acked, ui_nth;   // when, and which window this is

// A widget: what stands in the window, and the part that holds the text or
// the rows, inside a scroll view for some kinds.
@interface LimenUi : NSObject <NSTextFieldDelegate, NSTextViewDelegate, NSTableViewDataSource, NSTableViewDelegate>
@property int ident;
@property char kind;
@property BOOL grow, off;
@property BOOL fresh, telling, bare;     // an editor's: it waits for another text, or to say what changed, or its colours again
@property int texts;                     // how many it has had
@property int64_t seq, typed;            // the last change, and an editor's last one of its text
@property NSView *outer, *inner;
@property NSLayoutConstraint *whole;   // a Scroll's height, that of what it holds; an Image's, from its width
@property NSMutableArray<NSString *> *rows;
@property NSMutableArray<LimenUi *> *kids;
@property (weak) LimenUi *box;
@property NSString *asks;                // what of it the program is to be asked for (limen_ui_ask.h)
@property NSMutableArray<NSLayoutConstraint *> *place;
// in a Scroll that is laid out by hand, and what is known of it then: the width
// it wants, the least it can do with, and how tall it is so wide
@property BOOL hand, known;
@property CGFloat want, least, high, across, tall;
- (void)did:(int64_t)value text:(const char *)text;
@end
static NSString *ui_string(const char *p, size_t len);
static NSMutableDictionary<NSNumber *, LimenUi *> *ui_all;

// The first of an icon's two names is Apple's.
static NSColor *ui_ink(int which, NSColor *els);
static NSImage *ui_icon(NSString *names, NSString *text) {
  NSString *s = [names componentsSeparatedByString:@" "].firstObject;
  if ([s hasPrefix:@"="]) {   // letters, drawn as a symbol is
    s = [s substringFromIndex:1];
    NSDictionary *as = @{ NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold] };
    NSSize z = [s sizeWithAttributes:as];
    NSImage *i = [NSImage imageWithSize:NSMakeSize(ceil(z.width), ceil(z.height)) flipped:NO drawingHandler:^BOOL(NSRect r) { [s drawInRect:r withAttributes:as]; return YES; }];
    i.template = YES;
    i.accessibilityDescription = text;
    return i;
  }
  return [NSImage imageWithSystemSymbolName:s accessibilityDescription:text];
}

// The small grey text of a line. The system's own is let through by the glass
// of a sidebar until it is hard to read, so this one is as dark as it says.
static NSColor *ui_soft(void) {
  static NSColor *c;
  if (!c) c = [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *a) {
    BOOL dark = [[a bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqual:NSAppearanceNameDarkAqua];
    return [NSColor colorWithWhite:dark ? 1 : 0 alpha:0.62];
  }];
  return c;
}

// A place's title without what is before it: a tab for each step it is in, and
// what else it is, a bit for each sign: 2 for a section, 3 and 4 for one that
// is open and closed, 5 for one that has a menu, 6 for one that has a + too,
// or the buttons that come after its note.
enum { UI_SECTION = 1 << 2, UI_OPEN = 1 << 3, UI_SHUT = 1 << 4, UI_MENUED = 1 << 5, UI_ADDS = 1 << 6, UI_FOLDS = UI_OPEN | UI_SHUT };
static NSString *ui_steps(NSString *title, NSUInteger *steps, unsigned *is) {
  NSUInteger n = 0, in = 0;
  unichar c;
  unsigned signs = 0;
  for (; n < title.length && ((c = [title characterAtIndex:n]) == '\t' || (c >= 2 && c <= 6)); n++)
    if (c == '\t') in++;
    else signs |= 1u << c;
  if (steps) *steps = in;
  if (is) *is = signs;
  return [title substringFromIndex:n];
}
static unsigned ui_signs(NSString *title) { unsigned is; ui_steps(title, NULL, &is); return is; }
static BOOL ui_is_section(NSString *title) { return (ui_signs(title) & UI_SECTION) != 0; }
static NSColor *ui_own_ink(NSString *icon);
// A line of a list or of the sidebar: an icon, a title and a note at its end,
// or, without an icon, the note under the title.
@class LimenLine;
@protocol LimenAsked
- (void)add:(NSInteger)k to:(LimenLine *)v;   // a button at the line's end
@end
@interface LimenLine : NSTableCellView
@property (weak) id<LimenAsked> win;   // of a sidebar's line
@property NSStackView *plus;           // the buttons that do something to it, while the pointer is over it
@property NSArray<NSString *> *does;   // the picture and the words of each
@property BOOL over;                   // the pointer is
@property NSTextField *title;          // the textField too, but where its row marks the chosen one (tint)
@property BOOL chosen;                 // its row says so
@property unsigned is;
@property NSArray<NSLayoutConstraint *> *before, *after;   // where the arrow is: before the icon, after a section's title
@property NSArray<NSLayoutConstraint *> *clear;            // the title keeps clear of that button
@property NSTextField *note, *aside;      // at its end or under the title, and right after that
@property NSImageView *arrow;
@property NSColor *ink;   // the icon's own
@property CGFloat side;
@property NSLayoutConstraint *start, *startUnder;
@property NSArray<NSLayoutConstraint *> *beside, *under, *alone, *brief;
@end
@implementation LimenLine
- (instancetype)initWith:(CGFloat)side {
  if (!(self = [super initWithFrame:NSZeroRect])) return nil;
  self.identifier = @"line";
  NSImageView *image = [[NSImageView alloc] init];
  NSTextField *text = [NSTextField labelWithString:@""], *note = [NSTextField labelWithString:@""], *aside = [NSTextField labelWithString:@""];
  image.contentTintColor = NSColor.secondaryLabelColor;
  note.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
  note.textColor = ui_soft();
  aside.font = note.font;
  aside.textColor = ui_soft();
  // it is the first to give way
  [aside setContentCompressionResistancePriority:200 forOrientation:NSLayoutConstraintOrientationHorizontal];
  for (NSTextField *k in @[text, note, aside]) k.lineBreakMode = NSLineBreakByTruncatingTail;
  [text setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
  [text setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
  self.arrow = [[NSImageView alloc] init];
  self.arrow.contentTintColor = NSColor.tertiaryLabelColor;
  self.arrow.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:9 weight:NSFontWeightSemibold];
  for (NSView *k in @[image, text, note, aside, self.arrow]) {
    k.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:k];
  }
  self.side = side;
  self.start = [image.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:side];
  self.startUnder = [text.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:side + 2];
  self.start.active = YES;
  [image.widthAnchor constraintEqualToConstant:20].active = YES;
  self.before = @[[self.arrow.centerXAnchor constraintEqualToAnchor:image.leadingAnchor constant:-5], [self.arrow.centerYAnchor constraintEqualToAnchor:self.centerYAnchor]];
  self.after = @[[self.arrow.leadingAnchor constraintEqualToAnchor:text.trailingAnchor constant:3], [self.arrow.centerYAnchor constraintEqualToAnchor:text.centerYAnchor]];
  [image.centerYAnchor constraintEqualToAnchor:self.centerYAnchor].active = YES;
  self.beside = @[
    [text.leadingAnchor constraintEqualToAnchor:image.trailingAnchor constant:6],
    [text.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    [note.leadingAnchor constraintEqualToAnchor:text.trailingAnchor constant:UI_NEAR],
    [note.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-side - 2],
    [note.firstBaselineAnchor constraintEqualToAnchor:text.firstBaselineAnchor]];
  self.under = @[
    self.startUnder,
    [text.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-side - 2],
    [text.bottomAnchor constraintEqualToAnchor:self.centerYAnchor constant:1],
    [note.leadingAnchor constraintEqualToAnchor:text.leadingAnchor],
    [note.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-side - 2],
    [note.topAnchor constraintEqualToAnchor:self.centerYAnchor constant:2]];
  self.alone = @[
    self.startUnder,
    [text.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-side - 2],
    [text.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-5]];
  self.brief = @[
    self.startUnder,
    [text.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    [aside.leadingAnchor constraintEqualToAnchor:text.trailingAnchor constant:UI_NEAR],
    [aside.trailingAnchor constraintLessThanOrEqualToAnchor:note.leadingAnchor constant:-UI_NEAR],
    [aside.firstBaselineAnchor constraintEqualToAnchor:text.firstBaselineAnchor],
    [note.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-side - 2],
    [note.firstBaselineAnchor constraintEqualToAnchor:text.firstBaselineAnchor]];
  self.imageView = image;
  self.textField = self.title = text;
  self.note = note;
  self.aside = aside;
  return self;
}
- (void)icon:(NSString *)icon text:(NSString *)s note:(NSString *)n {
  BOOL two;
  NSUInteger steps;
  unsigned is;
  s = ui_steps(s, &steps, &is);
  NSArray<NSString *> *all = [n componentsSeparatedByString:@"\x1d"];
  n = all[0];
  NSArray<NSString *> *brief = [n componentsSeparatedByString:@"\x1c"];   // its end, what is after the title, and the end's ink
  BOOL one = brief.count == 3;
  n = brief[0];
  two = !icon.length && n.length && !one;
  all = !(is & UI_ADDS) ? @[] : all.count < 3 ? @[@"plus", @"Add"] : [all subarrayWithRange:NSMakeRange(1, all.count - 1)];
  if (![all isEqual:self.does]) {
    [self.plus removeFromSuperview];
    self.plus = nil;
    self.clear = nil;
  }
  self.does = all;
  BOOL over = (is & UI_SECTION) != 0;
  self.is = is;
  [NSLayoutConstraint deactivateConstraints:over ? self.before : self.after];
  [NSLayoutConstraint activateConstraints:over ? self.after : self.before];
  for (NSArray *k in @[self.beside, self.under, self.alone, self.brief]) [NSLayoutConstraint deactivateConstraints:k];
  [NSLayoutConstraint activateConstraints:over ? self.alone : one ? self.brief : two ? self.under : self.beside];
  [self.title setContentHuggingPriority:one ? 251 : 1 forOrientation:NSLayoutConstraintOrientationHorizontal];
  self.aside.stringValue = one ? brief[1] : @"";
  self.note.textColor = (one && brief[2].length ? ui_own_ink([@"\x1d" stringByAppendingString:brief[2]]) : nil) ?: ui_soft();
  self.ink = ui_own_ink(icon);
  BOOL faint = self.ink && [icon componentsSeparatedByString:@"\x1d"][1].intValue == UI_FAINT;   // its title is too
  icon = [icon componentsSeparatedByString:@"\x1d"].firstObject;
  if (is & UI_FOLDS) self.arrow.image = [NSImage imageWithSystemSymbolName:is & UI_OPEN ? @"chevron.down" : @"chevron.right" accessibilityDescription:is & UI_OPEN ? @"open" : @"closed"];
  self.imageView.contentTintColor = self.ink ?: NSColor.secondaryLabelColor;
  self.imageView.image = icon.length ? ui_icon(icon, nil) : nil;
  self.imageView.hidden = !icon.length;
  self.note.stringValue = n;
  [self weigh];
  self.title.textColor = over ? ui_soft() : faint ? self.ink : NSColor.labelColor;
  self.title.stringValue = s;
  self.start.constant = self.side + 14 * (CGFloat)steps;
  self.startUnder.constant = self.side + 2 + 14 * (CGFloat)steps;
  [self hovered];
}
// The title of a section, a line of two, and the chosen one stand out; where
// the row marks that one, a section's is as large as the others, and faint.
- (void)weigh {
  BOOL over = (self.is & UI_SECTION) != 0, two = self.imageView.hidden && self.note.stringValue.length && !self.brief[1].active;
  BOOL faint = over && !self.textField;
  self.title.font = [NSFont systemFontOfSize:over && !faint ? NSFont.smallSystemFontSize : NSFont.systemFontSize weight:over || (!faint && (two || self.chosen)) ? NSFontWeightSemibold : NSFontWeightRegular];
}
// Whether the pointer is over it, which a list that came anew, or was scrolled
// under it, does not say by itself.
- (void)updateTrackingAreas {
  [super updateTrackingAreas];
  if (!self.win) return;
  for (NSTrackingArea *a in self.trackingAreas.copy) if (a.owner == self) [self removeTrackingArea:a];
  [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect owner:self userInfo:nil]];
  [self hovered];
}
- (void)mouseEntered:(NSEvent *)e { [self hovered]; }
- (void)mouseExited:(NSEvent *)e { [self hovered]; }
- (void)hovered {
  NSWindow *x = self.window;
  [self hover:self.win && x.keyWindow && NSPointInRect([self convertPoint:x.mouseLocationOutsideOfEventStream fromView:nil], self.bounds)];
}
// What it shows only then: that button, and the arrow of a section that is open.
- (void)hover:(BOOL)on {
  self.over = on;
  self.arrow.hidden = !(self.is & UI_FOLDS) || (self.is & UI_SECTION && self.is & UI_OPEN && !on);
  BOOL has = on && self.is & UI_ADDS && !self.title.editable;
  if (has && !self.plus) {
    NSStackView *all = [[NSStackView alloc] init];
    all.spacing = 2;
    for (NSUInteger k = 0; k + 1 < self.does.count; k += 2) {
      NSString *says = self.does[k + 1];
      NSButton *b = [NSButton buttonWithImage:ui_icon(self.does[k], says) ?: [[NSImage alloc] init] target:self action:@selector(adds:)];
      b.tag = (NSInteger)k / 2;
      b.bordered = NO;
      b.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:13 weight:NSFontWeightMedium];
      b.contentTintColor = NSColor.secondaryLabelColor;
      b.toolTip = says;
      b.accessibilityLabel = says;
      [b.widthAnchor constraintEqualToConstant:20].active = YES;
      [b.heightAnchor constraintEqualToConstant:20].active = YES;
      [all addArrangedSubview:b];
    }
    all.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:all];
    self.plus = all;
    self.clear = @[[self.title.trailingAnchor constraintLessThanOrEqualToAnchor:all.leadingAnchor constant:-4], [self.aside.trailingAnchor constraintLessThanOrEqualToAnchor:all.leadingAnchor constant:-4]];
    [NSLayoutConstraint activateConstraints:@[
      [all.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-self.side + 1],   // it ends where a note does
      [all.centerYAnchor constraintEqualToAnchor:self.title.centerYAnchor]]];
  }
  self.plus.hidden = !has;
  self.note.hidden = has;
  if (has) [NSLayoutConstraint activateConstraints:self.clear]; else if (self.clear) [NSLayoutConstraint deactivateConstraints:self.clear];
}
- (void)adds:(NSButton *)from { [self.win add:from.tag to:self]; }
@end
// The sidebar's list, whose places can have a menu.
@interface LimenPlaces : NSTableView
@property (weak) id win;
@end
// The line `s` says: its text alone, or an icon, a title and a note.
static NSArray<NSString *> *ui_parts(NSString *s) {
  NSArray<NSString *> *p = [s componentsSeparatedByString:@"\x1f"];
  return p.count == 3 ? p : @[@"", s, @""];
}

// Some lines to write in the sidebar, as tall as they are, up to eight. A
// point over and under them makes one line as tall as the buttons beneath.
@interface LimenWordsCell : NSTextFieldCell
@end
@implementation LimenWordsCell
- (NSRect)drawingRectForBounds:(NSRect)r { return [super drawingRectForBounds:NSInsetRect(r, 0, 1)]; }
@end
@interface LimenWords : NSTextField
@property CGFloat wide;
@end
@implementation LimenWords
+ (Class)cellClass { return LimenWordsCell.class; }
- (NSSize)intrinsicContentSize {
  if (NSWidth(self.bounds) < 20) return NSMakeSize(NSViewNoIntrinsicMetric, 24);
  CGFloat line = ceil(self.font.ascender - self.font.descender + self.font.leading);
  CGFloat tall = [self.cell cellSizeForBounds:NSMakeRect(0, 0, NSWidth(self.bounds), 10000)].height;
  return NSMakeSize(NSViewNoIntrinsicMetric, ceil(MIN(MAX(tall + 2, 24), line * 8 + 8)));
}
- (void)setFrameSize:(NSSize)to {
  [super setFrameSize:to];
  if (to.width != self.wide) { self.wide = to.width; [self invalidateIntrinsicContentSize]; }
}
- (void)textDidChange:(NSNotification *)n {
  [super textDidChange:n];
  (void)self.stringValue;   // the field has what its editor has from here on
  [self invalidateIntrinsicContentSize];
}
@end

// A window, and its menus as they came: the program has one menu bar, with
// those of the window in front, or the first window's when it has none. Its
// toolbar's fields too, four to a button, and its sidebar's, three to a
// place, which is beside the page in a split view when there is one.
@interface LimenWin : NSObject <NSToolbarDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, LimenAsked>
@property int ident;
@property BOOL shown;
@property NSWindow *window;
@property NSView *page;
@property NSArray<NSString *> *menus, *tools, *places, *marks, *offers;   // and what is offered at the caret, three to a line
@property NSArray<NSString *> *parts;      // of its editors' text, to take by hand: three texts for each
@property NSArray<NSString *> *tabs;       // which is seen, then three texts for each
@property NSView *strip;                   // where they are, while there are any
@property NSLayoutConstraint *under_strip; // what the window shows is under them
@property NSArray<NSString *> *kinds;      // the endings of the files that its editors have dropped or pasted in them
@property NSArray<NSNumber *> *heads;      // the line each item of the toolbar starts at
@property (readonly) BOOL trails;          // the toolbar says where the window is, in the title's place
@property NSInteger offer;                 // which of those Enter chooses
@property NSInteger at;                    // the place it is at, until the window shows
@property NSTableView *side;
@property NSPoint asked;                   // where in it a menu was asked for
@property NSString *menued;                // the place whose menu is up: which, and its title
@property NSArray<NSString *> *searched;   // the text and hint of the field over the sidebar, or nothing
@property NSSearchField *search;
@property int sought;                      // how often the keys were to go there
@property NSArray<NSString *> *writing;    // what is written under that field: its text, hint and number, then four to a button, or nothing
@property LimenWords *words;               // where,
@property NSStackView *deeds;              // and its buttons
@property int wrote;                       // that number
@property NSArray<NSString *> *switches;   // the row at the sidebar's top: which is on, then two to each, or nothing
@property NSSegmentedControl *switcher;    // where
@property NSArray<NSString *> *below;      // under the sidebar's list: whether its lines are close, then four to a button, or nothing
@property NSStackView *foot;               // where
@property NSArray<NSLayoutConstraint *> *whole, *over_foot;   // the list to the window's end, and to those
@property NSSearchField *seeker;           // the one in the toolbar, the same while there is one,
@property (weak) NSSearchToolbarItem *seeking;   // and its item
@property NSArray<NSString *> *seeks;      // its text, and how often the keys were to go there, or nothing
@property int sent;                        // of those
@property NSString *told;                  // the text the program has heard of
@property NSArray<NSString *> *naming;     // the place whose name is written, and that name, or nothing
@property NSTextField *namer;              // where, while it is
@property NSArray<NSLayoutConstraint *> *plain, *under;   // the sidebar's list without that field, and with it
- (NSMenu *)more:(NSUInteger)i;
- (NSArray<NSString *> *)beneath;
- (NSArray<NSString *> *)footing;
@end
static void ui_words_main(LimenWin *w);
static void ui_named(LimenWin *w, NSString *name, BOOL on);
static void ui_to_text(LimenWin *w);
static NSString *ui_key(NSEvent *e);
static BOOL ui_to_canvas(NSWindow *w, NSEvent *e);
static __weak NSMenu *ui_popped;   // the last menu that was shown at a place, for dev/ui/drive_mac.m
static NSString *const UI_SHOWN = @"LimenShown", *const UI_GROUND = @"LimenGround", *const UI_LEADS = @"LimenLeads";   // of a page's text
static void ui_selected(LimenUi *u);
static void ui_offered(LimenUi *u);
static BOOL ui_offer_key(NSTextView *t, NSString *key);
static BOOL ui_gives(NSTextView *t, NSPasteboard *b);
static void ui_give(NSTextView *t, NSPasteboard *b);
@class LimenEditor;
static void ui_grip(LimenEditor *t, NSEvent *e);
static void ui_arrows(LimenEditor *t);
static BOOL ui_has_parts(NSTextView *t);
// A place's line, marked softly when the program has colours of its own, with
// the icon in its accent.
@interface LimenRow : NSTableRowView
@end
@implementation LimenRow
- (BOOL)isEmphasized { return NO; }   // the text stays as dark as the others'
// A sidebar's list would lay macOS's own material under the chosen line.
- (void)setSelectionHighlightStyle:(NSTableViewSelectionHighlightStyle)s { [super setSelectionHighlightStyle:NSTableViewSelectionHighlightStyleNone]; }
- (void)drawBackgroundInRect:(NSRect)dirty {
  [super drawBackgroundInRect:dirty];
  BOOL named = NO;   // its name is being written
  for (NSView *v in self.subviews) if ([v isKindOfClass:LimenLine.class]) named = ((LimenLine *)v).title.editable;
  if (!self.selected && !named) return;
  [[NSColor.labelColor colorWithAlphaComponent:0.08] set];
  [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 10, 0) xRadius:7 yRadius:7] fill];
}
- (void)tint {
  for (LimenLine *v in self.subviews) {
    if (![v isKindOfClass:LimenLine.class]) continue;
    v.imageView.contentTintColor = v.ink ?: (self.selected ? ui_ink(UI_ACCENT, nil) : NSColor.secondaryLabelColor);
    // macOS sets a cell's textField in bold when its line is chosen in a sidebar,
    // and may leave it at that when another is: here it has none to set
    v.textField = nil;
    v.chosen = self.selected;
    [v weigh];
  }
}
- (void)setSelected:(BOOL)on { [super setSelected:on]; [self tint]; self.needsDisplay = YES; }
- (void)didAddSubview:(NSView *)v { [super didAddSubview:v]; [self tint]; }
@end
// The button that hides the sidebar, beside a trail: macOS's own keeps its bezel.
#define UI_HIDES @"limen-sidebar"
static NSImage *ui_dyed(NSImage *is, NSColor *ink) { return [is imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPaletteColors:@[ink]]] ?: is; }
// Whether line i of a toolbar is the menu of the trail before it.
static BOOL ui_of_trail(NSArray<NSString *> *f, NSUInteger i) { return [f[i * 4] isEqual:@"o"] && [f[i * 4 + 3] containsString:@"p"]; }
// Whether line i of a toolbar has its words beside its picture.
static BOOL ui_of_words(NSArray<NSString *> *f, NSUInteger i) { return ([f[i * 4] isEqual:@"o"] || [f[i * 4] isEqual:@"a"]) && [f[i * 4 + 3] containsString:@"w"]; }
// Where what the window shows is, in the title's place: the places that lead to
// it, faint, and that itself.
@interface LimenTrail : NSStackView
@property (weak) LimenWin *win;
@property NSPopUpButton *last;   // that itself, when it opens a menu
@end
@implementation LimenTrail
- (instancetype)init {
  if (!(self = [super init])) return nil;
  self.spacing = 6;
  self.alignment = NSLayoutAttributeCenterY;
  self.edgeInsets = NSEdgeInsetsMake(0, 4, 0, 4);
  return self;
}
// Where there is no room the places before the last shrink, the first of them
// first: one with no room for its name is not shown, nor the sign after it.
- (void)layout {
  [super layout];
  CGFloat shown = 1;
  for (NSTextField *t in self.arrangedSubviews) {
    if (![t isKindOfClass:NSTextField.class]) continue;
    if (![t.stringValue isEqual:@"/"]) shown = NSWidth(t.frame) < MIN(t.intrinsicContentSize.width - 1, 28) ? 0 : 1;
    t.alphaValue = shown;
  }
}
- (void)holds:(NSArray<NSString *> *)f from:(NSUInteger)i {
  for (NSView *v in self.arrangedSubviews.copy) [v removeFromSuperview];
  self.last = nil;
  for (NSUInteger first = i; i * 4 < f.count && [f[i * 4] isEqual:@"p"]; i++) {
    BOOL last = i * 4 + 4 >= f.count || ![f[i * 4 + 4] isEqual:@"p"];
    float keeps = 200 + (float)MIN(i - first, 90) * 2;
    if (i > first) [self says:@"/" bold:NO faint:NSColor.tertiaryLabelColor keeps:keeps - 1];
    NSImage *is = f[i * 4 + 1].length ? ui_icon([f[i * 4 + 1] componentsSeparatedByString:@"\x1d"].firstObject, @"") : nil;
    if (is) {
      NSColor *own = ui_own_ink(f[i * 4 + 1]);
      // a toolbar draws a template in its own gray, whatever its tint
      if (is.template) is = ui_dyed(is, own ?: NSColor.secondaryLabelColor);
    }
    if (last && i * 4 + 7 < f.count && ui_of_trail(f, i + 1)) {
      [self opens:f[i * 4 + 2] image:is menu:[self.win more:i + 1] said:f[i * 4 + 6]];
      return;
    }
    if (is) {
      NSColor *own = ui_own_ink(f[i * 4 + 1]);
      NSImageView *v = [NSImageView imageViewWithImage:is];
      v.contentTintColor = own ?: NSColor.secondaryLabelColor;
      [self addArrangedSubview:v];
    }
    [self says:f[i * 4 + 2] bold:last faint:last ? NSColor.labelColor : NSColor.secondaryLabelColor keeps:last ? 400 : keeps];
  }
}
// A pull-down button shows its menu's first line, and not in the menu.
- (void)opens:(NSString *)s image:(NSImage *)is menu:(NSMenu *)m said:(NSString *)what {
  NSPopUpButton *b = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:YES];
  b.bezelStyle = NSBezelStyleAccessoryBar;
  b.showsBorderOnlyWhileMouseInside = YES;
  NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:s action:NULL keyEquivalent:@""];
  it.attributedTitle = [[NSAttributedString alloc] initWithString:s attributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold], NSForegroundColorAttributeName: NSColor.labelColor }];
  it.image = is;
  [m insertItem:it atIndex:0];
  b.menu = m;
  b.imagePosition = NSImageLeading;
  b.toolTip = what;
  b.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", s, what];
  ((NSPopUpButtonCell *)b.cell).lineBreakMode = NSLineBreakByTruncatingTail;
  [b setContentCompressionResistancePriority:400 forOrientation:NSLayoutConstraintOrientationHorizontal];
  NSView *before = self.arrangedSubviews.lastObject;
  [self addArrangedSubview:b];
  [b.widthAnchor constraintLessThanOrEqualToConstant:240].active = YES;   // a long one leaves the buttons their room
  if (before) [self setCustomSpacing:0 afterView:before];   // the button has room of its own at its sides
  self.last = b;
}
- (void)says:(NSString *)s bold:(BOOL)bold faint:(NSColor *)ink keeps:(NSLayoutPriority)p {
  NSTextField *t = [NSTextField labelWithString:s];
  t.font = [NSFont systemFontOfSize:13 weight:bold ? NSFontWeightSemibold : NSFontWeightRegular];
  t.textColor = ink;
  t.lineBreakMode = NSLineBreakByTruncatingTail;
  [t setContentCompressionResistancePriority:p forOrientation:NSLayoutConstraintOrientationHorizontal];
  [self addArrangedSubview:t];
}
@end
static void ui_menu(NSMenu *m, NSArray<NSString *> *f, NSUInteger *i, BOOL ours, SEL act);
// The toolbar's first line for each of its items: a group is one, a trail with
// its menu, and a menu with its lines.
static NSArray<NSNumber *> *ui_heads(NSArray<NSString *> *f) {
  NSMutableArray *all = [NSMutableArray array];
  NSString *had = @"";
  int in = 0;
  for (NSUInteger i = 0; i * 4 + 3 < f.count; i++) {
    NSString *kind = f[i * 4];
    if (in) { if ([kind isEqual:@"<"]) in++; else if ([kind isEqual:@">"]) in--; continue; }
    if ([kind isEqual:@"o"]) in = 1;
    if (ui_of_trail(f, i)) continue;
    if (!([kind isEqual:had] && ([kind isEqual:@"m"] || [kind isEqual:@"p"]))) [all addObject:@(i)];
    had = kind;
  }
  return all;
}
// What of the toolbar needs it made anew when it changes.
static NSArray<NSString *> *ui_kept(NSArray<NSString *> *f) {
  NSMutableArray *all = [NSMutableArray array];
  int in = 0;
  for (NSUInteger i = 0; i * 4 + 3 < f.count; i++) {
    NSString *kind = f[i * 4];
    if (in) { if ([kind isEqual:@"<"]) in++; else if ([kind isEqual:@">"]) in--; continue; }
    if ([kind isEqual:@"o"]) in = 1;
    if (ui_of_trail(f, i)) continue;
    if (![kind isEqual:@"p"]) [all addObject:[NSString stringWithFormat:@"%@%@%@\n%@", kind, ui_of_words(f, i) ? @"w" : @"", f[i * 4 + 1], f[i * 4 + 2]]];
    else if (![all.lastObject isEqual:@"p"]) [all addObject:@"p"];
  }
  return all;
}
// The lines of a menu in a menu, made when it first opens: there may be
// hundreds, seldom looked at, and all of them come again with each change of a
// menu. Not where a line has a key, which counts though the menu is closed.
@interface LimenLater : NSMenu <NSMenuDelegate>
@property NSArray<NSString *> *fields;   // of all the menus, until it is made
@property NSUInteger from;
@property SEL act;
@property(weak) LimenWin *of;   // who does what is chosen, or else the program's menu bar
@end
@implementation LimenWin
- (BOOL)trails { return [ui_kept(self.tools) containsObject:@"p"]; }
// Enter, and going elsewhere, take the name; Escape gives up.
- (void)controlTextDidEndEditing:(NSNotification *)n {
  if (n.object != self.namer || ui_applying) return;
  ui_named(self, self.namer.stringValue, [n.userInfo[@"NSTextMovement"] integerValue] == NSTextMovementReturn);
}
- (BOOL)control:(NSControl *)c textView:(NSTextView *)t doCommandBySelector:(SEL)does {
  if (c == self.search && !t.hasMarkedText) return [self sought:does];
  if (c == self.words) {   // Enter begins a line, and Escape goes to the text
    if (does == @selector(insertNewline:)) { [t insertNewlineIgnoringFieldEditor:self]; return YES; }
    if (does != @selector(cancelOperation:)) return NO;
    dispatch_async(dispatch_get_main_queue(), ^{ ui_to_text(self); });
    return YES;
  }
  if (c != self.namer || does != @selector(cancelOperation:)) return NO;
  ui_named(self, nil, YES);
  return YES;
}
// In the search field Up and Down go from place to place, and Enter to the
// first, or the one it is at, which ends the search, as Escape does.
- (BOOL)sought:(SEL)does {
  BOOL some = self.search.stringValue.length != 0, ends = does == @selector(insertNewline:);
  if (does == @selector(cancelOperation:)) {
    [self searchOver];
    return YES;
  }
  if (!some || (!ends && does != @selector(moveUp:) && does != @selector(moveDown:))) return NO;
  NSInteger at = self.side.selectedRow, to = ends ? MAX(at, 0) : does == @selector(moveUp:) ? MAX(at - 1, 0) : at + 1;
  if (to != at && to < self.side.numberOfRows) {
    [self.side selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)to] byExtendingSelection:NO];
    [self.side scrollRowToVisible:to];
  }
  if (ends) [self searchOver];
  return YES;
}
- (void)searchOver {
  if (self.search.stringValue.length) {
    self.search.stringValue = @"";
    ui_event(-8, self.ident, 0, "");
  }
  dispatch_async(dispatch_get_main_queue(), ^{ ui_to_text(self); });   // once AppKit is done with the field
}
- (void)controlTextDidChange:(NSNotification *)n {
  if (!ui_applying && n.object == self.search) ui_event(-8, self.ident, 0, self.search.stringValue.UTF8String);
  if (!ui_applying && n.object == self.words) {
    ui_words_main(self);   // the program does not send back what is typed
    ui_event(-20, self.ident, -1, self.words.stringValue.UTF8String);
  }
  if (n.object == self.seeker) [self seek:self.seeker];
}
// As it is typed in, and once it is emptied with its button.
- (void)seek:(NSSearchField *)s {
  if (ui_applying || s != self.seeker || [s.stringValue isEqual:self.told]) return;
  self.told = s.stringValue;
  ui_event(-8, self.ident, 1, self.told.UTF8String);
}
- (NSArray<NSToolbarItemIdentifier> *)toolbarDefaultItemIdentifiers:(NSToolbar *)t {
  NSMutableArray *ids = [NSMutableArray array];
  if (self.side) [ids addObjectsFromArray:@[self.trails ? UI_HIDES : NSToolbarToggleSidebarItemIdentifier, NSToolbarSidebarTrackingSeparatorItemIdentifier]];
  if (!self.trails) [ids addObject:NSToolbarFlexibleSpaceItemIdentifier];
  for (NSUInteger k = 0; k < self.heads.count; k++) {
    NSString *kind = self.tools[self.heads[k].unsignedIntegerValue * 4];
    [ids addObject:[kind isEqual:@"-"] ? NSToolbarSpaceItemIdentifier : [NSString stringWithFormat:@"%lu", (unsigned long)k]];
    if ([kind isEqual:@"p"]) [ids addObject:NSToolbarFlexibleSpaceItemIdentifier];
  }
  return ids;
}
- (NSArray<NSToolbarItemIdentifier> *)toolbarAllowedItemIdentifiers:(NSToolbar *)t { return [self toolbarDefaultItemIdentifiers:t]; }
- (NSToolbarItem *)toolbar:(NSToolbar *)t itemForItemIdentifier:(NSToolbarItemIdentifier)name willBeInsertedIntoToolbar:(BOOL)now {
  if ([name isEqual:UI_HIDES]) {
    NSToolbarItem *it = [[NSToolbarItem alloc] initWithItemIdentifier:name];
    it.image = [NSImage imageWithSystemSymbolName:@"sidebar.left" accessibilityDescription:@"Sidebar"];
    it.label = it.toolTip = @"Sidebar";
    it.bordered = NO;
    it.action = @selector(toggleSidebar:);
    return it;
  }
  if ((NSUInteger)name.integerValue >= self.heads.count) return nil;
  NSUInteger i = self.heads[(NSUInteger)name.integerValue].unsignedIntegerValue;
  if ([self.tools[i * 4] isEqual:@"p"]) {
    NSToolbarItem *it = [[NSToolbarItem alloc] initWithItemIdentifier:name];
    LimenTrail *t = [[LimenTrail alloc] init];
    t.win = self;
    it.view = t;
    it.bordered = NO;
    it.visibilityPriority = NSToolbarItemVisibilityPriorityHigh;
    [t holds:self.tools from:i];
    return it;
  }
  if ([self.tools[i * 4] isEqual:@"f"]) {
    NSSearchToolbarItem *it = [[NSSearchToolbarItem alloc] initWithItemIdentifier:name];
    if (self.seeker) it.searchField = self.seeker;
    self.seeker = it.searchField;
    self.seeker.delegate = self;
    self.seeker.target = self;
    self.seeker.action = @selector(seek:);
    self.seeker.placeholderString = self.tools[i * 4 + 2];
    self.seeking = it;
    it.label = @"Search";
    return it;
  }
  if (ui_of_words(self.tools, i)) {   // an item of AppKit's shows one of the two
    NSToolbarItem *it = [[NSToolbarItem alloc] initWithItemIdentifier:name];
    BOOL opens = [self.tools[i * 4] isEqual:@"o"];
    NSButton *b = opens ? [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:YES] : [NSButton buttonWithTitle:self.tools[i * 4 + 2] target:self action:@selector(worded:)];
    b.bezelStyle = NSBezelStyleTexturedRounded;   // a toolbar's
    b.bordered = !self.trails;
    b.imagePosition = NSImageLeading;
    b.toolTip = it.label = self.tools[i * 4 + 2];
    b.tag = name.integerValue;
    b.cell.lineBreakMode = NSLineBreakByTruncatingTail;
    [b.widthAnchor constraintLessThanOrEqualToConstant:260].active = YES;
    it.view = b;
    it.autovalidates = NO;
    [self words:it];
    return it;
  }
  if ([self.tools[i * 4] isEqual:@"o"]) {
    NSMenuToolbarItem *it = [[NSMenuToolbarItem alloc] initWithItemIdentifier:name];
    it.image = ui_icon(self.tools[i * 4 + 1], self.tools[i * 4 + 2]);
    it.label = it.toolTip = self.tools[i * 4 + 2];
    it.showsIndicator = NO;
    it.bordered = !self.trails;
    it.autovalidates = NO;
    it.enabled = YES;
    it.menu = [self more:i];
    return it;
  }
  if ([self.tools[i * 4] isEqual:@"m"]) {
    NSMutableArray *images = [NSMutableArray array], *texts = [NSMutableArray array];
    for (NSUInteger k = i; k * 4 < self.tools.count && [self.tools[k * 4] isEqual:@"m"]; k++) {
      [images addObject:ui_icon(self.tools[k * 4 + 1], self.tools[k * 4 + 2]) ?: [[NSImage alloc] init]];
      [texts addObject:self.tools[k * 4 + 2]];
    }
    NSToolbarItemGroup *g = [NSToolbarItemGroup groupWithItemIdentifier:name images:images selectionMode:NSToolbarItemGroupSelectionModeSelectOne labels:texts target:self action:@selector(mode:)];
    for (NSUInteger k = 0; k < g.subitems.count; k++) g.subitems[k].toolTip = texts[k];
    g.controlRepresentation = NSToolbarItemGroupControlRepresentationExpanded;
    g.label = @"View";   // in the menu of what there is no room for
    [self modes:g];
    return g;
  }
  NSToolbarItem *it = [[NSToolbarItem alloc] initWithItemIdentifier:name];
  it.label = it.toolTip = self.tools[i * 4 + 2];
  it.bordered = !self.trails;   // plain beside a trail
  it.autovalidates = NO;   // the program says what can be used
  it.tag = name.integerValue;
  it.target = self;
  it.action = @selector(tool:);
  [self usable:it];   // after the action, which turns it on
  return it;
}
// The same of one with its words beside its picture, and the menu that it opens.
- (void)words:(NSToolbarItem *)it {
  NSButton *b = (NSButton *)it.view;
  NSUInteger i = self.heads[(NSUInteger)b.tag].unsignedIntegerValue;
  NSString *text = self.tools[i * 4 + 2];
  NSImage *is = ui_icon(self.tools[i * 4 + 1], text);
  if ([b isKindOfClass:NSPopUpButton.class]) {
    NSMenu *m = [self more:i];
    NSMenuItem *says = [[NSMenuItem alloc] initWithTitle:text action:nil keyEquivalent:@""];   // what it shows
    says.image = is;
    [m insertItem:says atIndex:0];
    ((NSPopUpButton *)b).menu = m;
    return;
  }
  BOOL on = [self.tools[i * 4 + 3] containsString:@"t"];
  b.image = on && is ? ui_dyed(is, ui_ink(UI_ACCENT, NSColor.controlAccentColor)) : is;
  b.enabled = [self.tools[i * 4 + 3] containsString:@"u"];
}
- (void)worded:(NSButton *)b { ui_event(-5, self.ident, self.heads[(NSUInteger)b.tag].integerValue, b.title.UTF8String); }
// Whether a button can be used, and its picture: one that is on is filled, if
// there is such a one, and in the accent.
- (void)usable:(NSToolbarItem *)it {
  NSUInteger i = self.heads[(NSUInteger)it.tag].unsignedIntegerValue * 4;
  NSString *names = self.tools[i + 1], *text = self.tools[i + 2];
  NSImage *is = ui_icon(names, text);
  if ([self.tools[i + 3] containsString:@"t"] && is) {
    NSString *full = [[names componentsSeparatedByString:@" "].firstObject stringByAppendingString:@".fill"];
    is = ui_dyed([NSImage imageWithSystemSymbolName:full accessibilityDescription:text] ?: is, ui_ink(UI_ACCENT, NSColor.controlAccentColor));
  }
  it.image = is;
  it.enabled = [self.tools[i + 3] containsString:@"u"];
}
// Which of a group is on. A group does not keep a tag (it is -1), so where its
// first button is comes from its name.
- (void)modes:(NSToolbarItemGroup *)g {
  NSUInteger first = self.heads[(NSUInteger)g.itemIdentifier.integerValue].unsignedIntegerValue;
  for (NSUInteger k = 0; k < g.subitems.count; k++) [g setSelected:[self.tools[(first + k) * 4 + 3] containsString:@"t"] atIndex:(NSInteger)k];
}
- (void)mode:(NSToolbarItemGroup *)g {
  NSInteger k = g.selectedIndex;
  NSInteger i = self.heads[(NSUInteger)g.itemIdentifier.integerValue].integerValue + k;
  if (k >= 0) ui_event(-5, self.ident, i, self.tools[(NSUInteger)i * 4 + 2].UTF8String);
}
- (void)tool:(NSToolbarItem *)it { ui_event(-5, self.ident, self.heads[(NSUInteger)it.tag].integerValue, it.label.UTF8String); }
// The menu of the button on line i of the toolbar's.
- (NSMenu *)more:(NSUInteger)i { return [self more:i of:self.tools does:@selector(inMore:)]; }
- (NSMenu *)more:(NSUInteger)i of:(NSArray<NSString *> *)f does:(SEL)what {
  NSMenu *m = [[NSMenu alloc] initWithTitle:@""];
  m.autoenablesItems = NO;
  NSUInteger at = i + 1;
  ui_menu(m, [@[@"B"] arrayByAddingObjectsFromArray:f], &at, YES, what);
  [self owns:m];
  return m;
}
// The buttons under what is written over the sidebar's list.
- (NSArray<NSString *> *)beneath { return self.writing.count > 3 ? [self.writing subarrayWithRange:NSMakeRange(3, self.writing.count - 3)] : @[]; }
- (void)switched:(NSSegmentedControl *)c {
  NSUInteger i = (NSUInteger)c.selectedSegment * 2 + 2;
  if (c.selectedSegment >= 0 && i < self.switches.count) ui_event(-21, self.ident, c.selectedSegment, self.switches[i].UTF8String);
}
- (NSArray<NSString *> *)footing { return self.below.count > 1 ? [self.below subarrayWithRange:NSMakeRange(1, self.below.count - 1)] : @[]; }
- (void)deed:(NSButton *)b { [self press:b of:self.beneath as:-20 does:@selector(inDeed:)]; }
- (void)stands:(NSButton *)b { [self press:b of:self.footing as:-22 does:@selector(inFoot:)]; }
- (void)press:(NSButton *)b of:(NSArray<NSString *> *)f as:(int)what does:(SEL)in {
  NSUInteger i = (NSUInteger)b.tag * 4;
  if (i + 3 >= f.count) return;
  if (![f[i] isEqual:@"o"]) { ui_event(what, self.ident, b.tag, f[i + 2].UTF8String); return; }
  NSMenu *m = [self more:(NSUInteger)b.tag of:f does:in];
  ui_popped = m;
  [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, b.flipped ? NSMaxY(b.bounds) + 4 : -4) inView:b];
}
- (void)inFoot:(NSMenuItem *)it { ui_event(-22, self.ident, it.tag, ((NSString *)it.representedObject).UTF8String); }
- (void)inDeed:(NSMenuItem *)it { ui_event(-20, self.ident, it.tag, ((NSString *)it.representedObject).UTF8String); }
- (void)owns:(NSMenu *)m {
  if ([m isKindOfClass:LimenLater.class]) ((LimenLater *)m).of = self;   // its lines may come only as it opens
  for (NSMenuItem *it in m.itemArray) if (it.submenu) [self owns:it.submenu]; else if (it.action) it.target = self;
}
- (void)inMore:(NSMenuItem *)it { ui_event(-5, self.ident, it.tag, ((NSString *)it.representedObject).UTF8String); }
- (NSInteger)numberOfRowsInTableView:(NSTableView *)t { return (NSInteger)self.places.count / 3; }
- (NSTableRowView *)tableView:(NSTableView *)t rowViewForRow:(NSInteger)i { return ui_has_ink(UI_ACCENT) ? [[LimenRow alloc] init] : nil; }
// a place without an icon has two lines
- (BOOL)noted:(NSInteger)i { return self.places[(NSUInteger)i * 3].length == 0 && ![self.places[(NSUInteger)i * 3 + 2] containsString:@"\x1c"]; }
- (BOOL)section:(NSInteger)i { return ui_is_section(self.places[(NSUInteger)i * 3 + 1]); }
- (CGFloat)tableView:(NSTableView *)t heightOfRow:(NSInteger)i {
  BOOL close = self.below.count && self.below[0].length;
  return [self section:i] ? (close ? 32 : 34) : [self noted:i] ? (close ? 40 : 44) : close ? 26 : t.rowHeight;
}
- (BOOL)tableView:(NSTableView *)t shouldSelectRow:(NSInteger)i { return !(ui_signs(self.places[(NSUInteger)i * 3 + 1]) & (UI_SECTION | UI_FOLDS)); }
- (NSView *)tableView:(NSTableView *)t viewForTableColumn:(NSTableColumn *)c row:(NSInteger)i {
  LimenLine *v = [t makeViewWithIdentifier:@"line" owner:nil] ?: [[LimenLine alloc] initWith:2];
  NSUInteger at = (NSUInteger)i * 3;
  v.win = self;
  [v icon:self.places[at] text:self.places[at + 1] note:self.places[at + 2]];
  return v;
}
- (void)tableViewSelectionDidChange:(NSNotification *)n {
  NSInteger i = self.side.selectedRow;
  if (!ui_applying && i >= 0) ui_event(-6, self.ident, i, self.places[(NSUInteger)i * 3 + 1].UTF8String);
}
// What folds is pressed and not chosen: the list comes anew while the button is
// still down, and AppKit would choose the row once more as it goes up, which
// folds it again. The second press of a double one is not another.
- (void)pressed:(NSTableView *)t { if (NSApp.currentEvent.clickCount < 2) [self press:t.clickedRow]; }
- (void)press:(NSInteger)i {
  if (i < 0 || i >= self.side.numberOfRows) return;
  NSString *title = self.places[(NSUInteger)i * 3 + 1];
  if (ui_signs(title) & UI_FOLDS) ui_event(-6, self.ident, i, title.UTF8String);
}
// The program is asked for the lines of a place's menu, which then shows `at`.
- (void)asks:(NSInteger)i at:(NSPoint)at {
  if (i < 0 || i >= self.side.numberOfRows) return;
  NSString *title = self.places[(NSUInteger)i * 3 + 1];
  if (!(ui_signs(title) & UI_MENUED)) return;
  self.asked = at;
  ui_event(-13, self.ident, i, title.UTF8String);
}
- (void)add:(NSInteger)k to:(LimenLine *)v {
  NSInteger i = [self.side rowForView:v];
  if (i >= 0) ui_event(-14, self.ident, -1 - k, [NSString stringWithFormat:@"%ld\x1f%@", (long)i, self.places[(NSUInteger)i * 3 + 1]].UTF8String);
}
- (void)ofPlace:(NSMenuItem *)it { ui_event(-14, self.ident, it.tag, [NSString stringWithFormat:@"%@\x1f%@", self.menued, it.representedObject].UTF8String); }
@end
@implementation LimenPlaces
- (NSMenu *)menuForEvent:(NSEvent *)e {
  NSPoint at = [self convertPoint:e.locationInWindow fromView:nil];
  [(LimenWin *)self.win asks:[self rowAtPoint:at] at:at];
  return nil;
}
// F1 to F12 do nothing in a list: they are for what the window shows.
- (void)keyDown:(NSEvent *)e {
  if (![ui_key(e) hasPrefix:@"F"] || !ui_to_canvas(self.window, e)) [super keyDown:e];
}
@end
static NSMutableDictionary<NSNumber *, LimenWin *> *ui_wins;
static int ui_front;   // whose menus are in the bar
static int ui_asked;   // the canvas whose menu the other button brought up
static void ui_bar(LimenWin *w);
static LimenWin *ui_win_of(NSWindow *x) {
  for (LimenWin *w in ui_wins.allValues) if (w.window == x) return w;
  return nil;
}

// What the windows do, and the menus.
@interface LimenWindow : NSObject <NSWindowDelegate, NSApplicationDelegate>
@end
static LimenWindow *ui_target;

// Views whose first line is at the top, as in a page.
@interface LimenPage : NSView
@end
@implementation LimenPage
- (BOOL)isFlipped { return YES; }
@end
// What a Scroll holds.
@interface LimenHeld : LimenPage
@property (weak) LimenUi *of;
@property NSLayoutConstraint *tall, *least;   // when that is laid out by hand
@end
static void ui_lay(LimenUi *s);
@implementation LimenHeld
- (void)layout { [super layout]; if (self.of.hand) ui_lay(self.of); }
@end

// The ground of a Group, with a line between each of its nodes and the next,
// and its title over it.
@interface LimenCard : NSView
@end
@implementation LimenCard
- (BOOL)isFlipped { return YES; }
- (void)layout { [super layout]; self.needsDisplay = YES; }
- (void)drawRect:(NSRect)dirty {
  if (!self.subviews.count) return;
  [NSColor.quaternarySystemFillColor set];
  [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:UI_ROUND yRadius:UI_ROUND] fill];
  [NSColor.separatorColor set];
  CGFloat was = -1, thin = 1 / MAX(self.window.backingScaleFactor, 1);
  for (NSView *k in [self.subviews sortedArrayUsingComparator:^(NSView *a, NSView *b) { return NSMinY(a.frame) < NSMinY(b.frame) ? NSOrderedAscending : NSOrderedDescending; }]) {
    if (was >= 0) NSRectFillUsingOperation(NSMakeRect(UI_CARD_SIDE, round((was + NSMinY(k.frame)) / 2), NSWidth(self.bounds) - UI_CARD_SIDE * 2, thin), NSCompositingOperationSourceOver);
    was = NSMaxY(k.frame);
  }
}
@end
@interface LimenGroup : NSView
@property NSTextField *title;
@property LimenCard *card;
@property NSLayoutConstraint *close;   // the card at the top, without a title
@property NSArray<NSLayoutConstraint *> *all;   // the others
@property (nonatomic) BOOL hand;       // laid out by hand, without them
@end
@implementation LimenGroup
- (instancetype)init {
  if (!(self = [super initWithFrame:NSZeroRect])) return nil;
  self.title = [NSTextField labelWithString:@""];
  self.title.font = [NSFont systemFontOfSize:NSFont.systemFontSize weight:NSFontWeightSemibold];
  self.title.lineBreakMode = NSLineBreakByTruncatingTail;
  [self.title setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
  self.card = [[LimenCard alloc] init];
  for (NSView *k in @[self.title, self.card]) {
    k.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:k];
  }
  NSLayoutConstraint *apart = [self.card.topAnchor constraintEqualToAnchor:self.title.bottomAnchor constant:UI_NEAR];
  apart.priority = NSLayoutPriorityRequired - 2;
  self.close = [self.card.topAnchor constraintEqualToAnchor:self.topAnchor];
  NSLayoutConstraint *none = [self.card.heightAnchor constraintEqualToConstant:0];
  none.priority = 5;   // with nothing in it
  self.all = @[
    [self.title.leadingAnchor constraintEqualToAnchor:self.leadingAnchor], [self.title.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
    [self.card.leadingAnchor constraintEqualToAnchor:self.leadingAnchor], [self.card.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
    [self.title.topAnchor constraintEqualToAnchor:self.topAnchor], [self.card.bottomAnchor constraintEqualToAnchor:self.bottomAnchor], apart, none];
  [NSLayoutConstraint activateConstraints:self.all];
  [self named:@""];
  return self;
}
- (void)named:(NSString *)s {
  self.title.stringValue = s;
  self.title.hidden = !s.length;
  self.close.active = !s.length && !self.hand;
  self.card.accessibilityElement = s.length > 0;
  self.card.accessibilityRole = NSAccessibilityGroupRole;
  self.card.accessibilityLabel = s;
}
- (void)setHand:(BOOL)on {
  _hand = on;
  if (on) [NSLayoutConstraint deactivateConstraints:self.all];
  self.close.active = !on && self.title.hidden;
  self.title.translatesAutoresizingMaskIntoConstraints = self.card.translatesAutoresizingMaskIntoConstraints = on;
  if (!on) [NSLayoutConstraint activateConstraints:self.all];
}
@end

// An image, or the words for it, which then give the size.
@interface LimenPicture : NSImageView
@end
@implementation LimenPicture
- (NSSize)intrinsicContentSize { return self.image ? super.intrinsicContentSize : NSMakeSize(NSViewNoIntrinsicMetric, NSViewNoIntrinsicMetric); }
@end

// ---------- drawings ----------

// The program's own colour for an ink (limen_ui_ink.h), or `els`.
static NSColor *ui_ink(int which, NSColor *els) {
  static NSColor *had[14];
  if (!ui_has_ink(which)) return els;
  if (!had[-which]) had[-which] = [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *a) {
    BOOL dark = [[a bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqual:NSAppearanceNameDarkAqua];
    uint32_t c = uk_own[-which][dark];
    return [NSColor colorWithSRGBRed:(c >> 16 & 255) / 255.0 green:(c >> 8 & 255) / 255.0 blue:(c & 255) / 255.0 alpha:1];
  }];
  return had[-which];
}
static NSColor *sketch_color(const UiMark *m);
// The ink after an icon's names, or nil.
static NSColor *ui_own_ink(NSString *icon) {
  NSArray<NSString *> *p = [icon componentsSeparatedByString:@"\x1d"];
  if (p.count < 2) return nil;
  UiMark m = { 0 };
  if (sscanf(p[1].UTF8String, "%d %lf", &m.color, &m.much) != 2) return nil;
  return sketch_color(&m);
}
static NSColor *sketch_color(const UiMark *m) {
  NSColor *c = m->color < 0 ? ui_ink(m->color, nil) : nil;
  if (!c) switch (m->color) {
    case UI_PLAIN: c = NSColor.labelColor; break;
    case UI_FAINT: c = NSColor.secondaryLabelColor; break;
    case UI_ACCENT: c = NSColor.controlAccentColor; break;
    case UI_RED: c = NSColor.systemRedColor; break;
    case UI_ORANGE: c = NSColor.systemOrangeColor; break;
    case UI_YELLOW: c = NSColor.systemYellowColor; break;
    case UI_GREEN: c = NSColor.systemGreenColor; break;
    case UI_BLUE: c = NSColor.systemBlueColor; break;
    case UI_PURPLE: c = NSColor.systemPurpleColor; break;
    case UI_GREY: c = NSColor.systemGrayColor; break;
    case UI_PAPER: c = NSColor.textBackgroundColor; break;
    case UI_PINK: c = NSColor.systemPinkColor; break;
    case UI_TEAL: c = NSColor.systemTealColor; break;
    default: c = [NSColor colorWithSRGBRed:(m->color >> 16 & 255) / 255.0 green:(m->color >> 8 & 255) / 255.0 blue:(m->color & 255) / 255.0 alpha:1];
  }
  if (m->much >= 1) return c;
  // of what the colour is now, which may be seen through itself
  c = [c colorUsingColorSpace:NSColorSpace.sRGBColorSpace] ?: c;
  return [c colorWithAlphaComponent:c.alphaComponent * MAX(m->much, 0)];
}
// A ground that stands off the program's own `Paper`: lighter in the dark, darker
// in the light. The platform's `other` where `Paper` is the platform's.
static NSColor *ui_raised(CGFloat dark, CGFloat light, NSColor *other) {
  if (!ui_has_ink(UI_PAPER)) return other;
  return [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *a) {
    BOOL night = [[a bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqual:NSAppearanceNameDarkAqua];
    __block NSColor *c = nil;
    [a performAsCurrentDrawingAppearance:^{ c = [ui_ink(UI_PAPER, nil) colorUsingColorSpace:NSColorSpace.sRGBColorSpace]; }];
    NSColor *to = [NSColor colorWithSRGBRed:night green:night blue:night alpha:1];
    return [c blendedColorWithFraction:night ? dark : light ofColor:to] ?: other;
  }];
}
// The fixed-width font of code: the program's own (limen_ui_font.h), or the
// system's.
static NSFont *ui_fixed(double size, int face) {
  NSFont *f = CFBridgingRelease(ui_own_font(size, face));
  if (f) return f;
  f = [NSFont monospacedSystemFontOfSize:size weight:face & 1 ? NSFontWeightBold : NSFontWeightRegular];
  if (face & 2) f = [NSFont fontWithDescriptor:[f.fontDescriptor fontDescriptorWithSymbolicTraits:f.fontDescriptor.symbolicTraits | NSFontDescriptorTraitItalic] size:size] ?: f;
  return f;
}
// The system's font so large, bold (1), italic (2) or both, and how tall a
// line of it is.
typedef struct { double size; int face; CGFloat tall; __unsafe_unretained NSFont *font; } UiFace;
static const UiFace *sketch_face(double size, int face) {
  static UiFace had[64];
  static NSFont *kept[64];
  static unsigned next;
  for (int i = 0; i < 64 && had[i].font; i++) if (had[i].size == size && had[i].face == face) return &had[i];
  NSFont *f = face & 1 ? [NSFont boldSystemFontOfSize:size] : [NSFont systemFontOfSize:size];
  if (face & 4) f = ui_fixed(size, face);
  else if (face & 2) f = [NSFont fontWithDescriptor:[f.fontDescriptor fontDescriptorWithSymbolicTraits:f.fontDescriptor.symbolicTraits | NSFontDescriptorTraitItalic] size:size] ?: f;
  unsigned at = next++ % 64;
  kept[at] = f;
  had[at] = (UiFace){ size, face, [@"x" sizeWithAttributes:@{ NSFontAttributeName: f }].height, f };
  return &had[at];
}
static NSFont *sketch_font(double size, int face) { return sketch_face(size, face)->font; }
enum { UI_GLYPHS = 512 };
// Words laid out once: a drawing that comes again, as when a table scrolls,
// has most of its words again. Their colour is the one that is set then. Each
// has one place it can be in, and what was there goes; on the first thread
// only, as all drawing is.
// `n` glyphs of one font, where that is all of it, are drawn with their
// neighbours' (sketch_words_draw).
typedef struct { char *text; double size; int face; CTLineRef line; CGFloat wide, tall, up; CTFontRef font; int n; CGGlyph *glyphs; CGPoint *at; } UiWords;
static const UiWords *sketch_words(const UiMark *m) {
  static UiWords had[2048];
  uint64_t h = 14695981039346656037u ^ (uint64_t)m->face ^ (uint64_t)(m->w * 64) << 2;
  for (const char *c = m->text; *c; c++) h = (h ^ (unsigned char)*c) * 1099511628211u;
  UiWords *s = &had[(h ^ h >> 32) % 2048];
  if (s->text && s->size == m->w && s->face == m->face && !strcmp(s->text, m->text)) return s;
  const UiFace *f = sketch_face(m->w, m->face);
  NSAttributedString *a = [[NSAttributedString alloc] initWithString:ui_string(m->text, strlen(m->text)) attributes:@{ NSFontAttributeName: f->font, (__bridge NSString *)kCTForegroundColorFromContextAttributeName: @YES }];
  CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)a);
  // what is not in the system's font may be taller than it
  BOOL own = YES;
  for (const char *c = m->text; *c && own; c++) own = (unsigned char)*c < 128;
  NSSize z = own ? NSMakeSize(CTLineGetTypographicBounds(line, NULL, NULL, NULL), f->tall) : a.size;
  free(s->text);
  if (s->line) CFRelease(s->line);
  free(s->glyphs);
  free(s->at);
  *s = (UiWords){ strdup(m->text), m->w, m->face, line, z.width, z.height, f->font.ascender };
  if (!s->text) abort();
  NSArray *runs = (__bridge NSArray *)CTLineGetGlyphRuns(line);
  if (own && runs.count == 1) {
    CTRunRef run = (__bridge CTRunRef)runs[0];
    CFIndex n = CTRunGetGlyphCount(run);
    CTFontRef font = CFDictionaryGetValue(CTRunGetAttributes(run), kCTFontAttributeName);
    if (n > 0 && n <= UI_GLYPHS && font && CGAffineTransformIsIdentity(CTRunGetTextMatrix(run))) {
      s->glyphs = malloc((size_t)n * sizeof *s->glyphs);
      s->at = malloc((size_t)n * sizeof *s->at);
      if (!s->glyphs || !s->at) abort();
      CTRunGetGlyphs(run, CFRangeMake(0, 0), s->glyphs);
      CTRunGetPositions(run, CFRangeMake(0, 0), s->at);
      s->font = font;   // the line's
      s->n = (int)n;
    }
  }
  return s;
}
// Words one after another in one font and colour, drawn at once: each time
// has a cost of its own, more than its glyphs'.
typedef struct { CTFontRef font; int n; CGGlyph glyphs[UI_GLYPHS]; CGPoint at[UI_GLYPHS]; } UiGlyphs;
static void sketch_glyphs(UiGlyphs *k) {
  if (k->n) {
    CGContextRef g = NSGraphicsContext.currentContext.CGContext;
    CGContextSetTextMatrix(g, CGAffineTransformMakeScale(1, -1));
    CTFontDrawGlyphs(k->font, k->glyphs, k->at, (size_t)k->n, g);
    k->n = 0;
  }
  if (k->font) CFRelease(k->font);
  k->font = NULL;
}
static void sketch_words_draw(UiGlyphs *k, const UiMark *m) {
  const UiWords *s = sketch_words(m);
  CGFloat x = m->x - s->wide * m->side / 2, y = m->y - s->tall / 2 + s->up;
  if (!s->n) {
    sketch_glyphs(k);
    CGContextRef g = NSGraphicsContext.currentContext.CGContext;
    CGContextSetTextMatrix(g, CGAffineTransformMakeScale(1, -1));
    CGContextSetTextPosition(g, x, y);
    CTLineDraw(s->line, g);
    return;
  }
  if (k->n + s->n > UI_GLYPHS || (k->font && k->font != s->font && !CFEqual(k->font, s->font))) sketch_glyphs(k);
  if (!k->font) k->font = CFRetain(s->font);
  for (int i = 0; i < s->n; i++) {
    k->glyphs[k->n] = s->glyphs[i];
    k->at[k->n++] = CGPointMake(x + s->at[i].x, s->at[i].y - y);
  }
}
static void sketch_marks(const UiSketch *k) {
  int deep = 0;
  const UiMark *set = NULL;   // whose colour is the one that is set
  NSColor *c = nil;
  UiGlyphs held;
  held.font = NULL;
  held.n = 0;
  for (int i = 0; i < k->n; i++) {
    UiMark *m = &k->marks[i];
    BOOL words = m->kind == 'w' && m->w > 0 && !strpbrk(m->text, "\n\r\t");
    if (!words || !set || set->color != m->color || set->much != m->much) sketch_glyphs(&held);
    if (m->kind == '(' || m->kind == ')' || m->kind == 'p' || m->kind == 'i') set = NULL;
    if (m->kind == 'p') {
      [NSGraphicsContext saveGraphicsState];
      NSRectClip(CGRectStandardize(NSMakeRect(m->x, m->y, m->w, m->h)));
      CGContextTranslateCTM(NSGraphicsContext.currentContext.CGContext, m->x, m->y);
      sketch_marks(ui_sketch_inner(m));
      [NSGraphicsContext restoreGraphicsState];
      continue;
    }
    if (m->kind == 'i') {
      ui_photo_draw(NSGraphicsContext.currentContext.CGContext, m);
      continue;
    }
    if (m->kind == '(') {
      [NSGraphicsContext saveGraphicsState];
      NSRectClip(CGRectStandardize(NSMakeRect(m->x, m->y, m->w, m->h)));
      deep++;
      continue;
    }
    if (m->kind == ')') {
      if (deep) { [NSGraphicsContext restoreGraphicsState]; deep--; }
      continue;
    }
    if (!set || set->color != m->color || set->much != m->much) {
      c = sketch_color(m);
      [c set];
      set = m;
    }
    if (m->kind == 'b') {   // most of a table, and no path is needed
      NSRectFillUsingOperation(CGRectStandardize(NSMakeRect(m->x, m->y, m->w, m->h)), NSCompositingOperationSourceOver);
      continue;
    }
    if (words) {
      sketch_words_draw(&held, m);
      continue;
    }
    NSBezierPath *p = [NSBezierPath bezierPath];
    p.lineCapStyle = NSLineCapStyleRound;
    p.lineJoinStyle = NSLineJoinStyleRound;
    p.lineWidth = m->size;
    double r = MAX(m->w, 0);
    switch (m->kind) {
      case 's': case 'f':
        if (!m->n) break;
        [p moveToPoint:NSMakePoint(m->at[0], m->at[1])];
        for (int j = 1; j < m->n; j++) [p lineToPoint:NSMakePoint(m->at[j * 2], m->at[j * 2 + 1])];
        if (m->kind == 'f') [p fill]; else if (m->size > 0) [p stroke];
        break;
      case 'd': case 'o':
        [p appendBezierPathWithOvalInRect:NSMakeRect(m->x - r, m->y - r, r * 2, r * 2)];
        if (m->kind == 'd') [p fill]; else if (m->size > 0) [p stroke];
        break;
      case 'w': {
        if (m->w <= 0) break;
        NSAttributedString *s = [[NSAttributedString alloc] initWithString:ui_string(m->text, strlen(m->text))
                                                                attributes:@{ NSFontAttributeName: sketch_font(m->w, m->face), NSForegroundColorAttributeName: c }];
        NSSize z = s.size;
        [s drawAtPoint:NSMakePoint(m->x - z.width * m->side / 2, m->y - z.height / 2)];
        break;
      }
    }
  }
  sketch_glyphs(&held);
  while (deep--) [NSGraphicsContext restoreGraphicsState];
}

// A drawing: as large as it says, or smaller where there is less room, and
// larger when it grows.
@interface LimenSketch : NSView
@property UiSketch *sketch;
@property BOOL grows, hears, off;
@property (weak) LimenUi *of;
@end
@implementation LimenSketch
- (BOOL)isFlipped { return YES; }
- (BOOL)isAccessibilityElement { return YES; }
- (NSSize)intrinsicContentSize { return self.sketch ? NSMakeSize(self.sketch->width, self.sketch->height) : NSMakeSize(NSViewNoIntrinsicMetric, NSViewNoIntrinsicMetric); }
- (void)dealloc { ui_sketch_free(_sketch); }
- (void)drawRect:(NSRect)dirty {
  UiSketch *k = self.sketch;
  double x = 0, y = 0, by = k ? ui_sketch_fit(k, NSWidth(self.bounds), NSHeight(self.bounds), self.grows, &x, &y) : 0;
  if (by <= 0) return;
  [NSGraphicsContext saveGraphicsState];
  NSRectClip(NSMakeRect(x, y, k->width * by, k->height * by));
  NSAffineTransform *t = [NSAffineTransform transform];
  [t translateXBy:x yBy:y];
  [t scaleBy:by];
  [t concat];
  sketch_marks(k);
  [NSGraphicsContext restoreGraphicsState];
}
- (void)mouseDown:(NSEvent *)e {
  NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
  [self hit:p];
}
- (void)hit:(NSPoint)p {
  char at[64];
  if (self.hears && !self.off && self.sketch && ui_sketch_hit(self.sketch, NSWidth(self.bounds), NSHeight(self.bounds), self.grows, p.x, p.y, at, sizeof at)) [self.of did:0 text:at];
}
@end

@implementation LimenUi
- (void)did:(int64_t)value text:(const char *)text {
  if (ui_applying) return;
  if (!strchr("bad", self.kind)) self.seq++;   // a click changes nothing
  ui_event(self.ident, self.seq, value, text);
}
- (void)act:(id)sender {
  switch (self.kind) {
    case 'k': [self did:((NSButton *)sender).state == NSControlStateValueOn text:""]; break;
    case 'o': [self did:((NSPopUpButton *)sender).indexOfSelectedItem text:""]; break;
    default: [self did:0 text:""];
  }
}
- (void)controlTextDidChange:(NSNotification *)n { [self did:0 text:((NSTextField *)n.object).stringValue.UTF8String]; }
// Enter in a field while the button it presses shows as not for use: what
// was just typed may change that, so the program says
- (BOOL)control:(NSControl *)c textView:(NSTextView *)t doCommandBySelector:(SEL)s {
  LimenWin *w = ui_win_of(c.window);
  if (w && s == @selector(insertNewline:)) ui_event(-3, 0, w.ident, "");
  return NO;
}
- (NSInteger)numberOfRowsInTableView:(NSTableView *)t { return (NSInteger)self.rows.count; }
- (CGFloat)tableView:(NSTableView *)t heightOfRow:(NSInteger)i {
  NSArray<NSString *> *p = ui_parts(self.rows[(NSUInteger)i]);
  return !p[0].length && p[2].length && ![p[2] containsString:@"\x1c"] ? 44 : UI_LINE;
}
- (NSView *)tableView:(NSTableView *)t viewForTableColumn:(NSTableColumn *)c row:(NSInteger)i {
  NSArray<NSString *> *p = ui_parts(self.rows[(NSUInteger)i]);
  // a list of texts alone has them where the others have their icons
  NSString *name = p[0].length || p[2].length ? @"line" : @"row";
  LimenLine *v = [t makeViewWithIdentifier:name owner:nil];
  if (!v) {
    v = [[LimenLine alloc] initWith:2];
    v.identifier = name;
    if ([name isEqual:@"row"]) v.beside = @[
      [v.title.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:4],
      [v.title.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-4],
      [v.title.centerYAnchor constraintEqualToAnchor:v.centerYAnchor]];
  }
  [v icon:p[0] text:p[1] note:p[2]];
  return v;
}
- (void)tableViewSelectionDidChange:(NSNotification *)n { [self did:((NSTableView *)self.inner).selectedRow text:""]; }
// What is beside a line that is drawn aside.
- (NSArray<NSTableViewRowAction *> *)tableView:(NSTableView *)t rowActionsForRow:(NSInteger)i edge:(NSTableRowActionEdge)edge {
  NSMutableArray *all = [NSMutableArray array];
  if (![self.asks containsString:@"s"] || self.off || i < 0 || (NSUInteger)i >= self.rows.count) return all;
  const char *what = edge == NSTableRowActionEdgeTrailing ? "e" : "b";
  NSString *title = self.rows[(NSUInteger)i];
  int n;
  char **f = ui_ask(self.ident, i, what, title.UTF8String, &n);
  __weak LimenUi *me = self;
  for (int k = 0; k + 3 < n; k += 4) {
    NSString *icon = ui_string(f[k], strlen(f[k])), *says = ui_string(f[k + 1], strlen(f[k + 1]));
    NSTableViewRowAction *a = [NSTableViewRowAction rowActionWithStyle:NSTableViewRowActionStyleRegular title:says handler:^(NSTableViewRowAction *a, NSInteger now) {
      LimenUi *u = me;
      if (!u) return;
      ((NSTableView *)u.inner).rowActionsVisible = NO;
      ui_took(u.ident, what, now, title.UTF8String, k / 4, says.UTF8String);
    }];
    a.image = ui_icon(icon, says);
    UiMark m = { 0 };
    if (sscanf(f[k + 2], "%d %lf", &m.color, &m.much) == 2) a.backgroundColor = sketch_color(&m);
    [all addObject:a];
  }
  ui_asked_free(f);
  return all;
}
// An editor's text or what is selected in it changed: said once for the two,
// a moment later, and of what an input method is at once that is done.
// What stands on a ground of its own is code, or as such: no language's words.
- (NSInteger)textView:(NSTextView *)t shouldSetSpellingState:(NSInteger)is range:(NSRange)r {
  if (r.location >= t.textStorage.length) return is;
  NSDictionary *a = [t.textStorage attributesAtIndex:r.location effectiveRange:NULL];
  return a[UI_GROUND] || a[NSBackgroundColorAttributeName] ? 0 : is;
}
- (void)textDidChange:(NSNotification *)n {
  [self wrote];
  if (!ui_applying) self.typed = self.seq;
}
- (void)textViewDidChangeSelection:(NSNotification *)n {
  [self wrote];
  if (self.kind == 'e') dispatch_async(dispatch_get_main_queue(), ^{ ui_selected(self); ui_offered(self); });   // once the text is laid out
}
- (void)wrote {
  if (ui_applying || self.kind != 'e') return;
  self.seq++;   // what the program says from before this is late
  if (self.telling) return;
  self.telling = YES;
  __weak LimenUi *me = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    LimenUi *u = me;
    NSTextView *t = (NSTextView *)u.inner;
    if (!u.telling) return;
    u.telling = NO;
    if (t.hasMarkedText) return;
    ui_wrote(u.ident, u.seq, u.texts, [t.string copy], t.selectedRange);
    if (u.bare) ui_event(-23, u.ident, 0, "");
    u.bare = NO;
  });
}
@end

// ---------- canvases ----------

static int ui_held(NSEvent *e) {
  NSEventModifierFlags f = e.modifierFlags;
  return (f & NSEventModifierFlagShift ? UI_SHIFT : 0) | (f & NSEventModifierFlagOption ? UI_ALT : 0) | (f & NSEventModifierFlagCommand ? UI_COMMAND : 0);
}
// A key by the name the program knows it by, or nil for one that types.
static NSString *ui_key(NSEvent *e) {
  NSString *s = e.charactersIgnoringModifiers;
  if (!s.length) return nil;
  unichar c = [s characterAtIndex:0];
  if (c >= NSF1FunctionKey && c <= NSF12FunctionKey) return [NSString stringWithFormat:@"F%d", c - NSF1FunctionKey + 1];
  switch (c) {
    case NSLeftArrowFunctionKey: return @"Left";
    case NSRightArrowFunctionKey: return @"Right";
    case NSUpArrowFunctionKey: return @"Up";
    case NSDownArrowFunctionKey: return @"Down";
    case NSHomeFunctionKey: return @"Home";
    case NSEndFunctionKey: return @"End";
    case NSPageUpFunctionKey: return @"PageUp";
    case NSPageDownFunctionKey: return @"PageDown";
    case NSDeleteFunctionKey: return @"Delete";
    case NSDeleteCharacter: case NSBackspaceCharacter: return @"Backspace";
    case NSCarriageReturnCharacter: case NSNewlineCharacter: case NSEnterCharacter: return @"Enter";
    case NSTabCharacter: case NSBackTabCharacter: return @"Tab";
    case 0x1b: return @"Escape";
  }
  return nil;
}

@class LimenCanvas;
// The field of a canvas, and the text view that edits it: one of its own, so
// that the program can have a key before the text does, with an undo of its
// own, and which writes what is typed: no curly quotes in a formula.
@interface LimenEditor : NSTextView
@property (weak) LimenCanvas *canvas;
@property NSUndoManager *undoing;
// for text that is styled: the size of its letters, how wide its lines are,
// or 0, and what hears where a press on what leads somewhere was, in bytes
@property CGFloat size, measure;
@property (copy) NSString *hint;   // what stands there while there is no text
@property (copy) void (^led)(NSUInteger at);
@property NSArray<NSValue *> *spans;   // where the parts to take by hand are, once that was asked for
@property NSTrackingArea *hover;       // where the pointer is told of, for the grips
@end
@interface LimenEdit : NSTextField
@property LimenEditor *editor;
@end
@implementation LimenEdit
@end
// One of the tabs over what the window shows: its title, and what closes it
// while the pointer is there.
@interface LimenTab : NSView
@property (weak) LimenWin *win;
@property NSInteger nth;
@property BOOL seen, over;
@property NSString *said;                  // its title as it came
@property NSTextField *title;
@property NSButton *shut;
@property (copy) void (^does)(BOOL shut);  // for one of a canvas's
@end
// A field of a canvas that has not got the keyboard: a press on it is told.
@interface LimenIdle : NSTextField
@property (copy) void (^does)(BOOL shut);
@end
@implementation LimenIdle
- (void)mouseDown:(NSEvent *)e { self.does(NO); }
- (NSView *)hitTest:(NSPoint)p { return [super hitTest:p] ? self : nil; }
- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:NSCursor.IBeamCursor]; }
- (BOOL)accessibilityPerformPress { self.does(NO); return YES; }
@end
// The ground the field is in the middle of, or what is around one with an edge.
@interface LimenPaper : NSView
@property BOOL bezel;
@end
@implementation LimenPaper
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirty { if (self.bezel) return; [ui_ink(UI_PAPER, NSColor.textBackgroundColor) set]; NSRectFill(self.bounds); }
- (void)mouseDown:(NSEvent *)e {}   // not the canvas's
@end

// ---------- a canvas with pictures in it

// Each thing such a drawing has at its top is a layer of its own: a box is
// one with a ground, and the rest are drawn once, into an image, for as long
// as they stay the same but for their place. Moving a layer is the window
// server's work, so a table that scrolls costs next to nothing here.
typedef struct {
  char *key;                        // what it draws, from its own corner
  size_t len;
  CGFloat wide, tall;               // of the image, in points
  __unsafe_unretained CALayer *layer;
  BOOL used;
} UiPiece;
@interface LimenGround : NSView {
@public
  UiPiece *pieces;
  int count;
}
@property NSMutableArray<CALayer *> *plain;   // those of the boxes
@property NSMutableArray<CALayer *> *made;    // those of the pieces, until they are in the layer
@property NSMutableArray<CALayer *> *films;   // those of the films, each named by its photo's number
@property CGFloat scale;
- (void)show:(UiSketch *)k;
- (void)forget;
@end

static BOOL sketch_pictures(const UiSketch *k) {
  for (int i = 0; k && i < k->n; i++) if (k->marks[i].kind == 'p' || (k->marks[i].kind == 'i' && ui_photo_films(k->marks[i].n))) return YES;
  return NO;
}
// Those in sight, for a film's next picture, which goes into the film's layer
// and has nothing drawn again.
static NSHashTable<LimenGround *> *ui_grounds;
static void ui_film_put(CALayer *l) {
  CFTypeRef is = ui_photo_get(l.name.longLongValue);
  if (!is) { l.contents = nil; return; }
  IOSurfaceRef of = CFGetTypeID(is) == CVPixelBufferGetTypeID() ? CVPixelBufferGetIOSurface((CVPixelBufferRef)is) : NULL;
  l.contents = of ? (__bridge id)of : (__bridge id)is;
  ui_photo_drop((void *)is);
}
static void ui_film_shown(int64_t id) {
  dispatch_async(dispatch_get_main_queue(), ^{
    NSString *name = [NSString stringWithFormat:@"%lld", (long long)id];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (LimenGround *g in ui_grounds) for (CALayer *l in g.films) if ([l.name isEqualToString:name]) ui_film_put(l);
    [CATransaction commit];
  });
}
// Where a mark can draw, or more.
static NSRect sketch_bounds(const UiMark *m) {
  double x0 = m->x, y0 = m->y, x1 = m->x, y1 = m->y, more = 1;
  switch (m->kind) {
    case 'b': case 'p': case 'i': return CGRectStandardize(NSMakeRect(m->x, m->y, m->w, m->h));
    case 'd': case 'o': more += MAX(m->w, 0) + m->size; break;
    case 's': case 'f':
      for (int i = 0; i < m->n; i++) {
        double x = m->at[i * 2], y = m->at[i * 2 + 1];
        if (!i) { x0 = x1 = x; y0 = y1 = y; }
        x0 = MIN(x0, x); x1 = MAX(x1, x); y0 = MIN(y0, y); y1 = MAX(y1, y);
      }
      more += m->size;
      break;
    case 'w': {
      if (m->w <= 0) return NSZeroRect;
      NSSize z;
      if (strpbrk(m->text, "\n\r\t")) z = [ui_string(m->text, strlen(m->text)) sizeWithAttributes:@{ NSFontAttributeName: sketch_font(m->w, m->face) }];
      else { const UiWords *s = sketch_words(m); z = NSMakeSize(s->wide, s->tall); }
      x0 = m->x - z.width * m->side / 2;
      x1 = x0 + z.width;
      y0 = m->y - z.height / 2;
      y1 = y0 + z.height;
      more += m->w / 2;   // a slanted letter, or an accent, goes past its line
    }
  }
  return NSMakeRect(x0 - more, y0 - more, x1 - x0 + more * 2, y1 - y0 + more * 2);
}
// The mark from a corner at (x, y): its numbers and its text. The caller frees it.
static char *sketch_key(const UiMark *m, double x, double y, size_t *len) {
  size_t points = m->at ? sizeof(double) * 2 * (size_t)m->n : 0, text = m->text ? (size_t)m->n : 0;
  double own[] = { m->kind, m->kind == 'p' ? 0 : m->x - x, m->kind == 'p' ? 0 : m->y - y, m->w, m->h, m->size, m->much, m->side, m->face, m->color, m->n };
  char *key = malloc(sizeof own + points + text + 1);
  if (!key) abort();
  memcpy(key, own, sizeof own);
  for (int i = 0; m->at && i < m->n; i++) {
    double p[2] = { m->at[i * 2] - x, m->at[i * 2 + 1] - y };
    memcpy(key + sizeof own + sizeof p * (size_t)i, p, sizeof p);
  }
  if (text) memcpy(key + sizeof own + points, m->text, text);
  *len = sizeof own + points + text;
  return key;
}

@implementation LimenGround
- (instancetype)init {
  if (!(self = [super initWithFrame:NSZeroRect])) return nil;
  self.plain = [NSMutableArray array];
  self.made = [NSMutableArray array];
  self.films = [NSMutableArray array];
  if (!ui_grounds) ui_grounds = [NSHashTable weakObjectsHashTable];
  [ui_grounds addObject:self];
  CALayer *l = [CALayer layer];
  l.geometryFlipped = YES;
  l.masksToBounds = YES;
  self.layer = l;   // before wantsLayer: what is in it is ours
  self.wantsLayer = YES;
  self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  return self;
}
- (void)dealloc { for (int i = 0; i < count; i++) free(pieces[i].key); free(pieces); }
- (BOOL)isFlipped { return YES; }
- (NSView *)hitTest:(NSPoint)p { return nil; }
- (BOOL)isAccessibilityElement { return NO; }
- (void)forget {
  for (int i = 0; i < count; i++) free(pieces[i].key);
  count = 0;
}
- (CGImageRef)draw:(UiMark *)m from:(NSPoint)at wide:(size_t)w tall:(size_t)h CF_RETURNS_RETAINED {
  CGColorSpaceRef space = self.window.colorSpace.CGColorSpace ?: NSColorSpace.sRGBColorSpace.CGColorSpace;
  CGContextRef g = CGBitmapContextCreate(NULL, w, h, 8, 0, space, (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
  if (!g) return NULL;
  CGContextTranslateCTM(g, 0, h);
  CGContextScaleCTM(g, self.scale, -self.scale);
  CGContextTranslateCTM(g, -at.x, -at.y);
  [NSGraphicsContext saveGraphicsState];
  NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:g flipped:YES];
  UiSketch one = { 0, 0, 1, m };
  sketch_marks(&one);
  [NSGraphicsContext restoreGraphicsState];
  CGImageRef image = CGBitmapContextCreateImage(g);
  CGContextRelease(g);
  return image;
}
- (CALayer *)layerFor:(UiMark *)m in:(NSRect)all seen:(NSRect)seen {
  size_t len;
  char *key = sketch_key(m, NSMinX(all), NSMinY(all), &len);
  UiPiece *p = NULL;
  for (int i = 0; i < count && !p; i++) if (!pieces[i].used && pieces[i].len == len && !memcmp(pieces[i].key, key, len)) p = &pieces[i];
  if (p) free(key);
  else {
    CGImageRef image = [self draw:m from:all.origin wide:(size_t)lround(NSWidth(all) * self.scale) tall:(size_t)lround(NSHeight(all) * self.scale)];
    if (!image) { free(key); return nil; }
    CALayer *l = [CALayer layer];
    l.contentsScale = self.scale;
    l.contents = (__bridge id)image;
    CGImageRelease(image);
    [self.made addObject:l];   // which keeps it
    pieces = realloc(pieces, sizeof *pieces * (size_t)(count + 1));
    if (!pieces) abort();
    p = &pieces[count++];
    *p = (UiPiece){ key, len, NSWidth(all), NSHeight(all), l, NO };
  }
  p->used = YES;
  // only the part that is seen
  p->layer.contentsRect = CGRectMake((NSMinX(seen) - NSMinX(all)) / p->wide, (NSMinY(seen) - NSMinY(all)) / p->tall, NSWidth(seen) / p->wide, NSHeight(seen) / p->tall);
  p->layer.frame = seen;
  return p->layer;
}
- (void)show:(UiSketch *)k {
  if (!self.window || !k) return;
  CGFloat scale = self.window.backingScaleFactor;
  if (scale != self.scale) { [self forget]; self.scale = scale; }
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  for (int i = 0; i < count; i++) pieces[i].used = NO;
  NSUInteger boxes = 0, films = 0;
  NSMutableArray<CALayer *> *order = [NSMutableArray array];   // from the bottom
  NSRect clips[32], clip = self.bounds;
  int deep = 0;
  for (int i = 0; i < k->n; i++) {
    UiMark *m = &k->marks[i];
    if (m->kind == '(') {
      if (deep < 32) clips[deep] = clip;
      deep++;
      clip = NSIntersectionRect(clip, CGRectStandardize(NSMakeRect(m->x, m->y, m->w, m->h)));
      continue;
    }
    if (m->kind == ')') {
      if (deep && --deep < 32) clip = clips[deep];
      continue;
    }
    NSRect all = sketch_bounds(m);
    CALayer *l;
    if (m->kind == 'b') {
      all = NSIntersectionRect(all, clip);
      if (NSIsEmptyRect(all)) continue;
      if (boxes == self.plain.count) {
        l = [CALayer layer];
        l.contentsScale = scale;
        [self.plain addObject:l];
      }
      l = self.plain[boxes++];
      l.backgroundColor = sketch_color(m).CGColor;
      l.frame = all;
    } else if (m->kind == 'i' && ui_photo_films(m->n)) {
      NSRect seen = NSIntersectionRect(all, clip);
      if (NSIsEmptyRect(seen)) continue;
      if (films == self.films.count) {
        l = [CALayer layer];
        l.contentsScale = scale;
        l.contentsGravity = kCAGravityResize;
        [self.films addObject:l];
      }
      l = self.films[films++];
      NSString *name = [NSString stringWithFormat:@"%d", m->n];
      if (![l.name isEqualToString:name]) { l.name = name; ui_film_put(l); }
      l.contentsRect = CGRectMake((NSMinX(seen) - NSMinX(all)) / NSWidth(all), (NSMinY(seen) - NSMinY(all)) / NSHeight(all), NSWidth(seen) / NSWidth(all), NSHeight(seen) / NSHeight(all));
      l.frame = seen;
    } else {
      // on whole pixels, so that its image is shown as it was drawn
      double x0, y0, x1, y1;
      if (m->kind == 'p') {
        x0 = round(NSMinX(all) * scale) / scale;
        y0 = round(NSMinY(all) * scale) / scale;
        x1 = x0 + ceil(NSWidth(all) * scale) / scale;
        y1 = y0 + ceil(NSHeight(all) * scale) / scale;
      } else {
        x0 = floor(NSMinX(all) * scale) / scale;
        y0 = floor(NSMinY(all) * scale) / scale;
        x1 = ceil(NSMaxX(all) * scale) / scale;
        y1 = ceil(NSMaxY(all) * scale) / scale;
      }
      all = NSMakeRect(x0, y0, x1 - x0, y1 - y0);
      NSRect seen = NSIntersectionRect(all, clip);
      if (NSIsEmptyRect(seen)) continue;
      UiMark at = *m;
      if (m->kind == 'p') { at.x = x0; at.y = y0; }
      l = [self layerFor:&at in:all seen:seen];
      m->inner = at.inner;   // read there, perhaps, and freed with the drawing
      if (!l) continue;
    }
    [order addObject:l];
  }
  // not zPosition, which only the window server heeds
  if (![order isEqualToArray:self.layer.sublayers ?: @[]]) self.layer.sublayers = order;
  [self.made removeAllObjects];
  while (self.plain.count > boxes) [self.plain removeLastObject];
  while (self.films.count > films) [self.films removeLastObject];
  int kept = 0;
  for (int i = 0; i < count; i++) {
    if (pieces[i].used) pieces[kept++] = pieces[i];
    else free(pieces[i].key);
  }
  count = kept;
  [CATransaction commit];
}
@end

@interface LimenCanvas : NSView <NSTextInputClient> {
@public
  UiBoard board;
}
@property UiSketch *sketch;
@property LimenGround *ground;        // what shows a drawing with pictures in it
@property BOOL off, seen;             // seen: it has had the keyboard once
@property (weak) LimenUi *of;
@property LimenPaper *paper;          // the field and its ground, while there
@property LimenEdit *edit;
@property NSMutableDictionary<NSNumber *, NSView *> *controls;
@property NSArray<NSString *> *takes;
@property NSInteger from, to;         // what the program has selected, in bytes
@property NSString *was;              // the field's text as last said or given
@property NSRange at;                 // and what is selected in it
@property BOOL changed, telling;      // since then; and it will be said
@property NSString *marked;           // what an input method has not finished
@property NSPoint last, aside;        // where the pointer was, and the menu goes
@property NSTimer *held;              // while the button is down
@property NSTimeInterval moved;
@property NSMutableDictionary<NSNumber *, NSAccessibilityElement *> *spoken;   // what a screen reader finds on it, by id
@property NSArray<NSAccessibilityElement *> *told;    // the same, in the program's order
@property BOOL listened;              // the program knows that there is such a reader
@property NSTrackingArea *over;       // where the pointer is told of, for a board that hovers
@property NSArray<NSString *> *takenBy;   // the box at its corner that moves the window: how wide and tall
- (void)focus;
- (void)shown;
- (void)tell;
- (void)pressed:(NSString *)key with:(NSEvent *)e;
@end

// ---------- styled text (limen_ui_page.h) ----------

// What the text has beside AppKit's own attributes: NSNull where it is not
// seen and a LimenDrawn on the first letter of what a picture stands for, the
// ground of its paragraphs, and that a press on it leads somewhere.

@interface LimenDrawn : NSObject {
  @public
  double w, h, drop;
  UiSketch *sketch;
}
@property NSData *of;
@end
@implementation LimenDrawn
- (void)dealloc { ui_sketch_free(sketch); }
- (NSUInteger)hash { return self.of.hash; }
- (BOOL)isEqual:(id)o {
  if (![o isKindOfClass:LimenDrawn.class]) return NO;
  LimenDrawn *d = o;
  return d->w == w && d->h == h && d->drop == drop && [d.of isEqual:self.of];
}
@end

@interface LimenWash : NSObject
@property NSColor *ground, *side;
@end
@implementation LimenWash
- (NSUInteger)hash { return self.ground.hash ^ self.side.hash; }
- (BOOL)isEqual:(id)o {
  if (![o isKindOfClass:LimenWash.class]) return NO;
  LimenWash *g = o;
  return (g.ground == self.ground || [g.ground isEqual:self.ground]) && (g.side == self.side || [g.side isEqual:self.side]);
}
@end

@interface LimenLayout : NSLayoutManager <NSLayoutManagerDelegate>
@property CGFloat up, down, between;   // the letters of a line, from its baseline, and the room under it
@end
@implementation LimenLayout
- (instancetype)init {
  if ((self = [super init])) self.delegate = self;
  return self;
}
// How much smaller a picture is, that would be wider than the lines are.
- (double)fits:(LimenDrawn *)d in:(NSTextContainer *)c {
  double wide = c.size.width - 2 * c.lineFragmentPadding;
  return d->w > wide && wide > 0 ? wide / d->w : 1;
}
// Whether a paragraph starts with letter i, after a line's end that is seen.
- (BOOL)starts:(NSUInteger)i {
  NSTextStorage *all = self.textStorage;
  if (i == 0) return YES;
  return [all.string characterAtIndex:i - 1] == '\n' && ![all attribute:UI_SHOWN atIndex:i - 1 effectiveRange:NULL];
}
- (NSUInteger)layoutManager:(NSLayoutManager *)m shouldGenerateGlyphs:(const CGGlyph *)glyphs properties:(const NSGlyphProperty *)props characterIndexes:(const NSUInteger *)at font:(NSFont *)font forGlyphRange:(NSRange)r {
  NSGlyphProperty *new = NULL;
  NSRange had = NSMakeRange(0, 0);
  id is = nil;
  for (NSUInteger i = 0; i < r.length; i++) {
    if (!NSLocationInRange(at[i], had)) is = [m.textStorage attribute:UI_SHOWN atIndex:at[i] effectiveRange:&had];
    if (!is) continue;
    if (!new) {
      new = malloc(sizeof *new * r.length);
      if (!new) abort();
      memcpy(new, props, sizeof *new * r.length);
    }
    // the first of a paragraph is a glyph with no width: one that is none would
    // go on the line before, and the paragraph lose the room before and over it
    new[i] = is == NSNull.null && ![self starts:at[i]] ? NSGlyphPropertyNull : NSGlyphPropertyControlCharacter;
  }
  if (!new) return 0;   // as they are
  [m setGlyphs:glyphs properties:new characterIndexes:at font:font forGlyphRange:r];
  free(new);
  return r.length;
}
- (LimenDrawn *)drawnAt:(NSUInteger)i {
  id is = i < self.textStorage.length ? [self.textStorage attribute:UI_SHOWN atIndex:i effectiveRange:NULL] : nil;
  return [is isKindOfClass:LimenDrawn.class] ? is : nil;
}
- (NSControlCharacterAction)layoutManager:(NSLayoutManager *)m shouldUseAction:(NSControlCharacterAction)does forControlCharacterAtIndex:(NSUInteger)i {
  if ([self drawnAt:i]) return NSControlCharacterActionWhitespace;
  BOOL unseen = i < self.textStorage.length && [self.textStorage attribute:UI_SHOWN atIndex:i effectiveRange:NULL];
  return unseen ? NSControlCharacterActionZeroAdvancement : does;
}
- (NSRect)layoutManager:(NSLayoutManager *)m boundingBoxForControlGlyphAtIndex:(NSUInteger)g forTextContainer:(NSTextContainer *)c proposedLineFragment:(NSRect)line glyphPosition:(NSPoint)p characterIndex:(NSUInteger)i {
  LimenDrawn *d = [self drawnAt:i];
  return NSMakeRect(p.x, p.y, d ? d->w * [self fits:d in:c] : 0, 1);
}
// A line has room for the pictures in it, and one of which nothing is seen
// has none but what is over and under its paragraph.
- (BOOL)layoutManager:(NSLayoutManager *)m shouldSetLineFragmentRect:(inout NSRect *)line lineFragmentUsedRect:(inout NSRect *)used baselineOffset:(inout CGFloat *)base inTextContainer:(NSTextContainer *)c forGlyphRange:(NSRange)g {
  NSTextStorage *all = m.textStorage;
  NSRange chars = [m characterRangeForGlyphRange:g actualGlyphRange:NULL];
  __block double over = 0, under = 0;
  __block BOOL hides = NO, seen = NO;
  [all enumerateAttribute:UI_SHOWN inRange:chars options:0 usingBlock:^(id is, NSRange r, BOOL *stop) {
    if (is == NSNull.null) { hides = YES; return; }
    if (!is) {
      if (r.length > 1 || [all.string characterAtIndex:r.location] != '\n') seen = YES;
      return;
    }
    LimenDrawn *d = is;
    double k = [self fits:d in:c];
    seen = YES;
    over = MAX(over, (d->h - d->drop) * k - self.up);
    under = MAX(under, d->drop * k - self.down);
  }];
  if (hides && !seen) {
    NSParagraphStyle *p = [all attribute:NSParagraphStyleAttributeName atIndex:chars.location effectiveRange:NULL];
    CGFloat room = MAX(p.paragraphSpacingBefore + p.paragraphSpacing, 0.01);
    line->size.height = used->size.height = room;
    *base = room;
    return YES;
  }
  if (over < 2) over = 0;   // no uneven lines for what is about as tall as they are
  if (under < 2) under = 0;
  // paragraphs whose ends are not seen are one line: the room is what is under the last
  NSParagraphStyle *one = nil, *end = nil;
  if (chars.length) {
    one = [all attribute:NSParagraphStyleAttributeName atIndex:chars.location effectiveRange:NULL];
    end = [all attribute:NSParagraphStyleAttributeName atIndex:NSMaxRange(chars) - 1 effectiveRange:NULL];
  }
  CGFloat more = MAX(end.paragraphSpacing - one.paragraphSpacing, 0);
  if (over + under + more == 0) return NO;
  line->size.height += over + under + more;
  used->size.height += over + under;
  *base += over;
  return YES;
}
- (void)drawBackgroundForGlyphRange:(NSRange)g atPoint:(NSPoint)o {
  NSTextStorage *all = self.textStorage;
  NSTextContainer *c = self.textContainers.firstObject;
  NSRange chars = [self characterRangeForGlyphRange:g actualGlyphRange:NULL];
  [all enumerateAttribute:UI_GROUND inRange:chars options:NSAttributedStringEnumerationLongestEffectiveRangeNotRequired usingBlock:^(LimenWash *b, NSRange r, BOOL *stop) {
    if (!b) return;
    NSRange whole;
    [all attribute:UI_GROUND atIndex:r.location longestEffectiveRange:&whole inRange:NSMakeRange(0, all.length)];
    if (r.location != whole.location && r.location != chars.location) return;   // it is drawn already
    NSRange of = [self glyphRangeForCharacterRange:whole actualCharacterRange:NULL];
    if (!of.length) return;
    NSRect first = [self lineFragmentRectForGlyphAtIndex:of.location effectiveRange:NULL];
    NSRect last = [self lineFragmentRectForGlyphAtIndex:NSMaxRange(of) - 1 effectiveRange:NULL];
    NSRect in = NSMakeRect(o.x + c.lineFragmentPadding, o.y + NSMinY(first), c.size.width - 2 * c.lineFragmentPadding, NSMaxY(last) - NSMinY(first));
    if (b.ground) {
      [b.ground set];
      if (b.side) NSRectFillUsingOperation(in, NSCompositingOperationSourceOver);
      else [[NSBezierPath bezierPathWithRoundedRect:in xRadius:6 yRadius:6] fill];
    }
    if (b.side) {
      [b.side set];
      NSRectFillUsingOperation(NSMakeRect(NSMinX(in), NSMinY(in), 3, NSHeight(in)), NSCompositingOperationSourceOver);
    }
  }];
  [super drawBackgroundForGlyphRange:g atPoint:o];
}
// The ground of some words is no taller than they are, and rounded.
- (void)fillBackgroundRectArray:(const NSRect *)rects count:(NSUInteger)n forCharacterRange:(NSRange)r color:(NSColor *)color {
  NSColor *own = r.location < self.textStorage.length ? [self.textStorage attribute:NSBackgroundColorAttributeName atIndex:r.location effectiveRange:NULL] : nil;
  if (![own isEqual:color]) {
    // what is selected is in the program's accent in a window behind others too
    if (ui_has_ink(UI_ACCENT) && ([color isEqual:NSColor.unemphasizedSelectedContentBackgroundColor] || [color isEqual:NSColor.unemphasizedSelectedTextBackgroundColor])) {
      color = [ui_ink(UI_ACCENT, nil) colorWithAlphaComponent:0.28];
      [color set];
    }
    [super fillBackgroundRectArray:rects count:n forCharacterRange:r color:color];
    return;
  }
  [color set];
  for (NSUInteger i = 0; i < n; i++) {
    NSRect in = NSInsetRect(rects[i], -1, 0);
    if (NSHeight(in) > 3 * self.between) in.size.height -= self.between;
    [[NSBezierPath bezierPathWithRoundedRect:in xRadius:3 yRadius:3] fill];
  }
}
- (void)drawGlyphsForGlyphRange:(NSRange)g atPoint:(NSPoint)o {
  [super drawGlyphsForGlyphRange:g atPoint:o];
  NSTextContainer *c = self.textContainers.firstObject;
  NSRange chars = [self characterRangeForGlyphRange:g actualGlyphRange:NULL];
  [self.textStorage enumerateAttribute:UI_SHOWN inRange:chars options:0 usingBlock:^(id is, NSRange r, BOOL *stop) {
    if (![is isKindOfClass:LimenDrawn.class]) return;
    LimenDrawn *d = is;
    double k = [self fits:d in:c];
    NSUInteger i = [self glyphIndexForCharacterAtIndex:r.location];
    NSRect line = [self lineFragmentRectForGlyphAtIndex:i effectiveRange:NULL];
    NSPoint at = [self locationForGlyphAtIndex:i];
    [NSGraphicsContext saveGraphicsState];
    CGContextRef to = NSGraphicsContext.currentContext.CGContext;
    CGContextTranslateCTM(to, o.x + NSMinX(line) + at.x, o.y + NSMinY(line) + at.y - (d->h - d->drop) * k);
    CGContextScaleCTM(to, k, k);
    sketch_marks(d->sketch);
    [NSGraphicsContext restoreGraphicsState];
  }];
}
@end

static NSDictionary *ui_writing(LimenEditor *t);
@implementation LimenEditor
// What is typed beside a sign that is not seen is seen.
- (void)setTypingAttributes:(NSDictionary<NSAttributedStringKey, id> *)had {
  NSMutableDictionary *a = [had mutableCopy];
  [a removeObjectsForKeys:@[UI_SHOWN, UI_LEADS, NSCursorAttributeName, NSBackgroundColorAttributeName]];
  [super setTypingAttributes:a];
}
// Lines are no wider than `measure`, in the middle.
- (void)margins:(CGFloat)wide {
  if (self.size <= 0) return;
  CGFloat pad = self.textContainer.lineFragmentPadding, least = ui_has_parts(self) ? 46 : 20;   // room for the grips
  NSSize want = NSMakeSize(floor((self.measure > 0 ? MAX((wide - self.measure) / 2, least) : least) - pad), 22);
  if (!NSEqualSizes(self.textContainerInset, want)) self.textContainerInset = want;
}
- (void)setFrameSize:(NSSize)z {
  [self margins:z.width];
  [super setFrameSize:z];
}
- (void)drawRect:(NSRect)dirty {
  // which leaves only the text's own column to draw in
  [NSGraphicsContext saveGraphicsState];
  [super drawRect:dirty];
  [NSGraphicsContext restoreGraphicsState];
  if (self.led) ui_arrows(self);
  if (!self.hint.length || self.textStorage.length) return;
  NSMutableDictionary *a = [ui_writing(self) mutableCopy];
  a[NSForegroundColorAttributeName] = NSColor.placeholderTextColor;
  NSPoint o = self.textContainerOrigin;
  CGFloat pad = self.textContainer.lineFragmentPadding;
  [self.hint drawInRect:NSMakeRect(o.x + pad, o.y, self.textContainer.size.width - 2 * pad, CGFLOAT_MAX) withAttributes:a];
}
// The grip of the part that the pointer is over.
- (void)updateTrackingAreas {
  [super updateTrackingAreas];
  if (!self.led) return;
  if (self.hover) [self removeTrackingArea:self.hover];
  self.hover = [[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect owner:self userInfo:nil];
  [self addTrackingArea:self.hover];
}
- (void)mouseMoved:(NSEvent *)e {
  [super mouseMoved:e];
  if (self.led) ui_grip(self, e);
}
- (void)mouseExited:(NSEvent *)e {
  if (e.trackingArea == self.hover) ui_grip(self, nil); else [super mouseExited:e];
}
// The hint goes with the first letter, and is back with the last.
- (void)didChangeText {
  [super didChangeText];
  self.spans = nil;
  if (self.led) ui_grip(self, nil);
  if (self.hint.length) self.needsDisplay = YES;
}
- (void)mouseDown:(NSEvent *)e {
  NSEventModifierFlags held = NSEventModifierFlagShift | NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl;
  if (self.led && e.clickCount == 1 && !(e.modifierFlags & held)) {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil], o = self.textContainerOrigin;
    p.x -= o.x;
    p.y -= o.y;
    NSLayoutManager *m = self.layoutManager;
    NSUInteger g = [m glyphIndexForPoint:p inTextContainer:self.textContainer];
    if (g < m.numberOfGlyphs && NSPointInRect(p, [m boundingRectForGlyphRange:NSMakeRange(g, 1) inTextContainer:self.textContainer])) {
      NSUInteger i = [m characterIndexForGlyphAtIndex:g];
      NSRange whole;
      if (i < self.textStorage.length && [self.textStorage attribute:UI_LEADS atIndex:i longestEffectiveRange:&whole inRange:NSMakeRange(0, self.textStorage.length)]) {
        [self.window makeFirstResponder:self];
        self.led([[self.string substringToIndex:whole.location] lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
        return;
      }
    }
  }
  [super mouseDown:e];
}
// Files and pictures, pasted or dropped, that the program has a use for.
- (void)paste:(id)sender {
  if (ui_gives(self, UI_BOARD)) ui_give(self, UI_BOARD); else [super paste:sender];
}
- (NSArray<NSPasteboardType> *)acceptableDragTypes {
  NSArray *had = [super acceptableDragTypes], *more = @[NSPasteboardTypeFileURL, NSPasteboardTypePNG, NSPasteboardTypeTIFF];
  return self.fieldEditor ? had : [had arrayByAddingObjectsFromArray:more];
}
- (NSDragOperation)dragOperationForDraggingInfo:(id<NSDraggingInfo>)d type:(NSPasteboardType)type {
  return ui_gives(self, d.draggingPasteboard) ? NSDragOperationCopy : [super dragOperationForDraggingInfo:d type:type];
}
- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)d { return ui_gives(self, d.draggingPasteboard) || [super prepareForDragOperation:d]; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)d {
  if (!ui_gives(self, d.draggingPasteboard)) return [super performDragOperation:d];
  NSUInteger at = [self characterIndexForInsertionAtPoint:[self convertPoint:d.draggingLocation fromView:nil]];
  [self.window makeFirstResponder:self];
  self.selectedRange = NSMakeRange(at, 0);
  ui_give(self, d.draggingPasteboard);
  return YES;
}
- (NSUndoManager *)undoManager {
  if (!self.undoing) self.undoing = [[NSUndoManager alloc] init];
  return self.undoing;
}
- (void)undo:(id)sender { if (self.undoManager.canUndo) [self.undoManager undo]; }
- (void)redo:(id)sender { if (self.undoManager.canRedo) [self.undoManager redo]; }
- (BOOL)validateMenuItem:(NSMenuItem *)it {
  if (it.action == @selector(undo:)) return self.undoManager.canUndo;
  if (it.action == @selector(redo:)) return self.undoManager.canRedo;
  if (it.action == @selector(paste:) && ui_gives(self, UI_BOARD)) return YES;
  return [super validateMenuItem:it];
}
// As wide as what shows it, whatever width either began with: a bar that takes
// room, as a mouse brings, leaves the text less.
- (void)resizeWithOldSuperviewSize:(NSSize)was {
  [super resizeWithOldSuperviewSize:was];
  NSView *clip = self.superview;
  if (!self.fieldEditor && [clip isKindOfClass:NSClipView.class] && NSWidth(self.frame) != NSWidth(clip.bounds))
    [self setFrameSize:NSMakeSize(NSWidth(clip.bounds), NSHeight(self.frame))];
}
- (void)keyDown:(NSEvent *)e {
  if (self.led && !self.hasMarkedText && !(e.modifierFlags & (NSEventModifierFlagShift | NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl)) && ui_offer_key(self, ui_key(e))) return;
  LimenCanvas *c = self.canvas;
  // a key that ends or moves in what an input method is at is that one's
  if (c && !self.hasMarkedText) {
    NSString *k = ui_key(e) ?: (ui_held(e) & UI_COMMAND ? nil : e.characters);
    if (k.length && [c.takes containsObject:k]) { [c pressed:k with:e]; return; }
  }
  [super keyDown:e];
}
@end

// A part of the drawing as a screen reader finds it. It stays the same one
// while its id does, so that the reader keeps its place.
@interface LimenSpoken : NSAccessibilityElement
@property (weak) LimenCanvas *canvas;
@property int which;
@property char what;
@property NSRect at;
@property BOOL here;                  // the reader is at it
@end
@implementation LimenSpoken
- (id)accessibilityParent { return self.canvas; }
- (NSRect)accessibilityFrame {
  LimenCanvas *c = self.canvas;
  return c.window ? [c.window convertRectToScreen:[c convertRect:self.at toView:nil]] : NSZeroRect;
}
- (BOOL)isAccessibilitySelectorAllowed:(SEL)s {
  if (s == @selector(accessibilityPerformPress)) return self.what != 'p' && self.what != 'h' && self.what != 'i' && !self.canvas.off;
  return [super isAccessibilitySelectorAllowed:s];
}
- (BOOL)accessibilityPerformPress {
  LimenCanvas *c = self.canvas;
  if (!c || ![self isAccessibilitySelectorAllowed:_cmd]) return NO;
  [c tell];
  ui_board_control(&c->board, UI_REACHED, self.which);
  return YES;
}
- (BOOL)isAccessibilityFocused { return self.here; }
- (void)setAccessibilityFocused:(BOOL)on {
  LimenCanvas *c = self.canvas;
  if (!c || on == self.here) return;
  for (LimenSpoken *s in c.told) s.here = NO;
  self.here = on;
  if (on) ui_board_control(&c->board, UI_SOUGHT, self.which);
}
@end

@implementation LimenCanvas
- (instancetype)init {
  if (!(self = [super initWithFrame:NSZeroRect])) return nil;
  self.wantsLayer = YES;
  self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
  // since macOS 14 a view draws outside itself unless it says so
  if ([self respondsToSelector:NSSelectorFromString(@"setClipsToBounds:")]) [self setValue:@YES forKey:@"clipsToBounds"];
  self.layer.masksToBounds = YES;
  self.focusRingType = NSFocusRingTypeNone;
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(edited:) name:NSTextViewDidChangeSelectionNotification object:nil];
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(edited:) name:NSTextDidChangeNotification object:nil];
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(recolour:) name:NSSystemColorsDidChangeNotification object:nil];
  return self;
}
- (void)dealloc {
  [NSNotificationCenter.defaultCenter removeObserver:self];
  [_held invalidate];
  ui_sketch_free(_sketch);
}
- (BOOL)isFlipped { return YES; }
- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return self.told.count || self.controls.count || self.edit ? NSAccessibilityGroupRole : [super accessibilityRole]; }
// Its buttons and its field, and then the parts of the drawing. The program
// hears that somebody asks, and gives those only then.
- (NSArray *)accessibilityChildren {
  if (!self.listened) {
    self.listened = YES;
    __weak LimenCanvas *me = self;
    dispatch_async(dispatch_get_main_queue(), ^{
      LimenCanvas *c = me;
      if (!c) return;
      ui_board_flush(&c->board);
      ui_event(c->board.id, 0, UI_LISTENED, "");
    });
  }
  return [[super accessibilityChildren] ?: @[] arrayByAddingObjectsFromArray:self.told ?: @[]];
}
- (id)accessibilityHitTest:(NSPoint)at {
  id over = [super accessibilityHitTest:at];
  if (over && over != self) return over;
  for (LimenSpoken *s in self.told.reverseObjectEnumerator) if (NSPointInRect(at, s.accessibilityFrame)) return s;
  return over;
}
- (void)spoken:(NSArray<NSString *> *)f {
  NSMutableDictionary<NSNumber *, NSAccessibilityElement *> *now = [NSMutableDictionary dictionary];
  NSMutableArray<NSAccessibilityElement *> *all = [NSMutableArray array];
  for (NSUInteger i = 0; i + UI_SPOKEN <= f.count; i += UI_SPOKEN) {
    NSNumber *which = @(f[i].intValue);
    if (now[which]) continue;
    LimenSpoken *s = (LimenSpoken *)self.spoken[which];
    if (!s) {
      s = [[LimenSpoken alloc] init];
      s.canvas = self;
      s.which = which.intValue;
    }
    s.at = NSMakeRect(f[i + 1].doubleValue, f[i + 2].doubleValue, MAX(f[i + 3].doubleValue, 0), MAX(f[i + 4].doubleValue, 0));
    s.what = (char)[f[i + 5] characterAtIndex:0];
    NSString *text = f[i + 6], *holds = f[i + 7];
    switch (s.what) {
      case 'h': s.accessibilityRole = @"AXHeading"; break;
      case 'l': s.accessibilityRole = NSAccessibilityLinkRole; break;
      case 'b': s.accessibilityRole = NSAccessibilityButtonRole; break;
      case 't': s.accessibilityRole = NSAccessibilityCheckBoxRole; break;
      case 'f': s.accessibilityRole = NSAccessibilityTextFieldRole; break;
      case 'i': s.accessibilityRole = NSAccessibilityImageRole; break;
      default: s.accessibilityRole = NSAccessibilityStaticTextRole;
    }
    // a text is what it holds, and has no name beside that
    s.accessibilityLabel = s.what == 'p' ? nil : text;
    s.accessibilityValue = s.what == 'p' ? text : s.what == 't' ? @(holds.intValue) : s.what == 'f' ? holds : nil;
    now[which] = s;
    [all addObject:s];
  }
  BOOL other = ![self.told ?: @[] isEqual:all];
  self.spoken = now;
  self.told = all;
  if (other) NSAccessibilityPostNotification(self, NSAccessibilityLayoutChangedNotification);
}
- (void)recolour:(NSNotification *)n { [self again]; }
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [self again]; self.paper.needsDisplay = YES; [self styled]; }
// The style is the window's, and the app's until there is one.
- (void)styled {
  NSAppearance *a = self.window ? self.effectiveAppearance : NSApp.effectiveAppearance;
  ui_board_style(&board, [[a bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqual:NSAppearanceNameDarkAqua]);
}
- (void)viewDidChangeBackingProperties { [super viewDidChangeBackingProperties]; [self again]; }
// Every colour or pixel may be another now.
- (void)again { [self.ground forget]; [self shown]; }
// The drawing is another, or is to be shown again.
- (void)shown {
  if (!sketch_pictures(self.sketch)) {
    [self.ground removeFromSuperview];
    self.ground = nil;
    self.needsDisplay = YES;
    return;
  }
  if (!self.ground) {
    self.ground = [[LimenGround alloc] init];
    self.ground.frame = self.bounds;
    [self addSubview:self.ground positioned:NSWindowBelow relativeTo:nil];
    self.needsDisplay = YES;   // nothing of its own any more
  }
  // the colours are those of the style the window has
  [self.effectiveAppearance performAsCurrentDrawingAppearance:^{ [self.ground show:self.sketch]; }];
}
- (BOOL)wantsUpdateLayer { return self.ground != nil; }
- (void)updateLayer { self.layer.contents = nil; }
- (void)setFrameSize:(NSSize)z {
  [super setFrameSize:z];
  [self shown];
  [self styled];
  ui_board_size(&board, z.width, z.height);
}
- (void)viewDidMoveToWindow {
  [super viewDidMoveToWindow];
  if (!self.window) { [self.held invalidate]; self.held = nil; }
  else [self shown];
}
- (void)drawRect:(NSRect)dirty {
  if (!self.sketch) return;
  [NSGraphicsContext saveGraphicsState];
  NSRectClip(self.bounds);
  sketch_marks(self.sketch);
  [NSGraphicsContext restoreGraphicsState];
}

// ---------- the keyboard

// While the field is there it has the keyboard, also after a click beside it.
- (BOOL)acceptsFirstResponder { return !self.off && !self.edit; }
- (BOOL)resignFirstResponder {
  if (self.marked) { self.marked = nil; [self.inputContext discardMarkedText]; }
  return [super resignFirstResponder];
}
- (BOOL)editing { return self.edit && self.edit.currentEditor && self.window.firstResponder == self.edit.currentEditor; }
- (void)focus {
  if (!self.window || self.off) return;
  if (!self.edit) {
    if (self.window.firstResponder != self) [self.window makeFirstResponder:self];
  } else if (!self.editing) {
    BOOL was = ui_applying;
    ui_applying = YES;   // taking the keyboard selects all, which the user did not
    [self.window makeFirstResponder:self.edit];
    [self select];
    ui_applying = was;
  }
}
- (void)pressed:(NSString *)key with:(NSEvent *)e {
  [self tell];
  ui_board_text(&board, UI_PRESSED, 0, e ? ui_held(e) : 0, 0, key.UTF8String);
}
- (void)keyDown:(NSEvent *)e {
  if (self.off) return;
  if (!self.marked) {
    NSString *k = ui_key(e);
    if (k) { [self pressed:k with:e]; return; }
    // a shortcut that no menu has
    if (ui_held(e) & UI_COMMAND) { [super keyDown:e]; return; }
  }
  // the rest goes through the input methods, dead keys too: insertText: below
  [self interpretKeyEvents:@[e]];
}
- (void)insertText:(id)text replacementRange:(NSRange)r {
  NSString *s = [text isKindOfClass:NSAttributedString.class] ? ((NSAttributedString *)text).string : text;
  self.marked = nil;
  // a key that types nothing can come as a character of its own
  unichar c = s.length ? [s characterAtIndex:0] : 0;
  if (c < 0x20 || c == 0x7f || (c >= 0xf700 && c <= 0xf7ff)) return;
  NSEvent *e = NSApp.currentEvent;
  if (!self.off) [self pressed:s with:e.type == NSEventTypeKeyDown ? e : nil];
}
- (void)doCommandBySelector:(SEL)s {}
- (void)setMarkedText:(id)text selectedRange:(NSRange)at replacementRange:(NSRange)r {
  NSString *s = [text isKindOfClass:NSAttributedString.class] ? ((NSAttributedString *)text).string : text;
  self.marked = s.length ? s : nil;
}
- (void)unmarkText { self.marked = nil; }
- (BOOL)hasMarkedText { return self.marked != nil; }
- (NSRange)markedRange { return self.marked ? NSMakeRange(0, self.marked.length) : NSMakeRange(NSNotFound, 0); }
- (NSRange)selectedRange { return NSMakeRange(self.marked.length, 0); }
- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText { return @[]; }
- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)r actualRange:(NSRangePointer)a { return nil; }
- (NSUInteger)characterIndexForPoint:(NSPoint)p { return NSNotFound; }
// where an input method shows its choices: by the last click
- (NSRect)firstRectForCharacterRange:(NSRange)r actualRange:(NSRangePointer)a {
  return [self.window convertRectToScreen:[self convertRect:NSMakeRect(self.last.x, self.last.y, 1, 16) toView:nil]];
}

// ---------- the pointer

- (NSPoint)place:(NSEvent *)e { return [self convertPoint:e.locationInWindow fromView:nil]; }
// up in the place of the title bar a press is the canvas's all the same
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (void)mouseDown:(NSEvent *)e {
  if (self.off) return;
  if (e.modifierFlags & NSEventModifierFlagControl) { [self rightMouseDown:e]; return; }
  // one that is off passes a press on
  for (NSView *v in self.controls.allValues) if (NSPointInRect([self place:e], v.frame)) return;
  if (self.takenBy && NSPointInRect([self place:e], NSMakeRect(0, 0, self.takenBy[0].doubleValue, self.takenBy[1].doubleValue))) {
    // as the title bar it is in the place of
    if (e.clickCount == 2) [self.window performZoom:nil]; else [self.window performWindowDragWithEvent:e];
    return;
  }
  [self focus];
  [self tell];
  self.last = [self place:e];
  self.moved = NSProcessInfo.processInfo.systemUptime;
  ui_board_down(&board, self.last.x, self.last.y, (int)e.clickCount, ui_held(e));
  // held still outside, it says where it is again and again
  [self.held invalidate];
  __weak LimenCanvas *me = self;
  self.held = [NSTimer timerWithTimeInterval:0.04 repeats:YES block:^(NSTimer *t) {
    LimenCanvas *c = me;
    if (!c) { [t invalidate]; return; }
    if (!(NSEvent.pressedMouseButtons & 1)) { [c released]; return; }   // it went up unseen
    if (!NSPointInRect(c.last, c.bounds) && NSProcessInfo.processInfo.systemUptime - c.moved > 0.03) ui_board_move(&c->board, c.last.x, c.last.y);
  }];
  [NSRunLoop.mainRunLoop addTimer:self.held forMode:NSRunLoopCommonModes];
}
- (void)mouseDragged:(NSEvent *)e {
  if (!self.held) return;
  self.last = [self place:e];
  self.moved = NSProcessInfo.processInfo.systemUptime;
  ui_board_move(&board, self.last.x, self.last.y);
}
- (void)mouseUp:(NSEvent *)e {
  if (!self.held) return;
  self.last = [self place:e];
  [self released];
}
- (void)released {
  [self.held invalidate];
  self.held = nil;
  ui_board_at(&board, UI_UP, self.last.x, self.last.y);
  // let go outside, where nothing says that it left
  if (!NSPointInRect(self.last, self.bounds)) ui_board_unhover(&board);
}
// The pointer with no button down, for a board that hovers.
- (void)hovers:(BOOL)on {
  ui_board_hovers(&board, on);
  if (self.over) [self removeTrackingArea:self.over];
  self.over = on ? [[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect owner:self userInfo:nil] : nil;
  if (on) [self addTrackingArea:self.over];
}
- (void)hover:(NSEvent *)e {
  if (self.off || self.held) return;
  NSPoint at = [self place:e];
  for (NSView *v in self.controls.allValues) if (NSPointInRect(at, v.frame)) { ui_board_unhover(&board); return; }
  if (NSPointInRect(at, self.bounds)) ui_board_hover(&board, at.x, at.y); else ui_board_unhover(&board);
}
- (void)mouseMoved:(NSEvent *)e { if (self.over) [self hover:e]; else [super mouseMoved:e]; }
- (void)mouseEntered:(NSEvent *)e { if (self.over && e.trackingArea == self.over) [self hover:e]; else [super mouseEntered:e]; }
- (void)mouseExited:(NSEvent *)e { if (!self.over || e.trackingArea != self.over) [super mouseExited:e]; else if (!self.held) ui_board_unhover(&board); }
- (void)rightMouseDown:(NSEvent *)e {
  if (self.off) return;
  [self focus];
  [self tell];
  self.last = self.aside = [self place:e];
  ui_board_at(&board, UI_ASIDE, self.aside.x, self.aside.y);
}
- (void)scrollWheel:(NSEvent *)e {
  if (self.off) { [super scrollWheel:e]; return; }
  // a wheel counts lines, a trackpad points, those of its momentum too
  double by = e.hasPreciseScrollingDeltas ? 1 : 16, x = -e.scrollingDeltaX * by, y = -e.scrollingDeltaY * by;
  // fingers never go quite straight
  if (fabs(y) > 2 * fabs(x)) x = 0; else if (fabs(x) > 2 * fabs(y)) y = 0;
  NSPoint at = [self place:e];
  ui_board_over(&board, at.x, at.y);
  ui_board_wheel(&board, x, y);
}

// ---------- the field

// What the program says of it: its place, what is selected, its face, its
// text and the keys the program takes; or nothing, and it goes. `late` when
// the user has changed it since the program last heard.
- (void)place:(NSArray<NSString *> *)f late:(BOOL)late {
  if (f.count < 9) {
    if (!self.edit) return;
    // the keyboard comes back, unless the user took it elsewhere
    BOOL mine = self.editing || self.window.firstResponder == self.window;
    LimenPaper *paper = self.paper;
    self.edit.editor.canvas = nil;
    self.edit = nil;
    self.paper = nil;
    self.changed = NO;
    if (mine) [self focus];
    [paper removeFromSuperview];
    return;
  }
  BOOL bezel = (f[6].intValue & 8) != 0;
  if (self.edit && self.paper.bezel != bezel) [self place:@[] late:NO];
  BOOL new = !self.edit;
  if (new) {
    LimenEdit *e = [[LimenEdit alloc] init];
    e.bezeled = bezel;
    if (bezel) e.bezelStyle = NSTextFieldRoundedBezel;
    else {
      e.bordered = NO;
      e.drawsBackground = NO;
      e.focusRingType = NSFocusRingTypeNone;
    }
    e.cell.usesSingleLineMode = YES;
    e.cell.wraps = NO;
    e.cell.scrollable = YES;
    LimenEditor *t = [[LimenEditor alloc] initWithFrame:NSZeroRect];
    t.fieldEditor = YES;
    t.richText = NO;
    t.allowsUndo = YES;
    t.automaticQuoteSubstitutionEnabled = NO;
    t.automaticDashSubstitutionEnabled = NO;
    t.automaticTextReplacementEnabled = NO;
    t.automaticSpellingCorrectionEnabled = NO;
    t.canvas = self;
    e.editor = t;
    self.edit = e;
    self.paper = [[LimenPaper alloc] init];
    self.paper.bezel = bezel;
    [self.paper addSubview:e];
    [self addSubview:self.paper];
  }
  LimenEdit *e = self.edit;
  NSFont *font = sketch_font(13, f[6].intValue & 7);
  if (![e.font isEqual:font]) e.font = font;
  NSRect r = CGRectStandardize(NSMakeRect(f[0].doubleValue, f[1].doubleValue, f[2].doubleValue, f[3].doubleValue));
  if (bezel) e.controlSize = NSHeight(r) >= 28 ? NSControlSizeLarge : NSControlSizeRegular;
  CGFloat tall = ceil(e.cell.cellSize.height), ring = bezel ? 4 : 0;   // the ring is around it
  self.paper.frame = NSInsetRect(r, -ring, -ring);
  e.frame = NSMakeRect(ring, ring + floor((NSHeight(r) - tall) / 2), NSWidth(r), tall);
  if (![e.placeholderString ?: @"" isEqual:f[8]]) e.placeholderString = f[8];
  self.takes = [f subarrayWithRange:NSMakeRange(9, f.count - 9)];
  if (new || !late) {
    self.from = f[4].integerValue;
    self.to = f[5].integerValue;
    NSTextView *t = (NSTextView *)e.currentEditor;
    if (![t ? t.string : e.stringValue isEqual:f[7]]) {
      e.stringValue = f[7];
      [e.editor.undoManager removeAllActions];
    }
    self.was = f[7];
    self.changed = NO;
    if (t) [self select];
  }
  // it takes the keyboard as it comes, and not from another widget after
  if (new && self.window) [self focus];
}

// ---------- its buttons and tabs

static char ui_style, ui_made;   // of a control: its style, and when it came
// One pressed: what was typed before goes first.
- (void)control:(int)which closes:(BOOL)closes {
  NSEvent *e = NSApp.currentEvent;
  BOOL second = (e.type == NSEventTypeLeftMouseDown || e.type == NSEventTypeLeftMouseUp) && e.clickCount > 1;
  NSNumber *made = objc_getAssociatedObject(self.controls[@(which)], &ui_made);
  if (second && e.timestamp - made.doubleValue < NSEvent.doubleClickInterval) return;   // the first was for another
  [self tell];
  ui_board_control(&board, closes ? UI_CLOSED : UI_CLICKED, which);
}
- (void)clicked:(NSButton *)b { b.state = [b.identifier isEqual:@"on"] ? NSControlStateValueOn : NSControlStateValueOff; [self control:(int)b.tag closes:NO]; }
- (NSView *)made:(int)which style:(char)style {
  __weak LimenCanvas *me = self;
  if (style == 't') {
    LimenTab *t = [[LimenTab alloc] init];
    t.does = ^(BOOL shut) { [me control:which closes:shut]; };
    return t;
  }
  if (style == 'f') {
    LimenIdle *i = [[LimenIdle alloc] init];
    i.editable = NO;
    i.selectable = NO;
    i.bezeled = YES;
    i.bezelStyle = NSTextFieldRoundedBezel;
    i.cell.usesSingleLineMode = YES;
    i.cell.lineBreakMode = NSLineBreakByTruncatingTail;
    i.font = [NSFont systemFontOfSize:13];
    i.does = ^(BOOL shut) { [me control:which closes:NO]; };
    return i;
  }
  NSButton *b = [NSButton buttonWithTitle:@"" target:self action:@selector(clicked:)];
  b.tag = which;
  b.refusesFirstResponder = YES;
  b.lineBreakMode = NSLineBreakByTruncatingTail;
  if (style == 'q') {
    b.bezelStyle = NSBezelStyleRecessed;
    [b setButtonType:NSButtonTypePushOnPushOff];
    b.showsBorderOnlyWhileMouseInside = YES;
  }
  return b;
}
// A button over what moves under it is of glass. Before macOS 26 a plain one
// would let the letters under it through, so it gets a ground.
- (void)floats:(NSButton *)b {
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
  if (@available(macOS 26.0, *)) {
    if (b.bezelStyle != NSBezelStyleGlass) b.bezelStyle = NSBezelStyleGlass;
    return;
  }
#endif
  b.wantsLayer = YES;
  b.layer.cornerRadius = 6;
  [self.effectiveAppearance performAsCurrentDrawingAppearance:^{ b.layer.backgroundColor = NSColor.windowBackgroundColor.CGColor; }];
}
// They stay what they are from one view to the next, by their ids.
- (void)controls:(NSArray<NSString *> *)f {
  NSMutableDictionary<NSNumber *, NSView *> *old = self.controls, *now = [NSMutableDictionary dictionary];
  for (NSUInteger i = 0; i + UI_CONTROL <= f.count; i += UI_CONTROL) {
    int which = f[i].intValue, flags = f[i + 8].intValue;
    char style = (char)[f[i + 5] characterAtIndex:0];
    NSString *text = f[i + 6], *icon = f[i + 7], *kind = f[i + 5];
    NSView *v = old[@(which)];
    if (!v || ![objc_getAssociatedObject(v, &ui_style) isEqual:kind]) {
      [v removeFromSuperview];
      v = [self made:which style:style];
      objc_setAssociatedObject(v, &ui_style, kind, OBJC_ASSOCIATION_COPY);
      objc_setAssociatedObject(v, &ui_made, @(NSProcessInfo.processInfo.systemUptime), OBJC_ASSOCIATION_RETAIN);
      [self addSubview:v];
    }
    [old removeObjectForKey:@(which)];
    now[@(which)] = v;
    NSRect r = NSMakeRect(f[i + 1].doubleValue, f[i + 2].doubleValue, MAX(f[i + 3].doubleValue, 0), MAX(f[i + 4].doubleValue, 0));
    if (style == 't') {
      LimenTab *t = (LimenTab *)v;
      t.seen = (flags & 1) != 0;
      t.title.stringValue = text;
      t.toolTip = text.length ? text : f[i + 9];   // one that the program draws has its name there
      t.needsDisplay = YES;
      t.frame = r;
      continue;
    }
    if (style == 'f') {   // where place:late: has the real one
      LimenIdle *t = (LimenIdle *)v;
      t.controlSize = NSHeight(r) >= 28 ? NSControlSizeLarge : NSControlSizeRegular;
      t.stringValue = text;
      t.placeholderString = f[i + 9];
      CGFloat tall = ceil(t.cell.cellSize.height);
      t.frame = NSMakeRect(NSMinX(r), NSMinY(r) + floor((NSHeight(r) - tall) / 2), NSWidth(r), tall);
      continue;
    }
    NSButton *b = (NSButton *)v;
    BOOL words = !icon.length || flags & 4;
    NSControlSize size = NSHeight(r) >= 28 ? NSControlSizeLarge : NSHeight(r) >= 20 ? NSControlSizeRegular : NSControlSizeSmall;
    if (b.controlSize != size) b.controlSize = size;
    b.font = [NSFont systemFontOfSize:style == 'q' && size != NSControlSizeSmall ? 12 : [NSFont systemFontSizeForControlSize:size]];
    if (![b.title isEqual:words ? text : @""]) b.title = words ? text : @"";
    b.image = icon.length ? ui_icon(icon, text) : nil;
    b.imagePosition = !icon.length ? NSNoImage : words ? NSImageLeading : NSImageOnly;
    b.toolTip = words ? nil : text;
    b.accessibilityLabel = text;
    b.enabled = !(flags & 2);
    b.identifier = flags & 1 ? @"on" : nil;
    if (style == 'q') b.contentTintColor = flags & 1 ? nil : ui_soft();
    if (style == 'm') b.bezelColor = ui_ink(UI_ACCENT, NSColor.controlAccentColor);
    if (flags & 8) [self floats:b];
    b.state = flags & 1 ? NSControlStateValueOn : NSControlStateValueOff;
    b.frame = [b frameForAlignmentRect:r];
  }
  for (NSView *v in old.allValues) [v removeFromSuperview];
  self.controls = now;
}
- (void)select {
  NSTextView *t = (NSTextView *)self.edit.currentEditor;
  if (!t) return;
  NSUInteger a = ui_units(t.string, MIN(self.from, self.to)), b = ui_units(t.string, MAX(self.from, self.to));
  self.at = NSMakeRange(a, b - a);
  if (!NSEqualRanges(t.selectedRange, self.at)) t.selectedRange = self.at;
  [t scrollRangeToVisible:NSMakeRange(ui_units(t.string, self.to), 0)];
}
// The text or what is selected changed. The two come one after the other, so
// the program hears of both a moment later, and of what an input method is
// at once that is done.
- (void)edited:(NSNotification *)n {
  NSTextView *t = (NSTextView *)self.edit.currentEditor;
  if (ui_applying || !t || n.object != t) return;
  if (!self.changed && NSEqualRanges(t.selectedRange, self.at) && [t.string isEqual:self.was]) return;
  self.of.seq++;   // what the program says from before this is late
  self.changed = YES;
  if (self.telling) return;
  self.telling = YES;
  __weak LimenCanvas *me = self;
  dispatch_async(dispatch_get_main_queue(), ^{ LimenCanvas *c = me; c.telling = NO; [c tell]; });
}
- (void)tell {
  NSTextView *t = (NSTextView *)self.edit.currentEditor;
  if (!self.changed || !t || t.hasMarkedText) return;
  self.changed = NO;
  self.was = [t.string copy];
  self.at = t.selectedRange;
  ui_board_text(&board, UI_EDITED, self.of.seq, ui_bytes(self.was, self.at.location), ui_bytes(self.was, NSMaxRange(self.at)), self.was.UTF8String);
}
@end

// ---------- the keys for text

// Cut, copy, paste and the rest are the text's while the user is in one,
// though the program's menus have the same keys; elsewhere the program's.
// What such a key does to a text, or NULL for another key.
static SEL ui_text_does(NSString *key, NSEventModifierFlags with) {
  with &= NSEventModifierFlagCommand | NSEventModifierFlagShift | NSEventModifierFlagOption | NSEventModifierFlagControl;
  key = key.lowercaseString;
  if (with == (NSEventModifierFlagCommand | NSEventModifierFlagShift) && [key isEqual:@"z"]) return NSSelectorFromString(@"redo:");
  if (with != NSEventModifierFlagCommand) return NULL;
  if ([key isEqual:@"x"]) return @selector(cut:);
  if ([key isEqual:@"c"]) return @selector(copy:);
  if ([key isEqual:@"v"]) return @selector(paste:);
  if ([key isEqual:@"a"]) return @selector(selectAll:);
  if ([key isEqual:@"z"]) return NSSelectorFromString(@"undo:");
  return NULL;
}
// Is the user in a text that it is for? One to read is only copied.
static BOOL ui_in_text(SEL does) {
  NSText *t = (NSText *)NSApp.keyWindow.firstResponder;
  if (!does || ![t isKindOfClass:NSText.class]) return NO;
  return t.editable || (t.selectable && (does == @selector(copy:) || does == @selector(selectAll:)));
}

@implementation LimenWindow
- (id)windowWillReturnFieldEditor:(NSWindow *)x toObject:(id)client {
  return [client isKindOfClass:LimenEdit.class] ? ((LimenEdit *)client).editor : nil;
}
- (BOOL)windowShouldClose:(NSWindow *)x {   // the program closes it
  LimenWin *w = ui_win_of(x);
  if (w) ui_event(0, 0, w.ident, "");
  return NO;
}
- (void)windowDidBecomeKey:(NSNotification *)n {
  LimenWin *w = ui_win_of(n.object);
  if (w) ui_bar(w);
}
// Quit, from the menu, the Dock or a logout: the window closes and the
// program ends as it sees fit
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)a {
  if (ui_window) ui_event(0, 0, 0, "");
  return NSTerminateCancel;
}
- (void)chosen:(NSMenuItem *)it {
  SEL does = ui_text_does(it.keyEquivalent, it.keyEquivalentModifierMask);
  if (ui_in_text(does)) { [NSApp sendAction:does to:nil from:it]; return; }
  ui_event(-4, ui_front, it.tag, ((NSString *)it.representedObject).UTF8String);
}
// a line of the menu that the other button brought up
- (void)picked:(NSMenuItem *)it { ui_event(-7, ui_asked, it.tag, ((NSString *)it.representedObject).UTF8String); }
- (BOOL)applicationSupportsSecureRestorableState:(NSApplication *)a { return YES; }
@end

// ---------- widgets ----------

// A list's or a text's own ground: rounded, a shade off the window's.
static void ui_ground(NSScrollView *s) {
  s.borderType = NSNoBorder;
  s.drawsBackground = YES;
  s.backgroundColor = NSColor.quaternarySystemFillColor;
  s.wantsLayer = YES;
  s.layer.cornerRadius = UI_ROUND;
  s.layer.masksToBounds = YES;
}
// The bar beside what is selected in an editor. It stands in the text where it
// hides none of it: over the first line selected, under the last, or under the
// end of a paragraph that is near. With no such room it is over the first line
// or, at the text's top, under the last.
@interface LimenBar : NSView
@property (weak) LimenWin *win;
@property NSArray<NSString *> *as;
@property NSStackView *row;
@end
@implementation LimenBar
- (BOOL)isFlipped { return YES; }
- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:NSCursor.arrowCursor]; }
- (void)mouseDown:(NSEvent *)e {}   // not the text's
- (void)updateLayer {
  self.layer.backgroundColor = ui_raised(0.09, 0.03, NSColor.windowBackgroundColor).CGColor;
  self.layer.borderColor = NSColor.separatorColor.CGColor;
}
- (BOOL)wantsUpdateLayer { return YES; }
- (void)pressed:(NSButton *)b {
  ui_event(-10, self.win.ident, b.tag, b.toolTip.UTF8String);
}
- (void)holds:(NSArray<NSString *> *)f {
  if ([self.as isEqual:f]) return;
  self.as = f;
  for (NSView *k in [self.row.arrangedSubviews copy]) [k removeFromSuperview];
  for (NSUInteger i = 0; i * 4 + 3 < f.count; i++) {
    if ([f[i * 4] isEqual:@"-"]) {
      NSBox *line = [[NSBox alloc] init];
      line.boxType = NSBoxSeparator;
      [line.widthAnchor constraintEqualToConstant:1].active = YES;
      [line.heightAnchor constraintEqualToConstant:12].active = YES;
      [self.row addArrangedSubview:line];
      continue;
    }
    NSButton *b = [NSButton buttonWithImage:ui_icon(f[i * 4 + 1], f[i * 4 + 2]) ?: [[NSImage alloc] init] target:self action:@selector(pressed:)];
    // the program says which are on, and a bezel would hide their colour
    [b setButtonType:NSButtonTypeMomentaryChange];
    b.bordered = NO;
    b.wantsLayer = YES;
    b.layer.cornerRadius = 5;
    b.imagePosition = NSImageOnly;
    b.toolTip = f[i * 4 + 2];
    b.accessibilityLabel = f[i * 4 + 2];
    b.tag = (NSInteger)i;
    b.refusesFirstResponder = YES;   // the text keeps the keys
    b.enabled = [f[i * 4 + 3] containsString:@"u"];
    BOOL on = [f[i * 4 + 3] containsString:@"t"];
    b.accessibilityValue = @(on);
    b.contentTintColor = on ? ui_ink(UI_ACCENT, NSColor.controlAccentColor) : NSColor.labelColor;
    if (on) b.layer.backgroundColor = [ui_ink(UI_ACCENT, NSColor.controlAccentColor) colorWithAlphaComponent:0.16].CGColor;
    [b.widthAnchor constraintEqualToConstant:25].active = YES;
    [b.heightAnchor constraintEqualToConstant:20].active = YES;
    [self.row addArrangedSubview:b];
  }
}
@end
// How far right `at`, which is in the text container, has to begin to have
// nothing written in it: where it does already, or after the lines it is on.
static CGFloat ui_bare_from(NSTextView *t, NSRect at) {
  NSLayoutManager *m = t.layoutManager;
  __block CGFloat from = NSMinX(at);
  at.size.width = MAX(NSWidth(at), t.textContainer.size.width - from);   // what it could move onto too
  NSRange g = [m glyphRangeForBoundingRect:at inTextContainer:t.textContainer];
  [m enumerateLineFragmentsForGlyphRange:g usingBlock:^(NSRect r, NSRect used, NSTextContainer *c, NSRange line, BOOL *stop) {
    if (NSMaxX(used) < from) return;
    // the letters themselves: a line's rectangle has the room around it too
    NSUInteger i = [m characterIndexForGlyphAtIndex:line.location];
    if (i >= t.textStorage.length || [t.string characterAtIndex:i] == '\n') return;
    NSFont *font = [t.textStorage attribute:NSFontAttributeName atIndex:i effectiveRange:NULL] ?: t.font;
    CGFloat base = NSMinY(r) + [m locationForGlyphAtIndex:line.location].y;
    if (base - font.capHeight < NSMaxY(at) && base - font.descender > NSMinY(at)) from = NSMaxX(used) + 4;
  }];
  return from;
}
static void ui_selected(LimenUi *u) {
  NSTextView *t = (NSTextView *)u.inner;
  LimenWin *w = ui_win_of(t.window);
  LimenBar *bar = nil;
  for (NSView *k in t.subviews) if ([k isKindOfClass:LimenBar.class]) bar = (LimenBar *)k;
  NSRange r = t.selectedRange;
  BOOL on = w.marks.count && r.length && !t.hasMarkedText;
  if (!on) { bar.hidden = YES; return; }
  if (!bar) {
    bar = [[LimenBar alloc] init];
    bar.wantsLayer = YES;
    bar.layer.cornerRadius = 8;
    bar.layer.borderWidth = 1;
    NSShadow *shade = [[NSShadow alloc] init];
    shade.shadowColor = [NSColor.blackColor colorWithAlphaComponent:0.22];
    shade.shadowBlurRadius = 10;
    shade.shadowOffset = NSMakeSize(0, -3);
    bar.shadow = shade;
    bar.row = [[NSStackView alloc] init];
    bar.row.spacing = 1;
    bar.row.edgeInsets = NSEdgeInsetsMake(3, 4, 3, 4);
    [bar addSubview:bar.row];
    [t addSubview:bar];
  }
  bar.win = w;
  [bar holds:w.marks];
  NSSize z = bar.row.fittingSize;
  // where the first and the last line selected are
  NSLayoutManager *m = t.layoutManager;
  NSRange g = [m glyphRangeForCharacterRange:r actualCharacterRange:NULL];
  if (!g.length) { bar.hidden = YES; return; }
  NSRange line;
  NSRect first = [m lineFragmentUsedRectForGlyphAtIndex:g.location effectiveRange:&line];
  CGFloat x = NSMinX([m boundingRectForGlyphRange:NSMakeRange(g.location, 1) inTextContainer:t.textContainer]);
  NSRect last = [m lineFragmentUsedRectForGlyphAtIndex:NSMaxRange(g) - 1 effectiveRange:&line];
  NSPoint o = t.textContainerOrigin;
  NSRect seen = t.visibleRect;
  NSRange whole = [m glyphRangeForCharacterRange:[t.string paragraphRangeForRange:NSMakeRange(NSMaxRange(r) - 1, 0)] actualCharacterRange:NULL];
  NSRect end = whole.length ? [m lineFragmentUsedRectForGlyphAtIndex:NSMaxRange(whole) - 1 effectiveRange:NULL] : last;
  CGFloat y = NSMinY(first) + o.y - z.height - 4, under = NSMaxY(last) + o.y + 4;
  if (y < NSMinY(seen) + 4) y = under;
  if (y + z.height > NSMaxY(seen) - 4) y = NSMinY(seen) + 8;   // both ends are out of sight
  x = MAX(MIN(x + o.x, NSMaxX(seen) - z.width - 10), NSMinX(seen) + 6);
  // it may begin anywhere along what is selected
  CGFloat most = MAX(x, MIN(NSMaxX([m boundingRectForGlyphRange:g inTextContainer:t.textContainer]) + o.x, NSMaxX(seen) - z.width - 10));
  CGFloat rooms[] = {y, under, NSMaxY(end) + o.y + 3};
  for (int i = 0; i < 3; i++) {
    CGFloat at = rooms[i];
    if (at < NSMinY(seen) + 4 || at + z.height > NSMaxY(seen) - 4 || at > under + 60) continue;
    CGFloat from = ui_bare_from(t, NSMakeRect(x - o.x, at - o.y, z.width, z.height)) + o.x;
    if (from > most) continue;
    x = from;
    y = at;
    break;
  }
  bar.frame = NSMakeRect(x, y, z.width, z.height);
  bar.row.frame = bar.bounds;
  bar.hidden = NO;
  [t.window invalidateCursorRectsForView:bar];
}
static void ui_marks(LimenWin *w, NSArray<NSString *> *f) {
  w.marks = f;
  for (LimenUi *u in ui_all.allValues) if (u.kind == 'e' && u.inner.window == w.window) ui_selected(u);
}
// What is offered at the caret of an editor: a list in the text, under the
// caret's line, or over it where there is no room. The text keeps the keys, and
// gives those that move in the list and choose.
@interface LimenOffers : NSView
@property (weak) LimenWin *win;
@property NSArray<NSString *> *as;
@property NSArray<LimenLine *> *lines;
@end
static void ui_offer(LimenWin *w, NSInteger i);
@implementation LimenOffers
- (BOOL)isFlipped { return YES; }
- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:NSCursor.arrowCursor]; }
- (BOOL)wantsUpdateLayer { return YES; }
- (void)updateLayer {
  self.layer.backgroundColor = ui_raised(0.09, 0.03, NSColor.windowBackgroundColor).CGColor;
  self.layer.borderColor = NSColor.separatorColor.CGColor;
  for (NSUInteger i = 0; i < self.lines.count; i++)
    self.lines[i].layer.backgroundColor = (NSInteger)i == self.win.offer ? [NSColor.labelColor colorWithAlphaComponent:0.08].CGColor : nil;
}
- (void)mouseDown:(NSEvent *)e {
  NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
  for (NSUInteger i = 0; i < self.lines.count; i++) if (NSPointInRect(p, self.lines[i].frame)) { ui_offer(self.win, (NSInteger)i); return; }
}
- (NSView *)hitTest:(NSPoint)p { return [super hitTest:p] ? self : nil; }
- (void)holds:(NSArray<NSString *> *)f {
  if ([self.as isEqual:f]) return;
  self.as = f;
  for (LimenLine *l in self.lines) [l removeFromSuperview];
  NSMutableArray *all = [NSMutableArray array];
  for (NSUInteger i = 0; i * 3 + 2 < f.count; i++) {
    LimenLine *l = [[LimenLine alloc] initWith:6];
    [l icon:f[i * 3] text:f[i * 3 + 1] note:f[i * 3 + 2]];
    l.frame = NSMakeRect(4, 4 + 28 * (CGFloat)i, 272, 28);
    l.wantsLayer = YES;
    l.layer.cornerRadius = 6;
    [self addSubview:l];
    [all addObject:l];
  }
  self.lines = all;
}
@end
static LimenOffers *ui_offers_in(NSTextView *t) {
  for (NSView *k in t.subviews) if ([k isKindOfClass:LimenOffers.class]) return (LimenOffers *)k;
  return nil;
}
static void ui_offered(LimenUi *u) {
  NSTextView *t = (NSTextView *)u.inner;
  LimenWin *w = ui_win_of(t.window);
  LimenOffers *list = ui_offers_in(t);
  if (!w.offers.count || t.hasMarkedText) { list.hidden = YES; return; }
  if (!list) {
    list = [[LimenOffers alloc] init];
    list.wantsLayer = YES;
    list.layer.cornerRadius = 9;
    list.layer.borderWidth = 1;
    NSShadow *under = [[NSShadow alloc] init];
    under.shadowColor = [NSColor.blackColor colorWithAlphaComponent:0.22];
    under.shadowBlurRadius = 10;
    under.shadowOffset = NSMakeSize(0, -3);
    list.shadow = under;
    [t addSubview:list];
  }
  list.win = w;
  [list holds:w.offers];
  NSRect at = [t convertRect:[t.window convertRectFromScreen:[t firstRectForCharacterRange:NSMakeRange(NSMaxRange(t.selectedRange), 0) actualRange:NULL]] fromView:nil];
  NSRect seen = t.visibleRect;
  NSSize z = NSMakeSize(280, 8 + 28 * (CGFloat)list.lines.count);
  CGFloat y = NSMaxY(at) + 6;
  if (y + z.height > NSMaxY(seen) && NSMinY(at) - z.height - 6 >= NSMinY(seen)) y = NSMinY(at) - z.height - 6;
  list.frame = NSMakeRect(MAX(MIN(NSMinX(at) - 8, NSMaxX(seen) - z.width - 10), NSMinX(seen) + 6), y, z.width, z.height);
  list.hidden = NO;
  list.needsDisplay = YES;
  [t.window invalidateCursorRectsForView:list];
}
static void ui_offers(LimenWin *w, NSArray<NSString *> *f) {
  w.offers = f;
  w.offer = 0;
  for (LimenUi *u in ui_all.allValues) {
    if (u.kind != 'e' || u.inner.window != w.window) continue;
    if (!f.count) ui_offered(u);
    else dispatch_async(dispatch_get_main_queue(), ^{ if (u.inner.window) ui_offered(u); });   // once the text is laid out
  }
}
// `i` is chosen, or none with -1: the list goes, and the program is told.
static void ui_offer(LimenWin *w, NSInteger i) {
  NSString *title = i >= 0 && (NSUInteger)i * 3 + 1 < w.offers.count ? w.offers[(NSUInteger)i * 3 + 1] : @"";
  ui_offers(w, @[]);
  ui_event(-11, w.ident, i, title.UTF8String);
}
static BOOL ui_offer_key(NSTextView *t, NSString *key) {
  LimenWin *w = ui_win_of(t.window);
  NSInteger n = (NSInteger)w.offers.count / 3;
  if (!n || !key) return NO;
  if ([key isEqual:@"Down"]) w.offer = (w.offer + 1) % n;
  else if ([key isEqual:@"Up"]) w.offer = (w.offer + n - 1) % n;
  else if ([key isEqual:@"Enter"] || [key isEqual:@"Tab"]) { ui_offer(w, w.offer); return YES; }
  else if ([key isEqual:@"Escape"]) { ui_offer(w, -1); return YES; }
  else return NO;
  ui_offers_in(t).needsDisplay = YES;
  return YES;
}
// ---------- the parts of a text, by hand ----------

// Beside the part that the pointer is over, in the margin: a grip to take it
// by, and an arrow for one that folds. One that is folded has its arrow always.
@interface LimenGrip : NSView
@property (weak) LimenEditor *of;
@property NSInteger nth;                   // which part, by its place among them
@property BOOL held, moved;
@property NSView *line, *veil;             // where it would go, and over what is taken
@property NSInteger to;                    // the byte of the part it goes before, or -1
@end
static BOOL ui_has_parts(NSTextView *t) {
  LimenWin *w = t.window ? ui_win_of(t.window) : nil;
  return w.parts.count >= 3;
}
// The letters of part i, or none when the text is another by now. All are found
// at once, until the text or its parts change.
static NSRange ui_part(NSTextView *v, NSArray<NSString *> *f, NSInteger i) {
  LimenEditor *t = (LimenEditor *)v;
  if (!t.spans) {
    const char *bytes = t.string.UTF8String ?: "";
    size_t n = strlen(bytes);
    NSUInteger *at = malloc(sizeof *at * (n + 1));
    if (!at) abort();
    for (size_t b = 0, k = 0; b <= n; b++) {
      at[b] = k;
      if (b < n && ((unsigned char)bytes[b] & 0xC0) != 0x80) k += (unsigned char)bytes[b] >= 0xF0 ? 2 : 1;
    }
    NSMutableArray<NSValue *> *all = [NSMutableArray array];
    for (NSUInteger k = 0; k * 3 + 2 < f.count; k++) {
      long long a = f[k * 3].longLongValue, z = f[k * 3 + 1].longLongValue;
      BOOL there = a >= 0 && z >= a && a < (long long)n;
      [all addObject:[NSValue valueWithRange:there ? NSMakeRange(at[a], at[MIN(z, (long long)n)] - at[a]) : NSMakeRange(NSNotFound, 0)]];
    }
    free(at);
    t.spans = all;
  }
  return (NSUInteger)i < t.spans.count ? t.spans[(NSUInteger)i].rangeValue : NSMakeRange(NSNotFound, 0);
}
// Where part r is in the view: its top, its bottom, and in *middle that of its
// first line's letters.
static NSRect ui_part_rect(NSTextView *t, NSRange r, CGFloat *middle) {
  NSLayoutManager *m = t.layoutManager;
  NSPoint o = t.textContainerOrigin;
  NSRange g = [m glyphRangeForCharacterRange:NSMakeRange(r.location, MAX(r.length, 1)) actualCharacterRange:NULL];
  if (!g.length) return NSZeroRect;
  NSRect first = [m lineFragmentRectForGlyphAtIndex:g.location effectiveRange:NULL];
  NSRect last = [m lineFragmentRectForGlyphAtIndex:NSMaxRange(g) - 1 effectiveRange:NULL];
  CGFloat base = NSMinY(first) + [m locationForGlyphAtIndex:g.location].y + o.y;
  // the letters that are seen first, past a sign that is not
  NSUInteger i = r.location;
  while (i + 1 < NSMaxRange(r) && [t.textStorage attribute:UI_SHOWN atIndex:i effectiveRange:NULL] == NSNull.null) i++;
  NSFont *font = [t.textStorage attribute:NSFontAttributeName atIndex:i effectiveRange:NULL] ?: t.font;
  id drawn = [t.textStorage attribute:UI_SHOWN atIndex:i effectiveRange:NULL];
  CGFloat up = [drawn isKindOfClass:LimenDrawn.class] ? ((LimenDrawn *)drawn)->h - ((LimenDrawn *)drawn)->drop : 0;
  CGFloat mid = up > 40 ? base - up + 12 : base - font.xHeight / 2;
  if (middle) *middle = mid;
  CGFloat top = MAX(NSMinY(first) + o.y, mid - MAX(font.pointSize, 14));
  return NSMakeRect(o.x + NSMinX(first), top, NSWidth(first), MAX(NSMaxY(last) + o.y - top, 1));
}
static CGFloat ui_text_left(NSTextView *t) { return t.textContainerOrigin.x + t.textContainer.lineFragmentPadding; }
static void ui_chevron(CGFloat x, CGFloat y, BOOL down, NSColor *color) {
  NSBezierPath *p = [NSBezierPath bezierPath];
  if (down) { [p moveToPoint:NSMakePoint(x - 3.5, y - 1.8)]; [p lineToPoint:NSMakePoint(x, y + 1.8)]; [p lineToPoint:NSMakePoint(x + 3.5, y - 1.8)]; }
  else { [p moveToPoint:NSMakePoint(x - 1.8, y - 3.5)]; [p lineToPoint:NSMakePoint(x + 1.8, y)]; [p lineToPoint:NSMakePoint(x - 1.8, y + 3.5)]; }
  p.lineWidth = 1.5;
  p.lineCapStyle = NSLineCapStyleRound;
  p.lineJoinStyle = NSLineJoinStyleRound;
  [color set];
  [p stroke];
}
// The arrows of what is folded, drawn with the text.
static void ui_arrows(LimenEditor *t) {
  LimenWin *w = t.window ? ui_win_of(t.window) : nil;
  NSArray<NSString *> *f = w.parts;
  for (NSUInteger i = 0; i * 3 + 2 < f.count; i++) {
    if (![f[i * 3 + 2] isEqual:@"-"]) continue;
    NSRange r = ui_part(t, f, (NSInteger)i);
    if (r.location == NSNotFound) continue;
    CGFloat mid;
    NSRect at = ui_part_rect(t, r, &mid);
    if (NSIntersectsRect(NSInsetRect(at, 0, -20), t.visibleRect)) ui_chevron(ui_text_left(t) - 12, mid, NO, NSColor.secondaryLabelColor);
  }
}
static LimenGrip *ui_grip_in(NSTextView *t) {
  for (NSView *k in t.subviews) if ([k isKindOfClass:LimenGrip.class]) return (LimenGrip *)k;
  return nil;
}
// Puts the grip beside the part at the pointer, or away with nil.
static void ui_grip(LimenEditor *t, NSEvent *e) {
  LimenGrip *g = ui_grip_in(t);
  if (g.held) return;
  LimenWin *w = t.window ? ui_win_of(t.window) : nil;
  NSArray<NSString *> *f = w.parts;
  if (!e || f.count < 3 || t.hasMarkedText) { g.hidden = YES; return; }
  NSPoint p = [t convertPoint:e.locationInWindow fromView:nil];
  NSInteger is = -1;
  CGFloat mid = 0;
  for (NSUInteger i = 0; i * 3 + 2 < f.count; i++) {
    NSRange r = ui_part(t, f, (NSInteger)i);
    if (r.location == NSNotFound) break;
    CGFloat m;
    NSRect at = ui_part_rect(t, r, &m);
    if (NSMinY(at) > p.y) break;
    if (p.y < NSMaxY(at)) { is = (NSInteger)i; mid = m; }   // the innermost
  }
  if (is < 0 || !NSPointInRect(p, t.visibleRect)) { g.hidden = YES; return; }
  if (!g) {
    g = [[LimenGrip alloc] init];
    g.of = t;
    [t addSubview:g];
  }
  g.nth = is;
  NSRect to = NSMakeRect(ui_text_left(t) - 42, round(mid - 11), 40, 22);
  if (!NSEqualRects(g.frame, to)) g.frame = to;
  g.hidden = NO;
  g.needsDisplay = YES;
  [t.window invalidateCursorRectsForView:g];
}
@implementation LimenGrip
- (BOOL)isFlipped { return YES; }
- (void)resetCursorRects {
  [self addCursorRect:NSMakeRect(0, 0, 21, 22) cursor:NSCursor.openHandCursor];
  [self addCursorRect:NSMakeRect(21, 0, 19, 22) cursor:NSCursor.arrowCursor];
}
- (NSArray<NSString *> *)parts { return ui_win_of(self.window).parts; }
- (NSString *)fold { NSArray *f = self.parts; return (NSUInteger)self.nth * 3 + 2 < f.count ? f[(NSUInteger)self.nth * 3 + 2] : @""; }
- (void)drawRect:(NSRect)dirty {
  [NSColor.tertiaryLabelColor set];
  for (int i = 0; i < 6; i++) [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(8 + 5 * (i % 2), 5 + 5 * (i / 2), 2.4, 2.4)] fill];
  // what is folded has its arrow drawn with the text
  if ([self.fold isEqual:@"+"]) ui_chevron(30, 11, YES, NSColor.secondaryLabelColor);
}
- (int64_t)from { return [self.parts[(NSUInteger)self.nth * 3] longLongValue]; }
- (void)mouseDown:(NSEvent *)e {
  if ((NSUInteger)self.nth * 3 + 2 >= self.parts.count) return;
  NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
  if (p.x > 21) {
    if (self.fold.length) ui_event(-16, ui_win_of(self.window).ident, self.from, "fold");
    return;
  }
  self.held = YES;
  self.moved = NO;
}
- (void)mouseDragged:(NSEvent *)e {
  if (!self.held) return;
  LimenEditor *t = self.of;
  NSArray<NSString *> *f = self.parts;
  if ((NSUInteger)self.nth * 3 + 2 >= f.count) return [self rest];
  NSRange own = ui_part(t, f, self.nth);
  if (own.location == NSNotFound) return [self rest];
  [t autoscroll:e];
  CGFloat y = [t convertPoint:e.locationInWindow fromView:nil].y, near = CGFLOAT_MAX, at = 0, x = ui_text_left(t);
  NSRect mine = ui_part_rect(t, own, NULL);
  if (!self.moved) {
    self.moved = YES;
    NSView *veil = [[NSView alloc] initWithFrame:mine];
    veil.wantsLayer = YES;
    veil.layer.backgroundColor = [ui_ink(UI_PAPER, NSColor.textBackgroundColor) colorWithAlphaComponent:0.6].CGColor;
    NSView *line = [[NSView alloc] init];
    line.wantsLayer = YES;
    line.layer.backgroundColor = ui_ink(UI_ACCENT, NSColor.controlAccentColor).CGColor;
    line.layer.cornerRadius = 1.5;
    [t addSubview:veil];
    [t addSubview:line];
    self.veil = veil;
    self.line = line;
    [NSCursor.closedHandCursor push];
  }
  // before each part but those in it, and after them all
  self.to = -1;
  CGFloat end = 0;
  for (NSUInteger i = 0; i * 3 + 2 < f.count; i++) {
    NSRange r = ui_part(t, f, (NSInteger)i);
    if (r.location == NSNotFound) break;
    NSRect is = ui_part_rect(t, r, NULL);
    end = MAX(end, NSMaxY(is));
    if (r.location > own.location && r.location < NSMaxRange(own)) continue;
    if (fabs(NSMinY(is) - y) >= near) continue;
    near = fabs(NSMinY(is) - y);
    self.to = f[i * 3].integerValue;
    at = NSMinY(is);
    NSParagraphStyle *p = [t.textStorage attribute:NSParagraphStyleAttributeName atIndex:r.location effectiveRange:NULL];
    x = ui_text_left(t) + p.firstLineHeadIndent;
  }
  if (fabs(end - y) < near || y > end) { self.to = -1; at = end; x = ui_text_left(t); }
  CGFloat right = ui_text_left(t) + t.textContainer.size.width - 2 * t.textContainer.lineFragmentPadding;
  self.line.frame = NSMakeRect(x, at - 1.5, MAX(right - x, 20), 3);
  self.frame = NSMakeRect(NSMinX(self.frame), round(y - 11), NSWidth(self.frame), NSHeight(self.frame));
}
- (void)rest {
  if (self.moved) [NSCursor pop];
  self.held = self.moved = NO;
  [self.line removeFromSuperview];
  [self.veil removeFromSuperview];
  self.line = self.veil = nil;
  self.hidden = YES;
}
- (void)mouseUp:(NSEvent *)e {
  if (!self.held) return;
  LimenEditor *t = self.of;
  NSArray<NSString *> *f = self.parts;
  BOOL moved = self.moved, there = (NSUInteger)self.nth * 3 + 2 < f.count;
  [self rest];
  if (!there) return;
  if (moved) {
    if (self.to != self.from) ui_event(-16, ui_win_of(self.window).ident, self.from, [NSString stringWithFormat:@"move %ld", (long)self.to].UTF8String);
    return;
  }
  // pressed alone it selects its part
  NSRange own = ui_part(t, f, self.nth);
  if (own.location == NSNotFound) return;
  [self.window makeFirstResponder:t];
  t.selectedRange = own;
}
@end
static void ui_take_parts(LimenWin *w, NSArray<NSString *> *f) {
  BOOL had = w.parts.count >= 3;
  w.parts = f;
  for (LimenUi *u in ui_all.allValues) {
    if (u.kind != 'e' || u.inner.window != w.window) continue;
    LimenEditor *t = (LimenEditor *)u.inner;
    t.spans = nil;
    ui_grip(t, nil);
    if (had != (f.count >= 3)) [t margins:NSWidth(t.frame)];
    t.needsDisplay = YES;
  }
}
// ---------- files that are dropped or pasted ----------

// The files there, when all of them end as the program says.
static NSArray<NSURL *> *ui_given_files(LimenWin *w, NSPasteboard *b) {
  NSArray<NSURL *> *all = [b readObjectsForClasses:@[NSURL.class] options:@{ NSPasteboardURLReadingFileURLsOnlyKey: @YES }];
  for (NSURL *u in all) if (![w.kinds containsObject:u.pathExtension.lowercaseString]) return nil;
  return all.count ? all : nil;
}
// Whether there is a picture and no text that it goes with: a table copied from
// another program has both, and a browser's picture only its address.
static BOOL ui_given_picture(LimenWin *w, NSPasteboard *b) {
  if (![w.kinds containsObject:@"png"] || [b.types containsObject:NSPasteboardTypeFileURL]) return NO;
  if (![b availableTypeFromArray:@[NSPasteboardTypePNG, NSPasteboardTypeTIFF]]) return NO;
  NSString *s = [[b stringForType:NSPasteboardTypeString] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  return !s.length || (([s hasPrefix:@"http://"] || [s hasPrefix:@"https://"]) && [s rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location == NSNotFound);
}
static BOOL ui_gives(NSTextView *t, NSPasteboard *b) {
  LimenWin *w = t.window ? ui_win_of(t.window) : nil;
  return w.kinds.count && !t.fieldEditor && t.editable && (ui_given_files(w, b) || ui_given_picture(w, b));
}
// Says which they are, after what the text says of its caret.
static void ui_give(NSTextView *t, NSPasteboard *b) {
  LimenWin *w = ui_win_of(t.window);
  NSMutableArray<NSString *> *ids = [NSMutableArray array], *out = [NSMutableArray array];
  for (NSURL *u in ui_given_files(w, b)) {
    int fd = open(u.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY);
    struct stat st;
    if (fd >= 0 && (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode))) { close(fd); fd = -1; }
    // one outside the sandbox, which the helper asks the user about
    if (fd < 0) { if (u.path) [out addObject:u.path]; continue; }
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK);
    [ids addObject:@(ui_files_keep('f', fd, strdup(u.lastPathComponent.UTF8String ?: "file"))).stringValue];
  }
  if (!ids.count && !out.count && ui_given_picture(w, b)) {
    NSData *d = [b dataForType:NSPasteboardTypePNG];
    if (!d) d = [[NSBitmapImageRep imageRepWithData:[b dataForType:NSPasteboardTypeTIFF]] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    if (d.length) {
      int id = ui_files_keep('f', -1, strdup("picture.png"));
      char *own = malloc(d.length);
      if (!own) abort();
      memcpy(own, d.bytes, d.length);
      pthread_mutex_lock(&uf_mu);
      uf_files[id].data = own;
      uf_files[id].size = (int64_t)d.length;
      pthread_mutex_unlock(&uf_mu);
      [ids addObject:@(id).stringValue];
    }
  }
  int which = w.ident;
  void (^say)(void) = ^{
    if (ids.count) ui_event(-15, which, 0, [ids componentsJoinedByString:@" "].UTF8String); else NSBeep();
  };
  if (!out.count) { dispatch_async(dispatch_get_main_queue(), say); return; }
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSString *paths = [out componentsJoinedByString:@"\n"];
    for (const char *kind = "g";; kind = "h") {
      int64_t id = limen_ui_pick(kind, "", paths.UTF8String, "");
      if (*limen_ui_file_kind(id) != 'f') break;
      [ids addObject:@(id).stringValue];
    }
    dispatch_async(dispatch_get_main_queue(), say);
  });
}
static NSScrollView *scrolled(NSView *x, BOOL frame) {
  NSScrollView *s = [[NSScrollView alloc] init];
  s.hasVerticalScroller = YES;
  s.autohidesScrollers = YES;
  s.borderType = NSNoBorder;
  s.drawsBackground = NO;
  if (frame) ui_ground(s);
  s.documentView = x;
  if (frame) {
    [s.heightAnchor constraintGreaterThanOrEqualToConstant:120].active = YES;
    [s.widthAnchor constraintGreaterThanOrEqualToConstant:120].active = YES;
  }
  return s;
}
// The fonts of an editor, each made once.
static NSFont *ui_letters(double size, int face) {
  static NSMutableDictionary<NSString *, NSFont *> *had;
  if (!had) had = [NSMutableDictionary dictionary];
  NSString *name = [NSString stringWithFormat:@"%g %d", size, face];
  if (!had[name]) had[name] = ui_fixed(size, face);
  return had[name];
}
// How an editor's text looks.
static NSDictionary *ui_writing(LimenEditor *t) {
  return @{ NSFontAttributeName: ui_letters(t.size > 0 ? t.size : NSFont.systemFontSize, 0), NSForegroundColorAttributeName: ui_ink(UI_PLAIN, NSColor.textColor), NSParagraphStyleAttributeName: t.defaultParagraphStyle };
}
// Let what one undo takes back end here. AppKit ends it when it has handled an
// event, and a change by the program comes with none: what is typed next would
// be undone with it. So it gets an event, before any key that waits. (The group
// must not be ended by hand: the next change before an event would throw.)
static void ui_undo_step(NSTextView *t) {
  [t breakUndoCoalescing];
  [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0
                                  windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:YES];
}
// Has the caret in sight, near the top when it was not.
static void ui_reach(NSTextView *t) {
  if (!t.window || !t.textStorage.length) return;
  NSUInteger i = MIN(t.selectedRange.location, t.textStorage.length - 1);
  NSRange g = [t.layoutManager glyphRangeForCharacterRange:NSMakeRange(i, 1) actualCharacterRange:NULL];
  if (!g.length) return;
  NSRect at = NSOffsetRect([t.layoutManager lineFragmentRectForGlyphAtIndex:g.location effectiveRange:NULL], 0, t.textContainerOrigin.y);
  // in the last of it there would be nothing seen of what is under a heading
  if (NSMinY(at) < NSMinY(t.visibleRect) || NSMaxY(at) > NSMaxY(t.visibleRect) - NSHeight(t.visibleRect) / 4) [t scrollPoint:NSMakePoint(0, MAX(NSMinY(at) - 24, 0))];
}
// The text of an editor, of which only what differs changes, so that the rest
// stays where it is and the change can be undone, and what is selected: f as
// for K.
static void ui_write(LimenUi *u, NSArray<NSString *> *f, BOOL late) {
  if (late && !u.fresh) return;
  LimenEditor *t = (LimenEditor *)u.inner;
  NSString *new = f[7];
  BOOL changed = u.fresh || ![t.string isEqual:new];
  if (u.fresh) {
    u.fresh = u.telling = NO;
    [t.inputContext discardMarkedText];
    [t.textStorage setAttributedString:[[NSAttributedString alloc] initWithString:new attributes:ui_writing(t)]];
    [t.undoManager removeAllActions];
    ((LimenEditor *)t).spans = nil;
  } else if (changed) {
    NSRange with, gone = ui_differs(t.string, new, &with);
    NSString *part = [new substringWithRange:with];
    [t breakUndoCoalescing];
    if ([t shouldChangeTextInRange:gone replacementString:part]) {
      [t.textStorage replaceCharactersInRange:gone withAttributedString:[[NSAttributedString alloc] initWithString:part attributes:ui_writing(t)]];
      [t didChangeText];
    }
    ui_undo_step(t);
  }
  t.typingAttributes = ui_writing(t);
  NSUInteger a = ui_units(new, f[4].integerValue), b = ui_units(new, f[5].integerValue);
  NSRange at = NSMakeRange(MIN(a, b), MAX(a, b) - MIN(a, b));
  BOOL went = !NSEqualRanges(t.selectedRange, at);
  if (went) t.selectedRange = at;
  if (!changed) {
    // the program goes elsewhere in the text, whose looks come after this
    if (went) dispatch_async(dispatch_get_main_queue(), ^{ ui_reach(t); });
    return;
  }
  // at the start, with the room above the text and before it
  if (NSMaxRange(at) == 0) [t scrollPoint:NSZeroPoint];
  else [t scrollRangeToVisible:at];
}
// Whether text that has `is` looks as `want` says. A letter that the font does
// not have is in another, and AppKit keeps which one it should be.
static BOOL ui_looks(NSDictionary *is, NSDictionary *want) {
  static NSArray *keys;
  if (!keys) keys = @[NSForegroundColorAttributeName, NSParagraphStyleAttributeName, NSBackgroundColorAttributeName, NSStrikethroughStyleAttributeName, UI_SHOWN, UI_GROUND, UI_LEADS];
  if (![is[@"NSOriginalFont"] ?: is[NSFontAttributeName] isEqual:want[NSFontAttributeName]]) return NO;
  for (NSString *k in keys) if (is[k] != want[k] && ![is[k] isEqual:want[k]]) return NO;
  return YES;
}
// How an editor's text looks, by limen_ui_page.h. Only what looks other than
// it should is touched. It is no change of the text, so there is nothing to
// undo.
static void ui_tint(LimenUi *u, const char *s, BOOL late) {
  LimenEditor *t = (LimenEditor *)u.inner;
  // once what is being written is done they are asked for again, or at once
  if (t.hasMarkedText) { u.bare = YES; return; }
  if (late) { ui_event(-23, u.ident, 0, ""); return; }
  NSTextStorage *all = t.textStorage;
  NSString *text = [all.string copy];
  NSUInteger len = text.length;
  UiPage g = ui_page(s);
  if (t.size != g.size || t.measure != g.measure) {
    t.size = g.size;
    t.measure = g.measure;
    NSMutableParagraphStyle *lines = [[NSMutableParagraphStyle alloc] init];
    lines.lineSpacing = g.size > 0 ? round(g.size * 0.36) : 4;
    t.defaultParagraphStyle = lines;
    if (g.size > 0) [t margins:NSWidth(t.frame)];
    else t.textContainerInset = ui_has_ink(UI_PAPER) ? NSMakeSize(20, 22) : NSMakeSize(10, 12);
  }
  NSString *hint = [[NSString alloc] initWithBytes:g.hint length:g.len encoding:NSUTF8StringEncoding] ?: @"";
  if (!(t.hint.length ? [t.hint isEqual:hint] : !hint.length)) {
    t.hint = hint;
    t.accessibilityPlaceholderValue = hint;
    t.needsDisplay = YES;
  }
  NSDictionary *plain = ui_writing(t);
  NSFont *letters = plain[NSFontAttributeName];
  if ([t.layoutManager isKindOfClass:LimenLayout.class]) {
    LimenLayout *m = (LimenLayout *)t.layoutManager;
    m.up = letters.ascender;
    m.down = -letters.descender;
    m.between = t.defaultParagraphStyle.lineSpacing;
  }
  // where each byte is in the text
  const char *bytes = text.UTF8String ?: "";
  size_t n = strlen(bytes);
  NSUInteger *at = malloc(sizeof *at * (n + 1));
  if (!at) abort();
  for (size_t i = 0, k = 0; i <= n; i++) {
    at[i] = MIN(k, len);
    if (i < n && ((unsigned char)bytes[i] & 0xC0) != 0x80) k += (unsigned char)bytes[i] >= 0xF0 ? 2 : 1;
  }
  int b = 0, l = 0, styled = -1;
  NSUInteger first = 0, last = 0, from = 0, to = 0;   // of block b: the end of its first line, the start of its last
  NSParagraphStyle *lines = nil;
  int edges = -1;
  LimenWash *ground = nil;
  [all beginEditing];
  for (NSUInteger i = 0, next; i < len; i = next) {
    next = len;
    NSMutableDictionary *want = [plain mutableCopy];
    for (; b < g.blocks; b++) {
      UiBlock *e = &g.block[b];
      if (e->to > (long long)n) { b = g.blocks; break; }
      if (styled != b) {
        styled = b;
        edges = -1;
        from = at[e->from];
        to = at[e->to];
        first = NSMaxRange([text paragraphRangeForRange:NSMakeRange(from, 0)]);
        last = MAX([text paragraphRangeForRange:NSMakeRange(to, 0)].location, from);
        if (to < len && [text characterAtIndex:to] == '\n') to++;
        ground = nil;
        if (e->ground.much > 0 || e->side.much > 0) {
          ground = [[LimenWash alloc] init];
          if (e->ground.much > 0) ground.ground = sketch_color(&e->ground);
          if (e->side.much > 0) ground.side = sketch_color(&e->side);
        }
      }
      if (to > i) break;
    }
    if (b < g.blocks) {
      UiBlock *e = &g.block[b];
      if (from > i) next = MIN(next, from);
      else {
        next = MIN(next, to);
        if (first > i) next = MIN(next, first);
        if (last > i) next = MIN(next, last);
        int edge = (i < first ? 1 : 0) | (i >= last ? 2 : 0);
        if (edge != edges) {
          NSMutableParagraphStyle *p = [t.defaultParagraphStyle mutableCopy];
          p.firstLineHeadIndent = MAX(e->inset - e->hang, 0);
          p.headIndent = e->inset;
          if (e->ground.much > 0) p.tailIndent = -e->inset;
          if (edge & 1) p.paragraphSpacingBefore = e->before;
          if (edge & 2) p.paragraphSpacing = e->after;
          lines = p;
          edges = edge;
        }
        want[NSParagraphStyleAttributeName] = lines;
        if (ground) want[UI_GROUND] = ground;
      }
    }
    while (l < g.looks && (g.look[l].to > (long long)n || at[g.look[l].to] <= i)) l++;
    if (l < g.looks) {
      UiLook *k = &g.look[l];
      NSUInteger a = at[k->from];
      if (a > i) next = MIN(next, a);
      else {
        next = MIN(next, at[k->to]);
        if (k->flags & 8) {
          want[UI_LEADS] = @YES;
          want[NSCursorAttributeName] = NSCursor.pointingHandCursor;
        }
        NSUInteger one = NSMaxRange([text rangeOfComposedCharacterSequenceAtIndex:a]);
        if (k->shown == 2 && i < one) {
          next = MIN(next, one);
          LimenDrawn *d = [[LimenDrawn alloc] init];
          d->w = k->w;
          d->h = k->h;
          d->drop = k->drop;
          d->sketch = ui_sketch_shapes(k->drawn, k->drawn + k->len);
          d.of = [NSData dataWithBytes:k->drawn length:k->len];
          want[UI_SHOWN] = d;
        } else if (k->shown) want[UI_SHOWN] = NSNull.null;
        else {
          want[NSForegroundColorAttributeName] = sketch_color(&k->ink);
          if (k->flags & 3 || (k->size > 0 && k->size != 1)) want[NSFontAttributeName] = ui_letters(letters.pointSize * (k->size > 0 ? k->size : 1), k->flags & 3);
          if (k->flags & 4) want[NSStrikethroughStyleAttributeName] = @(NSUnderlineStyleSingle);
          if (k->ground.much > 0) want[NSBackgroundColorAttributeName] = sketch_color(&k->ground);
        }
      }
    }
    NSRange in = NSMakeRange(i, next - i), had;
    for (NSUInteger j = i; j < next; j = NSMaxRange(had)) {
      NSDictionary *is = [all attributesAtIndex:j longestEffectiveRange:&had inRange:in];
      if (!ui_looks(is, want)) [all setAttributes:want range:had];
    }
  }
  [all endEditing];
  free(at);
  ui_page_free(&g);
}
static void ui_new(int ident, char kind) {
  LimenUi *u = [[LimenUi alloc] init];
  u.ident = ident;
  u.kind = kind;
  u.kids = [NSMutableArray array];
  u.place = [NSMutableArray array];
  NSView *x;
  switch (kind) {
    case 'c': case 'r': x = [[NSView alloc] init]; break;
    case 's': {
      LimenHeld *page = [[LimenHeld alloc] init];
      page.of = u;
      page.translatesAutoresizingMaskIntoConstraints = NO;
      NSScrollView *s = scrolled(page, NO);
      [NSLayoutConstraint activateConstraints:@[
        [page.topAnchor constraintEqualToAnchor:s.contentView.topAnchor],
        [page.leadingAnchor constraintEqualToAnchor:s.contentView.leadingAnchor],
        [page.trailingAnchor constraintEqualToAnchor:s.contentView.trailingAnchor]]];
      // as tall as what it holds, while there is room, and never gone
      [s.heightAnchor constraintGreaterThanOrEqualToConstant:60].active = YES;
      NSLayoutConstraint *whole = [s.heightAnchor constraintEqualToAnchor:page.heightAnchor];
      whole.priority = NSLayoutPriorityDefaultLow;
      whole.active = YES;
      u.whole = whole;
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
      NSTextField *l = [NSTextField wrappingLabelWithString:@""];
      l.selectable = kind != 'h';
      if (kind == 'h') l.font = [NSFont boldSystemFontOfSize:[NSFont preferredFontForTextStyle:NSFontTextStyleTitle2 options:@{}].pointSize];
      if (kind == 'n') {
        l.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        l.textColor = NSColor.secondaryLabelColor;
      }
      x = l;
      break;
    }
    case 't': {
      NSScrollView *s = [NSTextView scrollableTextView];
      ui_ground(s);
      s.autohidesScrollers = YES;
      [s.heightAnchor constraintGreaterThanOrEqualToConstant:120].active = YES;
      [s.widthAnchor constraintGreaterThanOrEqualToConstant:120].active = YES;
      NSTextView *t = s.documentView;
      t.editable = NO;
      t.richText = NO;
      t.drawsBackground = NO;
      t.textContainerInset = NSMakeSize(UI_CARD_SIDE - 5, 10);   // the container has 5 of its own
      t.font = ui_fixed(NSFont.smallSystemFontSize, 0);
      u.inner = t;
      x = s;
      break;
    }
    case 'e': {
      LimenEditor *t = [[LimenEditor alloc] initWithFrame:NSMakeRect(0, 0, 120, 120)];
      // laid out by one that leaves out and draws parts of it
      (void)t.layoutManager;
      [t.textContainer replaceLayoutManager:[[LimenLayout alloc] init]];
      __weak LimenUi *me = u;
      t.led = ^(NSUInteger at) { ui_event(me.ident, me.seq, -1 - me.texts, [NSString stringWithFormat:@"%lu", (unsigned long)at].UTF8String); };
      t.minSize = NSZeroSize;
      t.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
      t.verticallyResizable = YES;
      t.horizontallyResizable = NO;
      t.autoresizingMask = NSViewWidthSizable;
      t.textContainer.widthTracksTextView = YES;
      t.richText = NO;
      t.allowsUndo = YES;
      t.drawsBackground = NO;
      t.textContainerInset = NSMakeSize(10, 12);
      t.font = ui_fixed(NSFont.systemFontSize, 0);
      t.textColor = NSColor.textColor;
      NSMutableParagraphStyle *lines = [[NSMutableParagraphStyle alloc] init];
      lines.lineSpacing = 4;
      t.defaultParagraphStyle = lines;
      t.typingAttributes = ui_writing(t);
      // it writes what is typed: no curly quotes in code
      t.automaticQuoteSubstitutionEnabled = NO;
      t.automaticDashSubstitutionEnabled = NO;
      t.automaticTextReplacementEnabled = NO;
      t.automaticSpellingCorrectionEnabled = NO;
      t.continuousSpellCheckingEnabled = YES;
      if (ui_has_ink(UI_ACCENT)) t.selectedTextAttributes = @{ NSBackgroundColorAttributeName: [ui_ink(UI_ACCENT, nil) colorWithAlphaComponent:0.28] };
      t.delegate = u;
      u.inner = t;
      NSScrollView *s = scrolled(t, YES);
      // on the window's own ground when that is the program's
      if (ui_has_ink(UI_PAPER)) {
        s.backgroundColor = ui_ink(UI_PAPER, nil);
        s.layer.cornerRadius = 0;
        t.textContainerInset = NSMakeSize(20, 22);
        t.insertionPointColor = ui_ink(UI_ACCENT, NSColor.controlAccentColor);
      }
      x = s;
      break;
    }
    case 'a': {
      NSButton *b = [NSButton buttonWithTitle:@"" target:u action:@selector(act:)];
      b.bordered = NO;
      b.imagePosition = NSImageOnly;
      b.contentTintColor = NSColor.secondaryLabelColor;
      [b.widthAnchor constraintGreaterThanOrEqualToConstant:24].active = YES;
      [b.heightAnchor constraintGreaterThanOrEqualToConstant:24].active = YES;
      x = b;
      break;
    }
    case 'b': x = [NSButton buttonWithTitle:@"" target:u action:@selector(act:)]; break;
    case 'k':
      x = [NSButton checkboxWithTitle:@"" target:u action:@selector(act:)];
      ((NSButton *)x).lineBreakMode = NSLineBreakByTruncatingTail;
      break;
    case 'f': {
      NSTextField *f = [NSTextField textFieldWithString:@""];
      f.delegate = u;
      f.cell.scrollable = YES;
      f.cell.usesSingleLineMode = YES;
      [f.widthAnchor constraintGreaterThanOrEqualToConstant:120].active = YES;
      x = f;
      break;
    }
    case 'o': {
      NSPopUpButton *p = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
      p.target = u;
      p.action = @selector(act:);
      p.autoenablesItems = NO;
      u.rows = [NSMutableArray array];
      x = p;
      break;
    }
    case 'i': {
      NSImageView *v = [[LimenPicture alloc] init];
      v.imageScaling = NSImageScaleProportionallyDown;
      v.imageAlignment = NSImageAlignCenter;
      v.accessibilityRole = NSAccessibilityImageRole;
      // it gives way to the window, both ways, and before a label does
      [v setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow - 10 forOrientation:NSLayoutConstraintOrientationHorizontal];
      [v setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow - 10 forOrientation:NSLayoutConstraintOrientationVertical];
      x = v;
      break;
    }
    case 'd': {
      LimenSketch *v = [[LimenSketch alloc] init];
      v.of = u;
      v.accessibilityRole = NSAccessibilityImageRole;
      [v setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow - 10 forOrientation:NSLayoutConstraintOrientationHorizontal];
      [v setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow - 10 forOrientation:NSLayoutConstraintOrientationVertical];
      x = v;
      break;
    }
    case 'v': {
      LimenCanvas *v = [[LimenCanvas alloc] init];
      v.of = u;
      v->board.id = ident;
      v.accessibilityRole = NSAccessibilityGroupRole;
      [v.heightAnchor constraintGreaterThanOrEqualToConstant:80].active = YES;
      [v.widthAnchor constraintGreaterThanOrEqualToConstant:120].active = YES;
      x = v;
      break;
    }
    case 'p': {
      NSProgressIndicator *p = [[NSProgressIndicator alloc] init];
      p.indeterminate = NO;
      p.minValue = 0;
      p.maxValue = 1000;
      x = p;
      break;
    }
    default: {   // 'w'
      NSTableView *t = [[NSTableView alloc] init];
      NSTableColumn *c = [[NSTableColumn alloc] initWithIdentifier:@"text"];
      c.resizingMask = NSTableColumnAutoresizingMask;
      [t addTableColumn:c];
      t.headerView = nil;
      t.style = NSTableViewStyleInset;
      t.backgroundColor = NSColor.clearColor;
      t.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
      t.allowsEmptySelection = YES;
      t.allowsMultipleSelection = NO;
      u.rows = [NSMutableArray array];
      t.dataSource = u;
      t.delegate = u;
      u.inner = t;
      x = scrolled(t, YES);
    }
  }
  x.translatesAutoresizingMaskIntoConstraints = NO;
  // the large ones are the capsules, which the system draws at this size
  if (strchr("bfo", kind)) ((NSControl *)x).controlSize = NSControlSizeLarge;
  u.outer = x;
  if (!u.inner) u.inner = x;
  // only a widget that says so takes the space left
  BOOL small = strchr("abkoid", kind) != NULL, line = small || strchr("lhnfp", kind);
  if (line) [x setContentHuggingPriority:NSLayoutPriorityRequired - 1 forOrientation:NSLayoutConstraintOrientationVertical];
  if (strchr("lhnk", kind)) [x setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
  ui_all[@(ident)] = u;
}
// How an image's height goes with its width: as in the picture, though one
// that grows is only as tall as that at most, or, growing downwards, as tall
// as its place, and the picture is in the middle.
static void ui_shape(LimenUi *u) {
  NSView *v = u.inner;
  NSSize z = NSZeroSize;
  if (u.kind == 'd') {
    LimenSketch *k = (LimenSketch *)v;
    k.grows = u.grow;
    if (k.sketch) z = NSMakeSize(k.sketch->width, k.sketch->height);
    k.needsDisplay = YES;
  } else if (((NSImageView *)v).image) z = ((NSImageView *)v).image.size;
  BOOL down = u.grow && u.box && u.box.kind != 'r';
  u.whole.active = NO;
  u.whole = nil;
  [v setContentHuggingPriority:down ? 1 : NSLayoutPriorityRequired - 1 forOrientation:NSLayoutConstraintOrientationVertical];
  if (down || z.width <= 0) return;
  u.whole = u.grow ? [v.heightAnchor constraintLessThanOrEqualToAnchor:v.widthAnchor multiplier:z.height / z.width]
                   : [v.heightAnchor constraintEqualToAnchor:v.widthAnchor multiplier:z.height / z.width];
  u.whole.priority = NSLayoutPriorityRequired - 1;
  u.whole.active = YES;
}
// A file's bytes, or the words for it when they are not a picture.
static void ui_picture(LimenUi *u, const char *data, size_t len) {
  NSImageView *v = (NSImageView *)u.inner;
  NSImage *m = len ? [[NSImage alloc] initWithData:[NSData dataWithBytes:data length:len]] : nil;
  NSImageRep *r = m.representations.firstObject;
  // a pixel is a point, whatever density the file says it has
  if (r.pixelsWide > 0 && r.pixelsHigh > 0) m.size = NSMakeSize(r.pixelsWide, r.pixelsHigh);
  v.image = m;
  ui_shape(u);
  for (NSView *k in [v.subviews copy]) if ([k isKindOfClass:NSTextField.class]) [k removeFromSuperview];
  if (m) return;
  NSTextField *l = [NSTextField wrappingLabelWithString:v.accessibilityLabel ?: @""];
  l.translatesAutoresizingMaskIntoConstraints = NO;
  [v addSubview:l];
  [NSLayoutConstraint activateConstraints:@[
    [l.topAnchor constraintEqualToAnchor:v.topAnchor],
    [l.bottomAnchor constraintEqualToAnchor:v.bottomAnchor],
    [l.leadingAnchor constraintEqualToAnchor:v.leadingAnchor],
    [l.trailingAnchor constraintEqualToAnchor:v.trailingAnchor]]];
}
static void ui_arrange(LimenUi *box);
static void ui_draw(LimenUi *u, const char *data, size_t len) {
  LimenSketch *v = (LimenSketch *)u.inner;
  double w = v.sketch ? v.sketch->width : 0, h = v.sketch ? v.sketch->height : 0;
  ui_sketch_free(v.sketch);
  v.sketch = ui_sketch(data, len);
  v.needsDisplay = YES;
  if (v.sketch->width == w && v.sketch->height == h) return;
  [v invalidateIntrinsicContentSize];
  if (u.box) ui_arrange(u.box); else ui_shape(u);
}
static LimenUi *ui_get(NSString *ident) { return ui_all[@(ident.intValue)]; }

// Whether it fills the window to its edges: there is an editor in it, beside or
// above other things, or a canvas above them.
static BOOL ui_writes(LimenUi *u) {
  if (u.kind == 'e' || (u.kind == 'c' && u.kids.firstObject.kind == 'v')) return YES;
  if (u.kind == 'c' || u.kind == 'r') for (LimenUi *k in u.kids) if (ui_writes(k)) return YES;
  return NO;
}
// Where a container's children stand: one after the other, by limen_ui_look.h,
// and those that grow share alike what the rest leave.
static void ui_constrain(LimenUi *box) {
  [NSLayoutConstraint deactivateConstraints:box.place];
  [box.place removeAllObjects];
  NSView *in = box.inner, *last = nil;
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
  if (card) in.needsDisplay = YES;
  LimenUi *grown = nil;
  NSView *drawn = nil;
  for (LimenUi *k in box.kids) {
    NSView *v = k.outer;
    BOOL small = strchr("abkoid", k.kind) != NULL, line = small || strchr("lhnfp", k.kind);
    // one that grows does not hold on to its own size
    BOOL picture = k.kind == 'i' || k.kind == 'd', fills = k.grow && (row || picture);
    if (small) [v setContentHuggingPriority:fills ? 1 : NSLayoutPriorityRequired - 1 forOrientation:NSLayoutConstraintOrientationHorizontal];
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
      if (k.grow && grown) [cs addObject:[v.heightAnchor constraintEqualToAnchor:grown.outer.heightAnchor]];
    }
    // the rest keep to what they need, though not at the price of the window
    if (!k.grow) {
      NSLayoutConstraint *least = row ? [v.widthAnchor constraintEqualToConstant:0] : [v.heightAnchor constraintEqualToConstant:0];
      least.priority = 20;
      [cs addObject:least];
    }
    // a drawing gives way, but not until it is gone; those of one size, alike
    NSSize z = k.kind == 'd' ? v.intrinsicContentSize : NSZeroSize;
    if (z.height > 0) {
      NSLayoutConstraint *some = [v.heightAnchor constraintGreaterThanOrEqualToConstant:MIN(z.height, 40)];
      some.priority = 510;   // above the window's own size
      [cs addObject:some];
      if (!k.grow && drawn && NSEqualSizes(z, drawn.intrinsicContentSize)) {
        NSLayoutConstraint *alike = [v.widthAnchor constraintEqualToAnchor:drawn.widthAnchor];
        alike.priority = NSLayoutPriorityDefaultLow - 5;
        [cs addObject:alike];
      }
      if (!k.grow) drawn = v;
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
// ---------- by hand ----------

// A Scroll can hold a thousand lines, and Auto Layout takes seconds to solve
// for where they all stand. So where a Scroll holds only the kinds below, what
// is in it is put where the constraints above would have it: the page's height
// and least width are all that is left for them.
static BOOL ui_plain(LimenUi *u) {
  if (!strchr("crglhnbkfaop", u.kind)) return NO;
  for (LimenUi *k in u.kids) if (!ui_plain(k)) return NO;
  return YES;
}
// How tall a text is in a width, both without the insets.
static CGFloat ui_text_tall(NSView *v, CGFloat width) {
  NSEdgeInsets i = v.alignmentRectInsets;
  return ceil([((NSControl *)v).cell cellSizeForBounds:NSMakeRect(0, 0, width + i.left + i.right, CGFLOAT_MAX)].height) - i.top - i.bottom;
}
static CGFloat ui_text_wide(NSView *v) {
  NSEdgeInsets i = v.alignmentRectInsets;
  CGFloat dots = v.window.backingScaleFactor ?: 2;
  return ceil([((NSControl *)v).cell cellSizeForBounds:NSMakeRect(0, 0, CGFLOAT_MAX, CGFLOAT_MAX)].width * dots) / dots - i.left - i.right;
}
// The widths it wants and can do with. Texts and checks give way, the others
// do not.
static void ui_widths(LimenUi *u) {
  if (u.known) return;
  CGFloat want = 0, least = 0;
  if (u.kind == 'r') {
    CGFloat most = 0, some = 0;
    NSUInteger grown = 0;
    for (LimenUi *k in u.kids) {
      ui_widths(k);
      if (k.grow) { grown++; most = MAX(most, k.want); some = MAX(some, k.least); }
      else { want += k.want; least += k.least; }
    }
    CGFloat gaps = u.kids.count ? UI_NEAR * (CGFloat)(u.kids.count - 1) : 0;
    want += (CGFloat)grown * most + gaps;
    least += (CGFloat)grown * some + gaps;
  } else if (u.kind == 'c' || u.kind == 'g') {
    CGFloat side = u.kind == 'g' && u.kids.count ? UI_CARD_SIDE * 2 : 0;
    for (LimenUi *k in u.kids) {
      ui_widths(k);
      want = MAX(want, k.want + side);
      least = MAX(least, k.least + side);
    }
    if (u.kind == 'g' && !((LimenGroup *)u.outer).title.hidden) want = MAX(want, ui_text_wide(((LimenGroup *)u.outer).title));
  } else if (strchr("lhn", u.kind)) want = ui_text_wide(u.outer);
  else {
    NSSize z = u.outer.intrinsicContentSize;   // slow to ask for: the height is kept too
    want = MAX(z.width, u.kind == 'f' ? 120 : u.kind == 'a' ? 24 : 0);
    least = u.kind == 'k' ? 0 : want;
    u.high = MAX(z.height, u.kind == 'a' ? 24 : 0);
  }
  u.want = want;
  u.least = least;
  u.across = -1;
  u.known = YES;
}
// A Row's children's widths, in one so wide. Where there is too little, those
// that do not grow give way first, the last before the others.
static void ui_share(LimenUi *u, CGFloat width, CGFloat *to) {
  NSUInteger n = u.kids.count, i = 0, grown = 0;
  CGFloat left = width - UI_NEAR * (CGFloat)(n - 1), most = 0, some = 0;
  for (LimenUi *k in u.kids) if (k.grow) { grown++; most = MAX(most, k.want); some = MAX(some, k.least); }
  for (LimenUi *k in u.kids) left -= to[i++] = k.grow ? most : k.want;
  if (left < 0) for (LimenUi *k in u.kids.reverseObjectEnumerator) {
    CGFloat gives = k.grow ? 0 : MIN(-left, k.want - k.least);
    to[--i] -= gives;
    left += gives;
  }
  i = 0;
  if (grown) for (LimenUi *k in u.kids) { if (k.grow) to[i] = MAX(most + left / (CGFloat)grown, some); i++; }
}
static CGFloat ui_inside(LimenUi *k, CGFloat width) { return strchr("abkoid", k.kind) ? MIN(k.want, width) : width; }
static CGFloat ui_tall(LimenUi *u, CGFloat width) {
  if (u.known && u.across == width) return u.tall;
  ui_widths(u);
  CGFloat tall = 0;
  NSUInteger n = u.kids.count;
  if (u.kind == 'r') {
    CGFloat to[n + 1];
    NSUInteger i = 0;
    ui_share(u, width, to);
    for (LimenUi *k in u.kids) tall = MAX(tall, ui_tall(k, to[i++]));
  } else if (u.kind == 'c' || u.kind == 'g') {
    BOOL card = u.kind == 'g';
    CGFloat most = 0, in = card ? width - UI_CARD_SIDE * 2 : width;
    NSUInteger grown = 0;
    for (LimenUi *k in u.kids) {
      CGFloat t = ui_tall(k, ui_inside(k, in));
      if (k.grow) { grown++; most = MAX(most, t); }
      else tall += t;
    }
    tall += (CGFloat)grown * most;
    if (n) tall += (card ? UI_CARD_LINE * 2 : UI_GAP) * (CGFloat)(n - 1) + (card ? UI_CARD_LINE * 2 : 0);
    if (card && !((LimenGroup *)u.outer).title.hidden) tall += ((LimenGroup *)u.outer).title.intrinsicContentSize.height + UI_NEAR;
  } else if (strchr("lhn", u.kind)) tall = ui_text_tall(u.outer, width);
  else tall = u.high;
  u.across = width;
  u.tall = tall;
  return tall;
}
// In its parent, from the top, without its insets; on whole pixels.
static void ui_put(NSView *v, CGFloat x, CGFloat y, CGFloat width, CGFloat height) {
  NSView *in = v.superview;
  NSEdgeInsets i = v.alignmentRectInsets;
  CGFloat dots = v.window.backingScaleFactor ?: 2;
  if (in.userInterfaceLayoutDirection == NSUserInterfaceLayoutDirectionRightToLeft) x = NSWidth(in.bounds) - x - width;
  CGFloat x1 = round(x * dots) / dots, x2 = round((x + width) * dots) / dots, y1 = round(y * dots) / dots, y2 = round((y + height) * dots) / dots;
  NSRect to = NSMakeRect(x1 - i.left, y1 - i.top, x2 - x1 + i.left + i.right, y2 - y1 + i.top + i.bottom);
  if (!in.flipped) to.origin.y = NSHeight(in.bounds) - NSMaxY(to);
  if (!NSEqualRects(v.frame, to)) v.frame = to;
}
static void ui_stand(LimenUi *u, CGFloat x, CGFloat y, CGFloat width, CGFloat height) {
  ui_put(u.outer, x, y, width, height);
  NSUInteger n = u.kids.count, i = 0;
  if (u.kind == 'r') {
    CGFloat to[n + 1], at = 0;
    ui_share(u, width, to);
    for (LimenUi *k in u.kids) {
      CGFloat wide = to[i++], t = strchr("cg", k.kind) || k.kind == 'r' ? height : ui_tall(k, wide);
      ui_stand(k, at, (height - t) / 2, wide, t);
      at += wide + UI_NEAR;
    }
  } else if (u.kind == 'c' || u.kind == 'g') {
    BOOL card = u.kind == 'g';
    CGFloat side = 0, at = 0, gap = UI_GAP;
    if (card) {
      LimenGroup *g = (LimenGroup *)u.outer;
      CGFloat top = 0;
      if (!g.title.hidden) {
        CGFloat t = g.title.intrinsicContentSize.height;
        ui_put(g.title, 0, 0, width, t);
        top = t + UI_NEAR;
      }
      ui_put(g.card, 0, top, width, height - top);
      g.card.needsDisplay = YES;
      height -= top;
      side = UI_CARD_SIDE;
      at = UI_CARD_LINE;
      gap = UI_CARD_LINE * 2;
    }
    CGFloat in = width - side * 2, left = height - at * 2 - gap * (CGFloat)(n - (n > 0));
    NSUInteger grown = 0;
    for (LimenUi *k in u.kids) if (k.grow) grown++; else left -= ui_tall(k, ui_inside(k, in));
    for (LimenUi *k in u.kids) {
      CGFloat wide = ui_inside(k, in), t = k.grow ? left / (CGFloat)grown : ui_tall(k, wide);
      ui_stand(k, side, at, wide, t);
      at += t + gap;
    }
  }
}
static void ui_lay(LimenUi *s) {
  LimenHeld *page = (LimenHeld *)s.inner;
  LimenUi *k = s.kids.firstObject;
  CGFloat width = NSWidth(page.bounds);
  if (!k || width <= 0) return;
  CGFloat tall = ui_tall(k, width);
  if (page.tall.constant != tall) page.tall.constant = tall;
  ui_stand(k, 0, 0, width, tall);
}
// What it holds is to be laid out again, as something in it has another size.
static void ui_fit(LimenUi *s) {
  LimenHeld *page = (LimenHeld *)s.inner;
  LimenUi *k = s.kids.firstObject;
  ui_widths(k);
  if (page.least.constant != k.least) page.least.constant = k.least;
  CGFloat width = NSWidth(page.bounds);
  if (width > 0) page.tall.constant = ui_tall(k, width);
  page.needsLayout = YES;
}
static void ui_hand(LimenUi *u, BOOL on) {
  if (u.hand != on) {
    u.hand = on;
    u.known = NO;
    [NSLayoutConstraint deactivateConstraints:u.place];
    [u.place removeAllObjects];
    if (u.kind == 'g') ((LimenGroup *)u.outer).hand = on;
    if (strchr("crg", u.kind)) u.inner.autoresizesSubviews = u.outer.autoresizesSubviews = !on;
    u.outer.translatesAutoresizingMaskIntoConstraints = on;
  }
  for (LimenUi *k in u.kids) ui_hand(k, on);
}
static void ui_constrain_all(LimenUi *u) {
  ui_constrain(u);
  for (LimenUi *k in u.kids) if (strchr("crg", k.kind)) ui_constrain_all(k);
}
static LimenUi *ui_scroll_of(LimenUi *u) {
  while (u && u.kind != 's') u = u.box;
  return u;
}
// The containers whose children changed and the Scrolls with something of
// another size, until the end of the batch: one can get a thousand lines.
static NSMutableOrderedSet<LimenUi *> *ui_changed, *ui_loose;
static void ui_resized(LimenUi *u) {
  for (; u; u = u.box) {
    u.known = NO;
    if (u.kind != 's') continue;
    if (!ui_loose) ui_loose = [NSMutableOrderedSet orderedSet];
    [ui_loose addObject:u];
    return;
  }
}
static void ui_arrange(LimenUi *box) {
  if (!ui_changed) ui_changed = [NSMutableOrderedSet orderedSet];
  [ui_changed addObject:box];
  ui_resized(box);
}
static void ui_settle(void) {
  NSMutableOrderedSet<LimenUi *> *fresh = [NSMutableOrderedSet orderedSet], *seen = [NSMutableOrderedSet orderedSet];
  for (LimenUi *u in ui_changed) {
    if (ui_all[@(u.ident)] != u) continue;
    LimenUi *s = ui_scroll_of(u);
    if (s && ![seen containsObject:s]) {
      [seen addObject:s];
      BOOL plain = s.kids.count == 1 && ui_plain(s.kids.firstObject), was = s.hand;
      LimenHeld *page = (LimenHeld *)s.inner;
      if (plain) {
        ui_hand(s.kids.firstObject, YES);
        if (!was) {
          [NSLayoutConstraint deactivateConstraints:s.place];
          page.tall = [page.heightAnchor constraintEqualToConstant:0];
          page.least = [page.widthAnchor constraintGreaterThanOrEqualToConstant:0];
          page.least.priority = NSLayoutPriorityDefaultHigh;   // as a button holds on to its size
          [s.place setArray:@[page.tall, page.least]];
          [NSLayoutConstraint activateConstraints:s.place];
        }
      } else if (was) {
        for (LimenUi *k in s.kids) { ui_hand(k, NO); if (strchr("crg", k.kind)) ui_constrain_all(k); }
      }
      s.hand = plain;
      if (was && !plain) ui_constrain(s);
    }
    if (!s.hand) [fresh addObject:u];
  }
  for (LimenUi *u in fresh) ui_constrain(u);
  for (LimenUi *s in ui_loose) if (s.hand && ui_all[@(s.ident)] == s) ui_fit(s);
  [ui_changed removeAllObjects];
  [ui_loose removeAllObjects];
}
static void ui_forget(LimenUi *u) {
  for (LimenUi *k in u.kids) ui_forget(k);
  [ui_all removeObjectForKey:@(u.ident)];
}

static void ui_text(LimenUi *u, NSString *s, BOOL more) {
  switch (u.kind) {
    case 'a': u.inner.toolTip = u.inner.accessibilityLabel = s; break;
    case 'b': case 'k': ((NSButton *)u.inner).title = s; break;
    case 'f': {
      NSTextField *f = (NSTextField *)u.inner;
      NSText *e = f.currentEditor;   // the cursor stays where it is
      NSRange at = e ? e.selectedRange : NSMakeRange(0, 0);
      f.stringValue = s;
      if (e) e.selectedRange = NSMakeRange(MIN(NSMaxRange(at), s.length), 0);
      break;
    }
    case 't': {
      // it stays at its end as it grows, unless the user has scrolled up
      NSTextView *t = (NSTextView *)u.inner;
      BOOL end = NSMaxY(t.visibleRect) >= NSMaxY(t.bounds) - 24;
      NSTextStorage *all = t.textStorage;
      NSAttributedString *new = [[NSAttributedString alloc] initWithString:s attributes:@{ NSFontAttributeName: t.font, NSForegroundColorAttributeName: NSColor.textColor }];
      if (more) [all appendAttributedString:new];
      else [all setAttributedString:new];
      if (end) [t scrollRangeToVisible:NSMakeRange(all.length, 0)];
      break;
    }
    case 'g': [(LimenGroup *)u.outer named:s]; break;
    case 'h': case 'l': case 'n': ((NSTextField *)u.inner).stringValue = s; break;
    case 'd': case 'e': case 'v': u.inner.accessibilityLabel = s; break;
    case 'i':
      u.inner.accessibilityLabel = s;
      for (NSView *k in u.inner.subviews) if ([k isKindOfClass:NSTextField.class]) ((NSTextField *)k).stringValue = s;
      break;
  }
}
static void ui_value(LimenUi *u, NSInteger v) {
  switch (u.kind) {
    case 'b': ((NSButton *)u.inner).keyEquivalent = v ? @"\r" : @""; break;   // Enter presses it
    case 'd': ((LimenSketch *)u.inner).hears = v != 0; break;
    case 'k': ((NSButton *)u.inner).state = v ? NSControlStateValueOn : NSControlStateValueOff; break;
    case 'o': [(NSPopUpButton *)u.inner selectItemAtIndex:v < (NSInteger)u.rows.count ? v : -1]; break;
    case 'p': ((NSProgressIndicator *)u.inner).doubleValue = (double)v; break;
    case 'w': {
      NSTableView *t = (NSTableView *)u.inner;
      if (v < 0 || v >= (NSInteger)u.rows.count) [t deselectAll:nil];
      else [t selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)v] byExtendingSelection:NO];
      break;
    }
  }
}
static void ui_rows(LimenUi *u, NSUInteger at, NSUInteger gone, NSArray<NSString *> *new) {
  [u.rows replaceObjectsInRange:NSMakeRange(at, gone) withObjectsFromArray:new];
  if (u.kind == 'w') {
    NSTableView *t = (NSTableView *)u.inner;
    [t beginUpdates];
    [t removeRowsAtIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(at, gone)] withAnimation:NSTableViewAnimationEffectNone];
    [t insertRowsAtIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(at, new.count)] withAnimation:NSTableViewAnimationEffectNone];
    [t endUpdates];
    return;
  }
  // a menu of its own, since the button's own calls drop a repeated title
  NSMenu *m = [[NSMenu alloc] init];
  m.autoenablesItems = NO;
  for (NSString *s in u.rows) [m addItem:[[NSMenuItem alloc] initWithTitle:s action:nil keyEquivalent:@""]];
  ((NSPopUpButton *)u.inner).menu = m;
}

// ---------- operations ----------

// what a container is not for use, nothing in it is
static void ui_usable(LimenUi *u) {
  BOOL yes = YES;
  for (LimenUi *b = u; b; b = b.box) yes = yes && !b.off;
  if ([u.inner isKindOfClass:NSControl.class]) ((NSControl *)u.inner).enabled = yes;
  if (u.kind == 'e') { ((NSTextView *)u.inner).editable = yes; u.inner.alphaValue = yes ? 1 : 0.5; }
  if (u.kind == 'd') { ((LimenSketch *)u.inner).off = !yes; u.inner.alphaValue = yes ? 1 : 0.5; }
  if (u.kind == 'v') { ((LimenCanvas *)u.inner).off = !yes; u.inner.alphaValue = yes ? 1 : 0.5; }
  for (LimenUi *k in u.kids) ui_usable(k);
}
// ---------- the program's menus ----------

static NSMutableArray<NSMenuItem *> *ui_added;   // to the menus every program has
// Edit's own Copy goes while the program has one with its key: that one is
// the text's too (chosen:). It gives up the key as well, and first, since
// AppKit takes the key of a line that comes when another has it, hidden or not.
static NSMutableArray<NSArray *> *ui_yielded;   // each of those lines, and its key
static void ui_yield(SEL does) {
  for (NSMenuItem *top in NSApp.mainMenu.itemArray) for (NSMenuItem *it in top.submenu.itemArray)
    if (it.target != ui_target && it.action == does && it.keyEquivalent.length) {
      [ui_yielded addObject:@[it, it.keyEquivalent]];
      it.hidden = YES;
      it.keyEquivalent = @"";
    }
}
static void ui_menu(NSMenu *m, NSArray<NSString *> *f, NSUInteger *i, BOOL ours, SEL act);
@implementation LimenLater
- (void)menuNeedsUpdate:(NSMenu *)m {
  NSArray<NSString *> *f = self.fields;
  if (!f) return;
  self.fields = nil;
  NSUInteger i = self.from;
  ui_menu(self, f, &i, YES, self.act);
  [self.of owns:self];
}
- (BOOL)menuHasKeyEquivalent:(NSMenu *)m forEvent:(NSEvent *)e target:(id *)to action:(SEL *)does { return NO; }
@end
// Past the lines of a menu, to its end; NO when one has a key.
static BOOL ui_keyless(NSArray<NSString *> *f, NSUInteger *i) {
  NSUInteger k = *i;
  for (int deep = 0; k * 4 + 4 < f.count; k++) {
    NSString *kind = f[k * 4 + 1];
    if ([kind isEqual:@">"] && !deep--) break;
    if ([kind isEqual:@"<"]) deep++;
    if (f[k * 4 + 3].length) return NO;
  }
  *i = k;
  return YES;
}
// `ours` is for a menu that is not one every program has; what is chosen
// does `act`.
static void ui_menu(NSMenu *m, NSArray<NSString *> *f, NSUInteger *i, BOOL ours, SEL act) {
  for (; *i * 4 + 4 < f.count; (*i)++) {
    NSString *kind = f[*i * 4 + 1], *text = f[*i * 4 + 2], *keys = f[*i * 4 + 3].lowercaseString, *state = f[*i * 4 + 4];
    if ([kind isEqual:@">"]) return;
    NSMenuItem *it;
    if ([kind isEqual:@"-"]) it = NSMenuItem.separatorItem;
    else it = [[NSMenuItem alloc] initWithTitle:text action:nil keyEquivalent:@""];
    if ([kind isEqual:@"<"]) {
      LimenLater *sub = [[LimenLater alloc] initWithTitle:text];
      sub.autoenablesItems = NO;
      (*i)++;
      NSUInteger from = *i;
      if (ui_keyless(f, i)) {
        sub.fields = f;
        sub.from = from;
        sub.act = act;
        sub.delegate = sub;
      } else ui_menu(sub, f, i, YES, act);
      it.submenu = sub;
    } else if (![kind isEqual:@"-"]) {
      it.representedObject = text;
      it.tag = (NSInteger)*i;
      it.target = ui_target;
      // in a menu every program has, what can be used is asked for: one
      // without an action cannot
      BOOL use = [state containsString:@"u"];
      it.action = use ? act : nil;
      it.enabled = use;
      it.state = [state containsString:@"t"] ? NSControlStateValueOn : NSControlStateValueOff;
      NSEventModifierFlags with = NSEventModifierFlagCommand;
      for (;;) {
        if ([keys hasPrefix:@"shift+"] && keys.length > 6) { with |= NSEventModifierFlagShift; keys = [keys substringFromIndex:6]; }
        else if ([keys hasPrefix:@"alt+"] && keys.length > 4) { with |= NSEventModifierFlagOption; keys = [keys substringFromIndex:4]; }
        else break;
      }
      NSDictionary *arrows = @{ @"up": @0xF700, @"down": @0xF701, @"left": @0xF702, @"right": @0xF703 };
      if (arrows[keys]) keys = [NSString stringWithFormat:@"%C", (unichar)[arrows[keys] unsignedShortValue]];
      if (keys.length && [keys rangeOfComposedCharacterSequenceAtIndex:0].length == keys.length) {
        it.keyEquivalent = keys;
        it.keyEquivalentModifierMask = with;
        SEL does = act == @selector(chosen:) ? ui_text_does(keys, with) : NULL;
        if (does) ui_yield(does);
      }
    }
    [m addItem:it];
    if (!ours) [ui_added addObject:it];
  }
}
// File goes before Edit, the others before Window; lines for a menu every
// program has go at its end.
static void ui_menus(NSArray<NSString *> *f) {
  NSMenu *bar = NSApp.mainMenu;
  for (NSMenuItem *it in ui_added) [it.menu removeItem:it];
  ui_added = [NSMutableArray array];
  for (NSArray *had in ui_yielded) {
    NSMenuItem *it = had[0];
    it.hidden = NO;
    it.keyEquivalent = had[1];
  }
  ui_yielded = [NSMutableArray array];
  for (NSUInteger i = 0; i * 4 + 4 < f.count; i++) {
    NSString *title = f[i * 4 + 2];
    i++;
    NSMenu *m = nil;
    for (NSMenuItem *it in bar.itemArray) if ([it.submenu.title isEqual:title]) m = it.submenu;
    if (m) {
      NSMenuItem *line = NSMenuItem.separatorItem;
      [m addItem:line];
      [ui_added addObject:line];
      ui_menu(m, f, &i, NO, @selector(chosen:));
      continue;
    }
    m = [[NSMenu alloc] initWithTitle:title];
    m.autoenablesItems = NO;
    ui_menu(m, f, &i, YES, @selector(chosen:));
    NSMenuItem *it = [[NSMenuItem alloc] init];
    it.submenu = m;
    [bar insertItem:it atIndex:[title isEqual:@"File"] ? 1 : bar.numberOfItems - 1];
    [ui_added addObject:it];
  }
}
// The menu of a canvas, where the other button went down. Not from here: it
// stays in its own loop until it goes, and the program's changes come in
// meanwhile.
static void ui_pop(LimenUi *u, NSArray<NSString *> *f) {
  NSMenu *m = [[NSMenu alloc] initWithTitle:@""];
  m.autoenablesItems = NO;
  NSUInteger i = 0;
  ui_menu(m, [@[@"U"] arrayByAddingObjectsFromArray:f], &i, YES, @selector(picked:));
  LimenCanvas *c = (LimenCanvas *)u.inner;
  int ident = u.ident;
  CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopDefaultMode, ^{
    if (!c.window) return;
    ui_asked = ident;
    ui_popped = m;
    [m popUpMenuPositioningItem:nil atLocation:c.aside inView:c];
  });
  CFRunLoopWakeUp(CFRunLoopGetMain());
}
// The menu of a widget, or of the list's line it is asked for on: the program
// says what is in it as it opens. AppKit goes from what the pointer is over to
// what that is in until one has a menu.
@interface LimenAside : NSMenu <NSMenuDelegate>
@property (weak) LimenUi *of;
@property int ident;
@property NSInteger row;
@property NSString *says;   // that row's text
@end
@implementation LimenAside
- (void)menuNeedsUpdate:(NSMenu *)m {
  [self removeAllItems];
  LimenUi *u = self.of;
  NSInteger row = u.kind == 'w' ? ((NSTableView *)u.inner).clickedRow : -1;
  if ([u.asks containsString:@"r"] && row >= 0 && (NSUInteger)row < u.rows.count && [self lines:u row:row title:u.rows[(NSUInteger)row]]) return;
  // one that has none stands for what it is in
  for (; u; u = u.box) if ([u.asks containsString:@"m"] && [self lines:u row:-1 title:@""]) return;
}
- (BOOL)lines:(LimenUi *)u row:(NSInteger)row title:(NSString *)title {
  int n;
  char **f = ui_ask(u.ident, row, row < 0 ? "m" : "r", title.UTF8String, &n);
  if (!f) return NO;
  NSMutableArray<NSString *> *all = [NSMutableArray arrayWithObject:@"m"];
  for (int i = 0; i < n; i++) [all addObject:ui_string(f[i], strlen(f[i]))];
  ui_asked_free(f);
  self.ident = u.ident;
  self.row = row;
  self.says = title;
  NSUInteger i = 0;
  ui_menu(self, all, &i, YES, @selector(took:));
  [self owns:self];
  return YES;
}
- (void)owns:(NSMenu *)m {
  // a menu in it is made when it opens, and what it has then is not this one's
  // yet: there are few lines here, so they are all made at once
  for (NSMenuItem *it in m.itemArray) {
    if (it.submenu) {
      [it.submenu.delegate menuNeedsUpdate:it.submenu];
      [self owns:it.submenu];
    } else if (it.action) it.target = self;
  }
}
- (void)took:(NSMenuItem *)it { ui_took(self.ident, self.row < 0 ? "m" : "r", self.row, self.says.UTF8String, (int)it.tag, ((NSString *)it.representedObject).UTF8String); }
@end
static void ui_asks(LimenUi *u, NSString *what) {
  u.asks = what;
  NSView *v = u.kind == 'w' ? u.inner : u.outer;
  if (![what containsString:@"m"] && ![what containsString:@"r"]) { v.menu = nil; return; }
  if ([v.menu isKindOfClass:LimenAside.class] || strchr("fev", u.kind)) return;   // those have their own
  LimenAside *m = [[LimenAside alloc] initWithTitle:@""];
  m.autoenablesItems = NO;
  m.of = u;
  m.delegate = m;
  v.menu = m;
}
// The menu of a place of the sidebar: which, its title, and the lines.
static void ui_place_menu(LimenWin *w, NSArray<NSString *> *f) {
  NSMenu *m = [[NSMenu alloc] initWithTitle:@""];
  m.autoenablesItems = NO;
  NSUInteger i = 0;
  ui_menu(m, [@[@"F"] arrayByAddingObjectsFromArray:[f subarrayWithRange:NSMakeRange(2, f.count - 2)]], &i, YES, @selector(ofPlace:));
  [w owns:m];
  w.menued = [NSString stringWithFormat:@"%@\x1f%@", f[0], f[1]];
  CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopDefaultMode, ^{
    if (!w.side.window) return;
    ui_popped = m;
    [m popUpMenuPositioningItem:nil atLocation:w.asked inView:w.side];
    for (NSInteger k = 0; k < w.side.numberOfRows; k++) [(LimenLine *)[w.side viewAtColumn:0 row:k makeIfNecessary:NO] hovered];
  });
  CFRunLoopWakeUp(CFRunLoopGetMain());
}
// The menus for when `w` is in front.
static void ui_bar(LimenWin *w) {
  if (w.menus.count < 2) w = ui_wins[@0];
  ui_front = w.ident;
  ui_menus(w.menus ?: @[@"M"]);
}

// ---------- toolbar and sidebar ----------

// A toolbar of its own, or, while only what can be used changes, the same.
static void ui_tools(LimenWin *w, NSArray<NSString *> *f) {
  if ([w.tools isEqual:f]) return;
  BOOL same = w.tools && [ui_kept(w.tools) isEqual:ui_kept(f)];
  w.tools = f;
  w.heads = ui_heads(f);
  w.window.titleVisibility = w.trails ? NSWindowTitleHidden : NSWindowTitleVisible;
  if (!w.shown) return;   // made once, as the window shows (ui_show)
  if (same) {
    for (NSToolbarItem *it in w.window.toolbar.items)
      if ([it isKindOfClass:NSToolbarItemGroup.class]) [w modes:(NSToolbarItemGroup *)it];
      else if (it.action == @selector(tool:)) [w usable:it];
      else if ([it.view isKindOfClass:NSButton.class] && it.view.tag >= 0) [w words:it];   // the sidebar's own is -1
      else if ([it.view isKindOfClass:LimenTrail.class]) [(LimenTrail *)it.view holds:f from:w.heads[(NSUInteger)it.itemIdentifier.integerValue].unsignedIntegerValue];
      else if ([it isKindOfClass:NSMenuToolbarItem.class]) ((NSMenuToolbarItem *)it).menu = [w more:w.heads[(NSUInteger)it.itemIdentifier.integerValue].unsignedIntegerValue];
    return;
  }
  // toolbars of one name show the same buttons
  static int nth;
  NSToolbar *t = [[NSToolbar alloc] initWithIdentifier:[NSString stringWithFormat:@"limen-%d", nth++]];
  t.displayMode = NSToolbarDisplayModeIconOnly;
  t.allowsUserCustomization = NO;
  t.delegate = w;
  // the keys stay with the field, and what is selected in it
  NSText *typed = w.seeker.currentEditor;
  NSRange at = typed.selectedRange;
  BOOL seeks = NO;
  for (NSUInteger i = 0; i < w.heads.count; i++) if ([f[w.heads[i].unsignedIntegerValue * 4] isEqual:@"f"]) seeks = YES;
  if (!seeks) w.seeker = nil;
  w.window.toolbar = t;
  if (typed && seeks && [w.window makeFirstResponder:w.seeker]) w.seeker.currentEditor.selectedRange = at;
}
static void ui_seek(LimenWin *w) {
  NSArray<NSString *> *f = w.seeks;
  if (!w.shown) return;   // once it does, ui_show
  if (!w.seeker || f.count < 2) { w.sent = 0; w.told = nil; return; }
  if (![w.seeker.stringValue isEqual:f[0]]) w.seeker.stringValue = f[0];
  w.told = f[0];
  if (f[1].intValue != w.sent) [w.seeking beginSearchInteraction];
  w.sent = f[1].intValue;
}
// The list is under what is over it, or goes to the top.
static void ui_side_top(LimenWin *w) {
  BOOL on = !w.search.hidden || !w.words.hidden || !w.switcher.hidden;
  [NSLayoutConstraint deactivateConstraints:on ? w.plain : w.under];
  [NSLayoutConstraint activateConstraints:on ? w.under : w.plain];
}
static void ui_switch(LimenWin *w) {
  NSArray<NSString *> *f = w.switches;
  NSSegmentedControl *c = w.switcher;
  if (!c) return;
  c.hidden = f.count < 3;
  ui_side_top(w);
  if (f.count < 3) return;
  NSInteger n = (NSInteger)(f.count - 1) / 2;
  if (c.segmentCount != n) c.segmentCount = n;
  for (NSInteger i = 0; i < n; i++) {
    NSString *icon = f[(NSUInteger)i * 2 + 1], *text = f[(NSUInteger)i * 2 + 2];
    [c setImage:ui_icon(icon, text) forSegment:i];
    [c setImageScaling:NSImageScaleProportionallyDown forSegment:i];
    [c setToolTip:text forSegment:i];
  }
  c.selectedSegment = f[0].integerValue < n ? f[0].integerValue : -1;
}
// The buttons at the sidebar's foot, plain as those of a canvas are.
static void ui_foot(LimenWin *w) {
  if (!w.foot) return;
  NSArray<NSString *> *f = w.footing;
  NSMutableArray<NSNumber *> *at = [NSMutableArray array];
  for (NSUInteger i = 0, in = 0; i + 3 < f.count; i += 4) {
    if ([f[i] isEqual:@">"]) in--;
    if ([f[i] isEqual:@"<"]) in++;
    if (!in && ([f[i] isEqual:@"a"] || [f[i] isEqual:@"o"])) [at addObject:@(i / 4)];
    if ([f[i] isEqual:@"o"]) in++;
  }
  w.foot.hidden = !at.count;
  [NSLayoutConstraint deactivateConstraints:at.count ? w.whole : w.over_foot];
  [NSLayoutConstraint activateConstraints:at.count ? w.over_foot : w.whole];
  while (w.foot.arrangedSubviews.count > at.count) [w.foot.arrangedSubviews.lastObject removeFromSuperview];
  for (NSUInteger k = 0; k < at.count; k++) {
    if (k == w.foot.arrangedSubviews.count) {
      NSButton *b = [NSButton buttonWithTitle:@"" target:w action:@selector(stands:)];
      b.bezelStyle = NSBezelStyleRecessed;
      [b setButtonType:NSButtonTypeMomentaryPushIn];
      b.showsBorderOnlyWhileMouseInside = YES;
      b.refusesFirstResponder = YES;
      b.lineBreakMode = NSLineBreakByTruncatingTail;
      b.imagePosition = NSImageLeading;
      b.imageHugsTitle = YES;
      b.controlSize = NSControlSizeSmall;
      b.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
      b.contentTintColor = ui_soft();
      // the first gives way where there is no room for all
      [b setContentCompressionResistancePriority:k ? 499 : 200 forOrientation:NSLayoutConstraintOrientationHorizontal];
      [w.foot addView:b inGravity:NSStackViewGravityLeading];
    }
    NSButton *b = w.foot.arrangedSubviews[k];
    NSUInteger i = at[k].unsignedIntegerValue * 4;
    b.tag = at[k].integerValue;
    if (![b.title isEqual:f[i + 2]]) b.title = f[i + 2];
    b.image = f[i + 1].length ? ui_icon(f[i + 1], f[i + 2]) : nil;
    b.toolTip = f[i + 2];   // it may be cut
    b.enabled = [f[i + 3] containsString:@"u"];
  }
}
// The main button stands out once something is written, and is grey while it
// is off, as macOS has them.
static void ui_words_main(LimenWin *w) {
  NSButton *b = w.deeds.arrangedSubviews.firstObject;
  BOOL out = b.enabled && w.words.stringValue.length;
  b.keyEquivalent = out ? @"\r" : @"";   // AppKit paints a button with this key in the accent
  b.keyEquivalentModifierMask = out ? NSEventModifierFlagCommand : 0;
  b.bezelColor = out ? ui_ink(UI_ACCENT, NSColor.controlAccentColor) : nil;
}
static void ui_words(LimenWin *w) {
  NSArray<NSString *> *f = w.writing;
  if (!w.words) return;
  w.words.hidden = w.deeds.hidden = f.count < 3;
  ui_side_top(w);
  if (f.count < 3) return;
  if (![w.words.stringValue isEqual:f[0]]) {
    w.words.stringValue = f[0];
    [w.words invalidateIntrinsicContentSize];
  }
  if (![w.words.accessibilityLabel isEqual:f[1]]) {   // the hint stays on one line, and its end is cut
    NSMutableParagraphStyle *one = [[NSMutableParagraphStyle alloc] init];
    one.lineBreakMode = NSLineBreakByTruncatingTail;
    w.words.placeholderAttributedString = [[NSAttributedString alloc] initWithString:f[1] attributes:@{ NSFontAttributeName: w.words.font, NSForegroundColorAttributeName: NSColor.placeholderTextColor, NSParagraphStyleAttributeName: one }];
    w.words.accessibilityLabel = f[1];
  }
  if (f[2].intValue != w.wrote) [w.window makeFirstResponder:w.words];
  w.wrote = f[2].intValue;
  // the buttons stay while they are the same, for the one that is pressed
  f = [w beneath];
  NSMutableArray<NSNumber *> *at = [NSMutableArray array];
  NSMutableString *is = [NSMutableString string];
  for (NSUInteger i = 0, in = 0; i + 3 < f.count; i += 4) {
    if ([f[i] isEqual:@">"]) in--;
    if ([f[i] isEqual:@"<"]) in++;
    if (!in && ([f[i] isEqual:@"a"] || [f[i] isEqual:@"o"])) {
      [at addObject:@(i / 4)];
      [is appendFormat:@"%@%@\n", f[i], f[i + 1]];
    }
    if ([f[i] isEqual:@"o"]) in++;
  }
  if (![is isEqual:w.deeds.identifier]) {
    for (NSView *k in w.deeds.arrangedSubviews.copy) [k removeFromSuperview];
    for (NSUInteger k = 0; k < at.count; k++) {
      NSButton *b = [NSButton buttonWithTitle:@"" target:w action:@selector(deed:)];
      [b setContentHuggingPriority:k ? NSLayoutPriorityRequired : 1 forOrientation:NSLayoutConstraintOrientationHorizontal];
      [b setContentCompressionResistancePriority:k ? NSLayoutPriorityRequired : 1 forOrientation:NSLayoutConstraintOrientationHorizontal];
      b.lineBreakMode = NSLineBreakByTruncatingTail;
      b.imageHugsTitle = YES;   // both in the middle, side by side
      if (k) [b.widthAnchor constraintEqualToConstant:30].active = YES;
      [w.deeds addArrangedSubview:b];
    }
    w.deeds.identifier = is;
  }
  for (NSUInteger k = 0; k < at.count; k++) {
    NSButton *b = w.deeds.arrangedSubviews[k];
    NSUInteger i = at[k].unsignedIntegerValue * 4;
    b.tag = at[k].integerValue;
    b.title = k ? @"" : f[i + 2];
    b.image = f[i + 1].length ? ui_icon(f[i + 1], f[i + 2]) : nil;
    b.imagePosition = !b.image ? NSNoImage : k ? NSImageOnly : NSImageLeading;
    b.toolTip = k ? f[i + 2] : nil;
    b.accessibilityLabel = f[i + 2];
    b.enabled = [f[i + 3] containsString:@"u"];
  }
  ui_words_main(w);
}
static void ui_search(LimenWin *w) {
  NSArray<NSString *> *f = w.searched;
  if (!w.search) return;
  BOOL on = f.count > 1;
  w.search.hidden = !on;
  ui_side_top(w);
  if (!on) return;
  if (![w.search.stringValue isEqual:f[0]]) w.search.stringValue = f[0];
  w.search.placeholderString = f[1];
  int times = f.count > 2 ? f[2].intValue : 0;
  if (times != w.sought) [w.window makeFirstResponder:w.search];
  w.sought = times;
}
// The name of a place is written where it stands.
static void ui_christen(LimenWin *w, NSArray<NSString *> *f) {
  NSTextField *had = w.namer;
  // the same name in another line, or in a list that came anew: what is
  // written so far goes with it
  NSString *so = had && f.count > 1 && [f[1] isEqual:w.naming[1]] ? had.stringValue : nil;
  w.namer = nil;
  w.naming = f.count > 1 ? f : nil;
  if (had) {
    if (had.currentEditor) [w.window makeFirstResponder:nil];
    had.editable = had.drawsBackground = NO;
    had.superview.superview.needsDisplay = YES;
  }
  NSInteger i = f.count > 1 ? f[0].integerValue : -1;
  if (i < 0 || i >= w.side.numberOfRows) return;
  [w.side scrollRowToVisible:i];
  NSTextField *t = ((LimenLine *)[w.side viewAtColumn:0 row:i makeIfNecessary:YES]).title;
  if (!t) return;
  t.stringValue = so ?: f[1];
  t.delegate = w;
  t.editable = YES;
  NSView *row = [w.side rowViewAtRow:i makeIfNecessary:YES];
  t.drawsBackground = ![row isKindOfClass:LimenRow.class];   // which has a ground of its own for it
  t.focusRingType = t.drawsBackground ? NSFocusRingTypeDefault : NSFocusRingTypeNone;
  t.backgroundColor = NSColor.textBackgroundColor;
  row.needsDisplay = YES;
  w.namer = t;
  if ([t.superview isKindOfClass:LimenLine.class]) [(LimenLine *)t.superview hovered];   // without its button meanwhile
  [w.window makeFirstResponder:t];   // which selects all of it
  if (!t.drawsBackground) ((NSTextView *)t.currentEditor).drawsBackground = NO;   // it would all the same
  if (so && ![so isEqual:f[1]]) t.currentEditor.selectedRange = NSMakeRange(so.length, 0);
}
// It is over: the text gets the keys, unless the user went elsewhere.
// The text of the window's first editor gets the keys.
static BOOL ui_to_canvas(NSWindow *w, NSEvent *e) {
  for (NSNumber *i in [ui_all.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
    if (ui_all[i].kind != 'v' || ui_all[i].inner.window != w) continue;
    [(LimenCanvas *)ui_all[i].inner pressed:ui_key(e) with:e];
    return YES;
  }
  return NO;
}
static void ui_to_text(LimenWin *w) {
  NSView *next = nil;
  for (NSNumber *i in [ui_all.allKeys sortedArrayUsingSelector:@selector(compare:)])
    if (ui_all[i].kind == 'e' && ui_all[i].outer.window == w.window) { next = ui_all[i].inner; break; }
  [w.window makeFirstResponder:next];
}
static void ui_named(LimenWin *w, NSString *name, BOOL on) {
  NSTextField *t = w.namer;
  if (!t) return;
  w.namer = nil;
  w.naming = nil;
  t.editable = t.drawsBackground = NO;
  t.superview.superview.needsDisplay = YES;
  if (on) {
    // once AppKit is done with the field
    dispatch_async(dispatch_get_main_queue(), ^{ if (!w.namer) ui_to_text(w); });
  }
  ui_event(-9, w.ident, name != nil, name.UTF8String ?: "");
}
// The sidebar's ground, off the program's own `Paper`: the platform's shows what
// is behind the window, which may be as dark as the page.
@interface LimenSide : NSView
@end
@implementation LimenSide
- (BOOL)wantsUpdateLayer { return YES; }
- (void)updateLayer { self.layer.backgroundColor = ui_raised(0.045, 0.016, NSColor.clearColor).CGColor; }
@end
// f is nil for no sidebar, which is not one with no places in it
static void ui_side(LimenWin *w, NSInteger at, NSArray<NSString *> *f) {
  if (!w.shown) {   // made as the window shows, once it has its size (ui_show)
    w.places = f;
    w.at = at;
    return;
  }
  NSRect frame = w.window.frame;
  BOOL had = w.side != nil;
  NSArray<NSString *> *was = w.places;
  w.places = f;
  if (had != (f != nil)) {
    w.side = nil;
    w.search = nil;
    w.words = nil;
    w.deeds = nil;
    w.switcher = nil;
    w.foot = nil;
    [w.page removeFromSuperview];
    if (f) {
      LimenPlaces *t = [[LimenPlaces alloc] init];
      t.win = w;
      t.target = w;
      t.action = @selector(pressed:);
      [t addTableColumn:[[NSTableColumn alloc] initWithIdentifier:@"place"]];
      t.headerView = nil;
      t.style = NSTableViewStyleSourceList;
      t.rowSizeStyle = NSTableViewRowSizeStyleDefault;   // as the user has it in System Settings
      t.backgroundColor = NSColor.clearColor;
      t.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
      t.allowsMultipleSelection = NO;
      t.allowsEmptySelection = YES;
      t.accessibilityLabel = @"Sidebar";
      t.dataSource = w;
      t.delegate = w;
      w.side = t;
      NSScrollView *s = [[NSScrollView alloc] init];
      s.drawsBackground = NO;
      s.hasVerticalScroller = YES;
      s.autohidesScrollers = YES;
      s.documentView = t;
      NSViewController *a = [[NSViewController alloc] init], *b = [[NSViewController alloc] init];
      NSView *all = [[LimenSide alloc] init];
      all.wantsLayer = YES;
      NSSearchField *q = [[NSSearchField alloc] init];
      q.delegate = w;
      LimenWords *words = [[LimenWords alloc] init];
      words.delegate = w;
      words.font = [NSFont systemFontOfSize:NSFont.systemFontSize];
      words.bezelStyle = NSTextFieldRoundedBezel;
      words.cell.usesSingleLineMode = NO;
      words.cell.wraps = YES;
      words.cell.scrollable = NO;
      words.lineBreakMode = NSLineBreakByWordWrapping;
      [words setContentCompressionResistancePriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
      NSStackView *deeds = [[NSStackView alloc] init];
      deeds.spacing = 6;
      deeds.distribution = NSStackViewDistributionFill;
      NSSegmentedControl *row = [[NSSegmentedControl alloc] init];
      row.trackingMode = NSSegmentSwitchTrackingSelectOne;
      row.segmentDistribution = NSSegmentDistributionFillEqually;
      row.refusesFirstResponder = YES;
      row.target = w;
      row.action = @selector(switched:);
      row.accessibilityLabel = @"Views";
      [row setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
      // what is hidden in it takes no room
      NSStackView *over = [NSStackView stackViewWithViews:@[row, q, words, deeds]];
      over.orientation = NSUserInterfaceLayoutOrientationVertical;
      over.spacing = UI_NEAR;
      for (NSView *k in @[row, q, words, deeds]) [k.widthAnchor constraintEqualToAnchor:over.widthAnchor].active = YES;
      row.hidden = words.hidden = deeds.hidden = YES;
      NSStackView *foot = [[NSStackView alloc] init];
      foot.spacing = 2;
      foot.hidden = YES;
      for (NSView *k in @[s, over, foot]) {
        k.translatesAutoresizingMaskIntoConstraints = NO;
        [all addSubview:k];
      }
      w.search = q;
      w.words = words;
      w.deeds = deeds;
      w.switcher = row;
      w.foot = foot;
      w.whole = @[[s.bottomAnchor constraintEqualToAnchor:all.bottomAnchor]];
      w.over_foot = @[[s.bottomAnchor constraintEqualToAnchor:foot.topAnchor constant:-4]];
      w.plain = @[[s.topAnchor constraintEqualToAnchor:all.topAnchor]];
      w.under = @[[s.topAnchor constraintEqualToAnchor:over.bottomAnchor constant:UI_NEAR]];
      [NSLayoutConstraint activateConstraints:@[
        [over.topAnchor constraintEqualToAnchor:all.safeAreaLayoutGuide.topAnchor constant:4],
        [over.leadingAnchor constraintEqualToAnchor:all.leadingAnchor constant:10],
        [over.trailingAnchor constraintEqualToAnchor:all.trailingAnchor constant:-10],
        [s.leadingAnchor constraintEqualToAnchor:all.leadingAnchor],
        [s.trailingAnchor constraintEqualToAnchor:all.trailingAnchor],
        // clear of the window's round corner
        [foot.leadingAnchor constraintEqualToAnchor:all.leadingAnchor constant:8],
        [foot.trailingAnchor constraintEqualToAnchor:all.trailingAnchor constant:-8],
        [foot.bottomAnchor constraintEqualToAnchor:all.bottomAnchor constant:-2]]];
      BOOL wide = (f.count && !f[0].length) || w.searched.count > 1 || w.writing.count > 2;   // for lines of two, for steps under sections, and for a field
      for (NSUInteger i = 1; i < f.count; i += 3) wide = wide || ui_is_section(f[i]);
      all.frame = NSMakeRect(0, 0, wide ? 260 : 200, NSHeight(w.page.frame));
      a.view = all;
      ui_search(w);
      ui_words(w);
      ui_switch(w);
      ui_foot(w);
      b.view = w.page;
      NSSplitViewController *split = [[NSSplitViewController alloc] init];
      NSSplitViewItem *side = [NSSplitViewItem sidebarWithViewController:a];
      side.minimumThickness = 170;
      side.maximumThickness = 320;
      [split addSplitViewItem:side];
      [split addSplitViewItem:[NSSplitViewItem splitViewItemWithViewController:b]];
      split.view.frame = NSMakeRect(0, 0, NSWidth(frame), NSHeight(frame));   // which the window takes on
      // the sidebar goes up beside the title
      w.window.styleMask |= NSWindowStyleMaskFullSizeContentView;
      w.window.contentViewController = split;
    } else {
      w.window.contentViewController = nil;
      w.window.styleMask &= ~NSWindowStyleMaskFullSizeContentView;
      w.page.translatesAutoresizingMaskIntoConstraints = YES;
      w.window.contentView = w.page;
    }
    // a new content brings a size of its own
    if (!NSEqualRects(w.window.frame, frame)) [w.window setFrame:frame display:w.window.visible];
    // the toolbar has the sidebar's button
    NSArray<NSString *> *tools = w.tools ?: @[];
    w.tools = nil;
    ui_tools(w, tools);
  }
  if (!f) return;
  if (![was isEqual:f]) {
    // what is written so far goes on in the new list
    NSArray<NSString *> *naming = w.namer ? w.naming : nil;
    NSString *so = w.namer.stringValue;
    if (naming) ui_christen(w, nil);
    [w.side reloadData];
    if (naming) {
      ui_christen(w, naming);
      if (w.namer && ![so isEqual:naming[1]]) {
        w.namer.stringValue = so;
        w.namer.currentEditor.selectedRange = NSMakeRange(so.length, 0);
      }
    }
  }
  if (at >= 0 && at < (NSInteger)f.count / 3) [w.side selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)at] byExtendingSelection:NO];
  else [w.side deselectAll:nil];
}

// ---------- windows ----------

static void ui_win_new(int ident, NSString *title, CGFloat width, CGFloat height) {
  LimenWin *w = [[LimenWin alloc] init];
  NSWindow *x = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, width, height)
                                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                              backing:NSBackingStoreBuffered defer:NO];
  x.releasedWhenClosed = NO;
  x.restorable = NO;
  x.tabbingMode = NSWindowTabbingModeDisallowed;
  x.title = title;
  x.delegate = ui_target;
  x.toolbarStyle = NSWindowToolbarStyleUnified;
  if (ui_has_ink(UI_PAPER)) {   // the bar over it too, not what is behind the window
    x.backgroundColor = ui_ink(UI_PAPER, nil);
    x.titlebarAppearsTransparent = YES;
  }
  w.ident = ident;
  w.window = x;
  w.page = [[NSView alloc] init];
  x.contentView = w.page;
  if (ident) {   // a step down from the first, and further where one stands already
    NSPoint at = NSMakePoint(NSMinX(ui_window.frame), NSMaxY(ui_window.frame));
    for (BOOL taken = YES; taken;) {
      at = NSMakePoint(at.x + 30, at.y - 30);
      taken = NO;
      for (LimenWin *o in ui_wins.allValues) taken = taken || (fabs(NSMinX(o.window.frame) - at.x) < 15 && fabs(NSMaxY(o.window.frame) - at.y) < 15);
    }
    [x setFrameTopLeftPoint:at];
  } else {
    [x center];
    ui_window = x;
  }
  ui_wins[@(ident)] = w;
}
// What is in it, whose widgets go.
static void ui_empty(LimenWin *w) {
  for (LimenUi *u in ui_all.allValues) if (u.outer.superview == w.page) ui_forget(u);
}
static void ui_win_end(LimenWin *w) {
  ui_empty(w);
  w.window.delegate = nil;
  [w.window orderOut:nil];
  [w.window close];
  [ui_wins removeObjectForKey:@(w.ident)];
  if (ui_front == w.ident && w.ident) ui_bar(ui_wins[@0]);
}
// ---------- tabs ----------

#define UI_STRIP 36
@implementation LimenTab
- (instancetype)init {
  if (!(self = [super initWithFrame:NSZeroRect])) return nil;
  self.wantsLayer = YES;
  self.layer.cornerRadius = 7;
  NSTextField *l = [NSTextField labelWithString:@""];
  l.font = [NSFont systemFontOfSize:12];
  l.lineBreakMode = NSLineBreakByTruncatingTail;
  l.alignment = NSTextAlignmentCenter;
  [l setContentCompressionResistancePriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
  NSButton *b = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"xmark" accessibilityDescription:@"Close Tab"] target:self action:@selector(close:)];
  b.bordered = NO;
  b.imagePosition = NSImageOnly;
  b.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:9 weight:NSFontWeightSemibold];
  b.contentTintColor = NSColor.secondaryLabelColor;
  b.toolTip = @"Close Tab";
  b.refusesFirstResponder = YES;
  b.hidden = YES;
  for (NSView *k in @[l, b]) {
    k.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:k];
  }
  [NSLayoutConstraint activateConstraints:@[
    [l.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    [l.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:24],
    [l.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-24],
    [b.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    [b.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-4],
    [b.widthAnchor constraintEqualToConstant:18],
    [b.heightAnchor constraintEqualToConstant:18]]];
  self.title = l;
  self.shut = b;
  [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInActiveApp | NSTrackingInVisibleRect owner:self userInfo:nil]];
  return self;
}
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return NO; }
- (BOOL)wantsUpdateLayer { return YES; }
- (void)updateLayer {
  self.layer.backgroundColor = self.seen || self.over ? [NSColor.labelColor colorWithAlphaComponent:self.seen ? 0.08 : 0.04].CGColor : nil;
  self.title.textColor = self.seen ? NSColor.labelColor : NSColor.secondaryLabelColor;
}
- (void)mouseEntered:(NSEvent *)e { self.over = YES; self.shut.hidden = NO; self.needsDisplay = YES; }
- (void)mouseExited:(NSEvent *)e { self.over = NO; self.shut.hidden = YES; self.needsDisplay = YES; }
- (void)go { if (self.does) self.does(NO); else if (!self.seen) ui_event(-17, self.win.ident, self.nth, self.said.UTF8String); }
- (void)mouseDown:(NSEvent *)e { [self go]; }
- (void)otherMouseUp:(NSEvent *)e { [self close:nil]; }
- (void)close:(id)from { if (self.does) self.does(YES); else ui_event(-17, self.win.ident, -1 - self.nth, self.said.UTF8String); }
- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityRadioButtonRole; }
- (NSAccessibilitySubrole)accessibilitySubrole { return NSAccessibilityTabButtonSubrole; }
- (NSString *)accessibilityLabel { return self.title.stringValue.length ? self.title.stringValue : self.toolTip; }
- (id)accessibilityValue { return @(self.seen); }
- (NSArray<NSAccessibilityCustomAction *> *)accessibilityCustomActions { return @[[[NSAccessibilityCustomAction alloc] initWithName:@"Close Tab" handler:^BOOL { [self close:nil]; return YES; }]]; }
- (BOOL)accessibilityPerformPress { [self go]; return YES; }
@end
@interface LimenStrip : NSView
@property NSMutableArray<LimenTab *> *all;
@end
@implementation LimenStrip
- (BOOL)isFlipped { return YES; }
- (void)layout {
  [super layout];
  CGFloat n = self.all.count, wide = n ? floor(MIN((NSWidth(self.bounds) - 16 - 4 * (n - 1)) / n, 220)) : 0;
  for (NSUInteger i = 0; i < self.all.count; i++) self.all[i].frame = NSMakeRect(8 + (wide + 4) * i, 4, wide, UI_STRIP - 9);
}
- (void)drawRect:(NSRect)dirty {
  [NSColor.separatorColor set];
  NSRectFillUsingOperation(NSMakeRect(0, UI_STRIP - 1, NSWidth(self.bounds), 1), NSCompositingOperationSourceOver);
}
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityTabGroupRole; }
@end
// The strip as the window's tabs are, over what it shows, which goes under it.
static void ui_strip(LimenWin *w) {
  if (!w.under_strip) return;   // it shows nothing yet
  NSArray<NSString *> *f = w.tabs;
  LimenStrip *s = (LimenStrip *)w.strip;
  if (f.count < 4) {
    if (s) { w.under_strip.constant -= UI_STRIP; [s removeFromSuperview]; w.strip = nil; }
    return;
  }
  if (!s) {
    s = [[LimenStrip alloc] init];
    s.all = [NSMutableArray array];
    s.translatesAutoresizingMaskIntoConstraints = NO;
    [w.page addSubview:s];
    NSLayoutGuide *safe = w.page.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
      [s.topAnchor constraintEqualToAnchor:safe.topAnchor],
      [s.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
      [s.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
      [s.heightAnchor constraintEqualToConstant:UI_STRIP]]];
    w.strip = s;
    w.under_strip.constant += UI_STRIP;
  }
  NSUInteger n = (f.count - 1) / 3;
  while (s.all.count > n) { [s.all.lastObject removeFromSuperview]; [s.all removeLastObject]; }
  while (s.all.count < n) {
    LimenTab *t = [[LimenTab alloc] init];
    [s addSubview:t];
    [s.all addObject:t];
  }
  for (NSUInteger i = 0; i < n; i++) {
    LimenTab *t = s.all[i];
    t.win = w;
    t.nth = (NSInteger)i;
    t.said = f[1 + i * 3 + 1];
    // without what says how it stands in a sidebar
    NSCharacterSet *signs = [NSCharacterSet characterSetWithRange:NSMakeRange(1, 31)];
    NSString *title = [t.said stringByTrimmingCharactersInSet:signs];
    t.title.stringValue = title;
    t.toolTip = title;
    t.seen = (NSInteger)i == f[0].integerValue;
    t.needsDisplay = YES;
  }
  s.needsLayout = YES;
}
static void ui_show(LimenWin *w, LimenUi *u) {
  if (!u) return;
  ui_settle();
  NSView *page = w.page, *v = u.outer;
  BOOL sized = u.kind == 'v' || ui_writes(u);
  // one that goes up to the window's top, in the place of its bar
  BOOL tops = u.kind == 'v' && ((LimenCanvas *)u.inner).takenBy && !w.tools.count && !w.places;
  if (!w.shown) {
    // with a toolbar, though it has nothing in it, the title bar is the tall one
    NSArray<NSString *> *tools = w.tools ?: @[], *places = w.places;
    w.shown = YES;
    w.tools = tools;
    if (places) {
      // its size first, while there is nothing in it: each size lays out all
      // that is
      if (sized) {
        w.window.styleMask |= NSWindowStyleMaskFullSizeContentView;
        [w.window setContentSize:NSMakeSize(1100, 700)];
      }
      w.places = nil;
      ui_side(w, w.at, places);   // and the toolbar
      if (w.naming) ui_christen(w, w.naming);
    } else {
      if (tops) {
        w.window.styleMask |= NSWindowStyleMaskFullSizeContentView;
        w.window.titlebarAppearsTransparent = YES;
        w.window.titleVisibility = NSWindowTitleHidden;
      } else {
        w.tools = nil;
        ui_tools(w, tools);
      }
    }
    // a window grows by its toolbar, but not where the sidebar goes up beside
    // it (a canvas has a size of its own, below)
    if (!sized && w.window.styleMask & NSWindowStyleMaskFullSizeContentView) {
      NSRect r = w.window.frame;
      CGFloat bar = NSHeight(r) - NSHeight(w.window.contentLayoutRect);
      [w.window setFrame:NSMakeRect(NSMinX(r), NSMinY(r) - bar, NSWidth(r), NSHeight(r) + bar) display:NO];
    }
  }
  ui_empty(w);
  for (NSView *k in [page.subviews copy]) [k removeFromSuperview];
  w.strip = nil;
  [page addSubview:v];
  // clear of the title and toolbar, which a window with a sidebar has over it
  NSLayoutGuide *safe = page.safeAreaLayoutGuide;
  // a canvas alone fills the window to its edges, as an editor and what is
  // around it do, and wants a large one
  CGFloat room = sized ? 0 : UI_ROOM;
  if (!room && !w.window.visible) {
    NSSize big = NSMakeSize(1100, 700);
    if (!NSEqualSizes([w.window contentRectForFrameRect:w.window.frame].size, big)) [w.window setContentSize:big];
    if (!w.ident) [w.window center];
  }
  w.under_strip = [v.topAnchor constraintEqualToAnchor:tops ? page.topAnchor : safe.topAnchor constant:room];
  ui_strip(w);
  [NSLayoutConstraint activateConstraints:@[
    w.under_strip,
    [v.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:room],
    [v.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-room],
    [v.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-room]]];
  if (!w.window.visible) {
    // typing goes to the first field, not to the sidebar
    for (NSNumber *i in [ui_all.allKeys sortedArrayUsingSelector:@selector(compare:)])
      if ((ui_all[i].kind == 'f' || ui_all[i].kind == 'e') && ui_all[i].outer.window == w.window) { w.window.initialFirstResponder = ui_all[i].inner; break; }
    [w.window makeKeyAndOrderFront:nil];
    if (!w.ident) [NSApp activateIgnoringOtherApps:YES];
    ui_seek(w);
  }
}

// raw is the third field, as it came
static void ui_do(NSArray<NSString *> *f, const char *raw, size_t len) {
  unichar op = [f[0] characterAtIndex:0];
  if (op == 'N') { ui_new(f[1].intValue, (char)[f[2] characterAtIndex:0]); return; }
  if (op == 'W' || op == 'X' || op == 'M' || op == 'C' || op == 'B' || op == 'S' || op == 'b' || op == 'c' || op == 'd' || op == 'Q' || op == 'q' || op == 'L' || op == 'Z' || op == 'O' || op == 'F' || op == 'o' || op == 'h' || op == 't') {   // a window's
    LimenWin *w = ui_wins[@(f[1].intValue)];
    if (op == 'W') {
      if (!w) { ui_win_new(f[1].intValue, f[2], 480, 360); return; }
      w.window.title = f[2];
      w.window.subtitle = f.count > 3 ? f[3] : @"";
    }
    else if (!w) return;
    else if (op == 'X') ui_win_end(w);
    else if (op == 'C') ui_show(w, ui_get(f[2]));
    else if (op == 'B') ui_tools(w, [f subarrayWithRange:NSMakeRange(2, f.count - 2)]);
    else if (op == 'S') ui_side(w, f.count > 2 ? f[2].integerValue : -1, f.count > 2 ? [f subarrayWithRange:NSMakeRange(3, f.count - 3)] : nil);
    else if (op == 'Z') ui_marks(w, [f subarrayWithRange:NSMakeRange(2, f.count - 2)]);
    else if (op == 'O') ui_offers(w, [f subarrayWithRange:NSMakeRange(2, f.count - 2)]);
    else if (op == 'o') w.kinds = [f subarrayWithRange:NSMakeRange(2, f.count - 2)];
    else if (op == 'h') ui_take_parts(w, [f subarrayWithRange:NSMakeRange(2, f.count - 2)]);
    else if (op == 't') { w.tabs = [f subarrayWithRange:NSMakeRange(2, f.count - 2)]; ui_strip(w); }
    else if (op == 'F') ui_place_menu(w, [f subarrayWithRange:NSMakeRange(2, f.count - 2)]);
    else if (op == 'L') ui_christen(w, [f subarrayWithRange:NSMakeRange(2, f.count - 2)]);
    else if (op == 'b') {
      w.switches = [f subarrayWithRange:NSMakeRange(2, f.count - 2)];
      ui_switch(w);
    } else if (op == 'd') {
      NSString *was = w.below.firstObject ?: @"";
      w.below = [f subarrayWithRange:NSMakeRange(2, f.count - 2)];
      ui_foot(w);
      if (![was isEqual:w.below.firstObject ?: @""]) [w.side noteHeightOfRowsWithIndexesChanged:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, (NSUInteger)w.side.numberOfRows)]];
    } else if (op == 'c') {
      w.writing = [f subarrayWithRange:NSMakeRange(2, f.count - 2)];
      ui_words(w);
    } else if (op == 'Q') {
      w.searched = [f subarrayWithRange:NSMakeRange(2, f.count - 2)];
      ui_search(w);
    } else if (op == 'q') {
      w.seeks = [f subarrayWithRange:NSMakeRange(2, f.count - 2)];
      ui_seek(w);
    } else {
      w.menus = [@[@"M"] arrayByAddingObjectsFromArray:[f subarrayWithRange:NSMakeRange(2, f.count - 2)]];
      LimenWin *front = ui_win_of(NSApp.keyWindow);
      ui_bar(front ?: ui_wins[@(ui_front)] ?: w);
    }
    return;
  }
  LimenUi *u = ui_get(f[1]);
  if (!u) return;
  switch (op) {
    case 'T': if (u.kind != 'f' || f[2].longLongValue >= u.seq) ui_text(u, f[3], NO); ui_resized(u); break;
    case 'V': if (f[2].longLongValue >= u.seq) ui_value(u, f[3].integerValue); if (u.kind == 'o') ui_resized(u); break;
    case 'A': ui_text(u, f[2], YES); break;
    case 'P':
      if (u.kind == 'v') {
        LimenCanvas *c = (LimenCanvas *)u.inner;
        ui_sketch_free(c.sketch);
        c.sketch = ui_sketch(raw, len);
        [c shown];
        break;
      }
      if (u.kind == 'd') ui_draw(u, raw, len); else ui_picture(u, raw, len); break;
    case 'H':
      if (u.kind == 'a') { ((NSButton *)u.inner).image = ui_icon(f[2], nil); ui_resized(u); break; }
      if (u.kind == 'e') { u.fresh = YES; u.typed = 0; u.texts++; break; }
      ((NSTextField *)u.inner).placeholderString = f[2]; break;
    case 'R': ui_rows(u, (NSUInteger)f[2].integerValue, (NSUInteger)f[3].integerValue, [f subarrayWithRange:NSMakeRange(4, f.count - 4)]); if (u.kind == 'o') ui_resized(u); break;
    case 'K':
      if (u.kind == 'e') { ui_write(u, [f subarrayWithRange:NSMakeRange(3, f.count - 3)], f[2].longLongValue < u.seq); break; }
      [(LimenCanvas *)u.inner place:[f subarrayWithRange:NSMakeRange(3, f.count - 3)] late:f[2].longLongValue < u.seq]; break;
    case 'x': [(LimenCanvas *)u.inner controls:[f subarrayWithRange:NSMakeRange(2, f.count - 2)]]; break;
    case 'y': [(LimenCanvas *)u.inner spoken:[f subarrayWithRange:NSMakeRange(2, f.count - 2)]]; break;
    case 'l': ((LimenCanvas *)u.inner).takenBy = f.count > 3 ? [f subarrayWithRange:NSMakeRange(2, 2)] : nil; break;
    case 'u': [(LimenCanvas *)u.inner hovers:f[2].boolValue]; break;
    case 'J': ui_tint(u, f[3].UTF8String, f[2].longLongValue < u.typed); break;
    case 'Y': ui_board_heard(&((LimenCanvas *)u.inner)->board, f[2].longLongValue); break;
    case 'U': ui_pop(u, [f subarrayWithRange:NSMakeRange(2, f.count - 2)]); break;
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
// program that changes all the time leaves the window time to draw.
static void ui_ack(void) {
  uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), next = ui_acked + NSEC_PER_SEC / 120, nth = ui_nth;
  dispatch_block_t ack = ^{
    if (!ui_window || ui_nth != nth) return;
    ui_acked = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    ui_event(-1, 0, 0, "");
  };
  if (now >= next) ack();
  else dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(next - now)), dispatch_get_main_queue(), ack);
}
static NSString *ui_string(const char *p, size_t len) {
  NSString *s = [[NSString alloc] initWithBytes:p length:len encoding:NSUTF8StringEncoding];
  // what is not UTF-8 is shown as Latin-1 rather than not at all
  return s ?: [[NSString alloc] initWithBytes:p length:len encoding:NSISOLatin1StringEncoding] ?: @"";
}
static void ui_batch(char *ops, size_t len) {
  if (ui_window) {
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
    ui_settle();
    // a canvas has the keyboard as it comes
    for (LimenUi *u in ui_all.allValues) {
      if (u.kind != 'v' || ((LimenCanvas *)u.inner).seen || !u.inner.window) continue;
      ((LimenCanvas *)u.inner).seen = YES;
      [(LimenCanvas *)u.inner focus];
    }
    ui_applying = NO;
    ui_ack();
  }
  free(ops);
}
static void ui_begin(NSString *title, UiEvent event) {
  ui_event = event;
  ui_nth++;
  ui_win_new(0, title, 720, 540);
}
static void ui_end(void) {
  ui_applying = YES;   // a widget that goes says nothing
  for (LimenWin *w in [ui_wins.allValues sortedArrayUsingComparator:^(LimenWin *a, LimenWin *b) { return b.ident < a.ident ? NSOrderedAscending : NSOrderedDescending; }]) ui_win_end(w);
  ui_window = nil;
  ui_front = 0;
  [ui_all removeAllObjects];
  ui_menus(@[@"M"]);
  ui_applying = NO;
}

// ---------- from Limen's tasks ----------

// 0, or 1 when there is a window already
// A window comes: the application starts meanwhile.
int64_t limen_ui_stacks(void) { return 0; }   // one screen for a window: ui.lmn flattens a Stack
void limen_ui_soon(const char *title) {
  pthread_mutex_lock(&ui_mu);
  if (!ui_wanted) {
    ui_name = ui_string(title, strlen(title));
    ui_wanted = YES;
    pthread_cond_signal(&ui_cv);
  }
  pthread_mutex_unlock(&ui_mu);
}
int limen_ui_open(const char *title, UiEvent event) {
  pthread_mutex_lock(&ui_mu);
  BOOL busy = ui_isopen;
  if (!busy) {
    NSString *t = ui_string(title, strlen(title));
    if (!ui_wanted) ui_name = t;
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

// On the task's own thread: the system may ask the user first whether the
// program may paste, and the window goes on meanwhile.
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
    NSString *s = ui_string(text, (size_t)len);
    pthread_mutex_lock(&uc_turn);
    [UI_BOARD clearContents];
    BOOL ok = [UI_BOARD setString:s forType:NSPasteboardTypeString];
    pthread_mutex_unlock(&uc_turn);
    return ok ? 0 : UI_CLIP_LATE;
  }
}
int64_t limen_ui_paste(void) {
  if (ui_clip_shut()) return UI_CLIP_SHUT;
  @autoreleasepool {
    pthread_mutex_lock(&uc_turn);
    NSString *s = [UI_BOARD stringForType:NSPasteboardTypeString];
    pthread_mutex_unlock(&uc_turn);
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
    return d ? ui_clip_keep(d.bytes ?: "", d.length) : UI_CLIP_NONE;
  }
}

// ---------- the first thread ----------

// The menus every program has: without them Command-Q, and copy and paste
// in a field, do nothing.
static void ui_main_menu(void) {
  NSMenu *bar = [[NSMenu alloc] init];
  NSString *name = NSProcessInfo.processInfo.processName;
  NSMenu *app = [[NSMenu alloc] initWithTitle:name];
  if (ui_app_grants()) {   // its name, icon and version, from Info.plist
    [app addItemWithTitle:[@"About " stringByAppendingString:name] action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [app addItem:NSMenuItem.separatorItem];
  }
  [app addItemWithTitle:[@"Hide " stringByAppendingString:name] action:@selector(hide:) keyEquivalent:@"h"];
  [app addItem:NSMenuItem.separatorItem];
  [app addItemWithTitle:[@"Quit " stringByAppendingString:name] action:@selector(terminate:) keyEquivalent:@"q"];
  NSMenu *edit = [[NSMenu alloc] initWithTitle:@"Edit"];
  [edit addItemWithTitle:@"Undo" action:NSSelectorFromString(@"undo:") keyEquivalent:@"z"];
  [edit addItemWithTitle:@"Redo" action:NSSelectorFromString(@"redo:") keyEquivalent:@"Z"];
  [edit addItem:NSMenuItem.separatorItem];
  [edit addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
  [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
  [edit addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
  [edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
  NSMenu *window = [[NSMenu alloc] initWithTitle:@"Window"];
  [window addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
  [window addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
  for (NSMenu *m in @[app, edit, window]) {
    NSMenuItem *it = [[NSMenuItem alloc] init];
    it.submenu = m;
    [bar addItem:it];
  }
  NSApp.mainMenu = bar;
  NSApp.windowsMenu = window;
}
static void ui_connect(int sandboxed) { (void)sandboxed; }
static void ui_run(void) {
  pthread_mutex_lock(&ui_mu);
  while (!ui_wanted && !ui_over) pthread_cond_wait(&ui_cv, &ui_mu);
  BOOL over = !ui_wanted;
  pthread_mutex_unlock(&ui_mu);
  if (over) return;
  @autoreleasepool {
    // `limen run` builds a file called `program`: the menus say the title, or
    // an app's name
    if (ui_app_grants()) NSProcessInfo.processInfo.processName = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"] ?: ui_name;
    else if (ui_name.length) NSProcessInfo.processInfo.processName = ui_name;
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    ui_all = [NSMutableDictionary dictionary];
    ui_wins = [NSMutableDictionary dictionary];
    ui_target = [[LimenWindow alloc] init];
    NSApp.delegate = ui_target;
    ui_main_menu();
    // before the menus, whose line may not be for use now though the text's is
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
      SEL does = ui_text_does(e.charactersIgnoringModifiers, e.modifierFlags);
      return ui_in_text(does) && [NSApp sendAction:does to:nil from:nil] ? nil : e;
    }];
    [NSApp run];
  }
}
static void ui_done(void) {
  pthread_mutex_lock(&ui_mu);
  ui_over = YES;
  if (ui_wanted) dispatch_async(dispatch_get_main_queue(), ^{
    [NSApp stop:nil];
    // stop is looked at after an event
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:YES];
  });
  pthread_cond_signal(&ui_cv);
  pthread_mutex_unlock(&ui_mu);
}

// ---------- the helper that shows file dialogs ----------

// An application with no icon in the Dock and no menus of its own.
static void ui_files_loop(void) {
  @autoreleasepool {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    ui_main_menu();   // the keys for copy and paste in the name's field
    [NSApp run];
  }
}
// Whether the program may have files that the user is said to have given it.
static BOOL ui_files_let(NSArray<NSString *> *paths) {
  NSString *who = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"] ?: NSBundle.mainBundle.executablePath.lastPathComponent ?: @"the program";
  // every one of them, and none with signs that turn its letters around
  NSString *(^plain)(NSString *) = ^(NSString *s) { return [[s componentsSeparatedByCharactersInSet:NSCharacterSet.controlCharacterSet] componentsJoinedByString:@"\ufffd"]; };
  NSAlert *q = [NSAlert new];
  q.messageText = paths.count == 1 ? [NSString stringWithFormat:@"Let %@ read “%@”?", who, plain(paths[0].lastPathComponent)]
                                   : [NSString stringWithFormat:@"Let %@ read these %lu files?", who, (unsigned long)paths.count];
  NSMutableArray<NSString *> *at = [NSMutableArray array];
  for (NSString *p in paths) [at addObject:plain(p.stringByAbbreviatingWithTildeInPath)];
  q.informativeText = [at componentsJoinedByString:@"\n"];
  // not with Enter, which may be on its way to the program
  [q addButtonWithTitle:@"Allow"].keyEquivalent = @"";
  [q addButtonWithTitle:@"Don’t Allow"].keyEquivalent = @"\033";
  q.window.level = NSModalPanelWindowLevel;
  [NSApp activateIgnoringOtherApps:YES];
  return [q runModal] == NSAlertFirstButtonReturn;
}
// The pages of a PDF, one under the other, each as large as the paper: what
// the system prints. A page smaller than that stands in the middle.
@interface LimenPages : NSView { @public CGPDFDocumentRef pdf; }
@end
@implementation LimenPages
- (void)dealloc { CGPDFDocumentRelease(pdf); }
- (BOOL)isFlipped { return YES; }
- (NSSize)paper { NSPrintOperation *o = NSPrintOperation.currentOperation; return (o ? o.printInfo : NSPrintInfo.sharedPrintInfo).paperSize; }
- (BOOL)knowsPageRange:(NSRangePointer)r {
  *r = NSMakeRange(1, CGPDFDocumentGetNumberOfPages(pdf));
  // the user can choose another paper meanwhile
  NSSize z = [self paper];
  [self setFrameSize:NSMakeSize(z.width, z.height * r->length)];
  return YES;
}
- (NSRect)rectForPage:(NSInteger)n { NSSize z = [self paper]; return NSMakeRect(0, z.height * (n - 1), z.width, z.height); }
- (NSPoint)locationOfPrintRect:(NSRect)r { return NSZeroPoint; }
- (void)drawRect:(NSRect)dirty {
  CGContextRef c = NSGraphicsContext.currentContext.CGContext;
  size_t n = CGPDFDocumentGetNumberOfPages(pdf);
  for (size_t i = 1; i <= n; i++) {
    NSRect r = [self rectForPage:(NSInteger)i];
    CGPDFPageRef p = NSIntersectsRect(r, dirty) ? CGPDFDocumentGetPage(pdf, i) : NULL;
    if (!p) continue;
    // smaller ones are made larger too, which CGPDFPageGetDrawingTransform does not do
    CGRect box = CGPDFPageGetBoxRect(p, kCGPDFCropBox);
    if (CGPDFPageGetRotationAngle(p) % 180) box.size = CGSizeMake(box.size.height, box.size.width);
    if (box.size.width <= 0 || box.size.height <= 0) continue;
    CGFloat by = MIN(NSWidth(r) / box.size.width, NSHeight(r) / box.size.height);
    CGContextSaveGState(c);
    CGContextClipToRect(c, r);
    CGContextTranslateCTM(c, NSMidX(r) - box.size.width * by / 2, NSMidY(r) + box.size.height * by / 2);
    CGContextScaleCTM(c, by, -by);
    CGContextConcatCTM(c, CGPDFPageGetDrawingTransform(p, kCGPDFCropBox, CGRectMake(0, 0, box.size.width, box.size.height), 0, true));
    CGContextDrawPDFPage(c, p);
    CGContextRestoreGState(c);
  }
}
@end
static void ui_files_print(const UiAsk *a) {
  NSData *d = [NSData dataWithBytes:a->data length:a->size];   // the pages are read as they are drawn
  CGDataProviderRef from = CGDataProviderCreateWithCFData((__bridge CFDataRef)d);
  LimenPages *v = [[LimenPages alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
  v->pdf = CGPDFDocumentCreateWithProvider(from);
  CGDataProviderRelease(from);
  if (!v->pdf || !CGPDFDocumentIsUnlocked(v->pdf) || !CGPDFDocumentGetNumberOfPages(v->pdf)) { ui_files_picked(NULL, "this is not a PDF that can be printed"); return; }
  NSPrintInfo *i = [NSPrintInfo.sharedPrintInfo copy];
  i.topMargin = i.bottomMargin = i.leftMargin = i.rightMargin = 0;
  i.horizontallyCentered = i.verticallyCentered = NO;
  CGPDFPageRef p = CGPDFDocumentGetPage(v->pdf, 1);
  CGRect box = CGPDFPageGetBoxRect(p, kCGPDFCropBox);
  BOOL side = CGPDFPageGetRotationAngle(p) % 180 != 0;
  i.orientation = (box.size.width > box.size.height) != side ? NSPaperOrientationLandscape : NSPaperOrientationPortrait;
  NSPrintOperation *o = [NSPrintOperation printOperationWithView:v printInfo:i];
  o.jobTitle = ui_string(a->title, strlen(a->title));
  o.printPanel.options |= NSPrintPanelShowsPaperSize | NSPrintPanelShowsOrientation | NSPrintPanelShowsPreview;
  [NSApp activateIgnoringOtherApps:YES];
  ui_files_picked([o runOperation] ? "printed" : NULL, NULL);
}
static void ui_files_dialog(const UiAsk *a) {
  if (a->kind == 'p') { ui_files_print(a); return; }
  if (a->kind == 'g') {
    ui_files_picked(ui_files_let([ui_string(a->name, strlen(a->name)) componentsSeparatedByString:@"\n"]) ? "yes" : NULL, NULL);
    return;
  }
  NSString *title = ui_string(a->title, strlen(a->title));
  NSMutableArray<UTType *> *types = [NSMutableArray array];
  if (*a->kinds)
    for (NSString *k in [ui_string(a->kinds, strlen(a->kinds)) componentsSeparatedByString:@"\n"]) {
      UTType *t = [UTType typeWithFilenameExtension:k];
      if (t) [types addObject:t];
    }
  NSSavePanel *p;
  if (a->kind == 's') {
    p = [NSSavePanel savePanel];
    p.nameFieldStringValue = ui_string(a->name, strlen(a->name));
  } else {
    NSOpenPanel *o = [NSOpenPanel openPanel];
    o.canChooseDirectories = a->kind == 'd';
    o.canChooseFiles = a->kind != 'd' || types.count;
    if (a->kind == 'd') o.prompt = @"Open";
    p = o;
  }
  p.message = title;
  p.canCreateDirectories = YES;
  p.extensionHidden = NO;
  if (types.count) p.allowedContentTypes = types;
  // it belongs to no window of this process, so it stands over the others
  p.level = NSModalPanelWindowLevel;
  [NSApp activateIgnoringOtherApps:YES];
  [p beginWithCompletionHandler:^(NSModalResponse r) {
    ui_files_picked(r == NSModalResponseOK ? p.URL.fileSystemRepresentation : NULL, NULL);
  }];
}
static void ui_files_show(const UiAsk *a) { dispatch_async(dispatch_get_main_queue(), ^{ ui_files_dialog(a); }); }

// What the runtime takes for the command line of an app that `limen build
// --target macos-app` made (w_init); any other program has its own. The Finder
// starts an app in /, so one with files has a directory in the user's
// Application Support, of its identifier's name.
static char **ui_args(int *argc, char **argv) {
  @autoreleasepool {
    NSArray *grants = ui_app_grants();
    if (!grants) return argv;
    NSString *home = @"/";
    for (NSString *g in grants)
      if ([g isKindOfClass:NSString.class] && ([g hasPrefix:@"fs="] || [g hasPrefix:@"folder="]))
        home = [[NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:NSBundle.mainBundle.bundleIdentifier ?: @"org.limen-lang.app"] copy];
    return ui_app_args(grants, home, argc, argv);
  }
}
static void ui_help(const char *name, void (*allow)(const char *dir)) { ui_files_help(name, allow); }
static const WUiHooks ui_hooks = { ui_help, ui_files_start, ui_connect, ui_run, ui_done, ui_args };
__attribute__((constructor)) static void ui_register(void) { w_ui_hooks = &ui_hooks; }
