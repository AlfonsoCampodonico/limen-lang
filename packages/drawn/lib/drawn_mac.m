// The Mac's half of drawn.lmn: a window with a Metal layer, what the user does
// in it, and Core Text's letters. Everything else is in Limen.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include "drawn.h"

// ---- letters ----

static CTFontRef font_of(double size, int64_t weight) {
  static NSMutableDictionary *all;
  if (!all) all = [NSMutableDictionary dictionary];
  NSString *k = [NSString stringWithFormat:@"%g/%lld", size, (long long)weight];
  NSFont *f = all[k];
  if (!f) {
    CGFloat w = weight >= 700 ? NSFontWeightBold : weight >= 600 ? NSFontWeightSemibold : weight >= 500 ? NSFontWeightMedium : NSFontWeightRegular;
    all[k] = f = [NSFont systemFontOfSize:size weight:w];
  }
  return (__bridge CTFontRef)f;
}

// A number for a font Core Text chose, the same for the same one.
static uint64_t font_id(CTFontRef f, double size, double scale) {
  static NSMutableArray *names;
  if (!names) names = [NSMutableArray array];
  NSUInteger i = [names indexOfObject:(__bridge id)f];
  if (i == NSNotFound) { i = names.count; [names addObject:(__bridge id)f]; }
  return (uint64_t)i << 32 | (uint64_t)(size * scale * 64);
}

// A letter as Core Text placed it.
typedef struct { uint64_t font; CTFontRef f; CGGlyph g; CGPoint at; double wide; uint32_t byte; } Set;

// `weight` is below 0 for text from right to left. The letters come in the
// order they are read.
int64_t drawn_shape(const char *text, int64_t len, double size, int64_t weight, double scale, uint8_t *out, int64_t cap, double *width, double *up, double *down) {
  @autoreleasepool {
    pthread_mutex_lock(&sheet_mu);
    static Set *all; static size_t all_cap;
    BOOL right = weight < 0;
    CTFontRef base = font_of(size, right ? -weight : weight);
    *up = CTFontGetAscent(base); *down = CTFontGetDescent(base); *width = 0;
    NSString *str = [[NSString alloc] initWithBytes:text length:(NSUInteger)len encoding:NSUTF8StringEncoding] ?: @"";
    // where each UTF-16 unit is in the UTF-8 text
    NSUInteger units = str.length;
    uint32_t *at = malloc((units + 1) * sizeof *at);
    if (!at) abort();
    uint32_t b = 0;
    BOOL turns = right;
    for (NSUInteger i = 0; i < units; i++) {
      unichar c = [str characterAtIndex:i];
      at[i] = b;
      b += c < 0x80 ? 1 : c < 0x800 ? 2 : CFStringIsSurrogateHighCharacter(c) ? 4 : CFStringIsSurrogateLowCharacter(c) ? 0 : 3;
      if (c >= 0x590) turns = YES;
    }
    NSMutableDictionary *how = [NSMutableDictionary dictionaryWithObject:(__bridge id)base forKey:(id)kCTFontAttributeName];
    if (turns) {
      // bidi.lmn has said which way it goes: Core Text is not to find its own
      CTWritingDirection way = right ? kCTWritingDirectionRightToLeft : kCTWritingDirectionLeftToRight;
      CTParagraphStyleSetting set = { kCTParagraphStyleSpecifierBaseWritingDirection, sizeof way, &way };
      how[(id)kCTParagraphStyleAttributeName] = CFBridgingRelease(CTParagraphStyleCreate(&set, 1));
      how[(id)kCTWritingDirectionAttributeName] = @[@((int)way | kCTWritingDirectionOverride)];
    }
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:str attributes:how];
    CTLineRef line = CTLineCreateWithAttributedString((CFAttributedStringRef)as);
    *width = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    size_t n = 0;
    for (id r in (__bridge NSArray *)CTLineGetGlyphRuns(line)) {
      CTRunRef run = (__bridge CTRunRef)r;
      CTFontRef f = (CTFontRef)CFDictionaryGetValue(CTRunGetAttributes(run), kCTFontAttributeName);
      uint64_t id_ = font_id(f, size, scale);
      CFIndex count = CTRunGetGlyphCount(run);
      if (n + (size_t)count > all_cap) { all_cap = (n + (size_t)count) * 2; all = realloc(all, all_cap * sizeof *all); if (!all) abort(); }
      for (CFIndex i = 0; i < count; i++) {
        CGSize wide; CFIndex u;
        Set *l = &all[n++];
        l->font = id_; l->f = f;
        CTRunGetGlyphs(run, CFRangeMake(i, 1), &l->g);
        CTRunGetPositions(run, CFRangeMake(i, 1), &l->at);
        CTRunGetAdvances(run, CFRangeMake(i, 1), &wide);
        CTRunGetStringIndices(run, CFRangeMake(i, 1), &u);
        // a mark takes no room: what Core Text says is the way back from it
        if (right && CTFontGetAdvancesForGlyphs(f, kCTFontOrientationHorizontal, &l->g, NULL, 1) <= 0) wide.width = 0;
        l->wide = wide.width; l->byte = u < (CFIndex)units ? at[u] : b;
      }
    }
    // from right to left, the spaces at its end may be left of where Core Text
    // starts the line: its first letter is to end at its right end
    if (right) for (size_t k = n; k-- > 0;) if (all[k].wide > 0) {
      double off = *width - all[k].at.x - all[k].wide;
      for (size_t j = 0; j < n; j++) all[j].at.x += off;
      break;
    }
    double pen = 0;
    for (size_t k = 0; k < n; k++) {
      Set *l = &all[right ? n - 1 - k : k];
      uint32_t sub = sub_of(l->at.x, scale);
      Slot *s = slot_of(l->font, l->g, sub);
      if (!s->used) {
        CGRect box = CTFontGetBoundingRectsForGlyphs(l->f, kCTFontOrientationHorizontal, &l->g, NULL, 1);
        int x0 = (int)floor(box.origin.x * scale) - 1, y0 = (int)floor(box.origin.y * scale) - 1;
        int w = (int)ceil((box.origin.x + box.size.width) * scale) + 2 - x0, h = (int)ceil((box.origin.y + box.size.height) * scale) + 1 - y0, x, y;
        if (box.size.width > 0 && sheet_take(w, h, &x, &y)) {
          CGContextRef c = CGBitmapContextCreate(sheet + (size_t)y * SHEET + x, (size_t)w, (size_t)h, 8, SHEET, NULL, (CGBitmapInfo)kCGImageAlphaOnly);
          CGContextTranslateCTM(c, sub / 4.0 - x0, -y0);
          CGContextScaleCTM(c, scale, scale);
          CGPoint zero = CGPointZero;
          CTFontDrawGlyphs(l->f, &l->g, &zero, 1, c);
          CGContextRelease(c);
          s->x = (uint16_t)x; s->y = (uint16_t)y; s->w = (uint16_t)w; s->h = (uint16_t)h;
          s->left = (float)x0; s->top = (float)-(y0 + h);
        }
        s->used = 1; slots_n++;
      }
      // from right to left, a letter goes on to where the next one that takes
      // room starts, and its marks are there
      double end = *width;
      if (!right) pen = l->at.x;
      else for (size_t j = k + 1; j < n; j++) {
        Set *next = &all[n - 1 - j];
        if (next->wide > 0) { end = fmax(pen, *width - next->at.x - next->wide); break; }
      }
      if ((int64_t)k < cap) {
        Glyph o; glyph_put(&o, s, pen, right ? *width - end : pen, l->at.x, l->byte, scale);
        o.top -= (float)l->at.y;
        memcpy(out + k * 32, &o, 32);
      }
      if (right) pen = end;
    }
    free(at);
    CFRelease(line);
    pthread_mutex_unlock(&sheet_mu);
    return (int64_t)n;
  }
}

// ---- drawing ----

// lib/drawn.metal, compiled when build.sh could, else as it is: shader_data,
// shader_data_len and SHADER_COMPILED
#include "shader.h"

typedef void (*Event)(int64_t, double, double, double, const char *);
static Event tell_;
// what is said is copied before this is back
static void tell(int what, double x, double y, double z) { tell_(what, x, y, z, ""); }
static void say(int what, double x, NSString *s) { tell_(what, x, 0, 0, s.UTF8String ?: ""); }
static NSString *name_;
static double want_w, want_h;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cv = PTHREAD_COND_INITIALIZER;
static int wanted, opened, over, drawable;
static double scale_ = 2;

static CAMetalLayer *layer;
static id<MTLDevice> gpu;
static id<MTLCommandQueue> queue;
static id<MTLRenderPipelineState> pipe_;
static id<MTLTexture> page;
static id<MTLBuffer> bufs[3];
static dispatch_semaphore_t free_bufs;
static int buf_at;
static CADisplayLink *link_;
static pthread_mutex_t link_mu = PTHREAD_MUTEX_INITIALIZER;
static int asked, running, quiet;   // a tick is asked for; the link is not paused; ticks since one was

enum { E_TICK = 0, E_POINTER, E_DOWN, E_UP, E_WHEEL, E_SIZE, E_LEFT, E_NEXT, E_BEFORE, E_CLOSE, E_TYPED, E_COMPOSED, E_GO, E_ERASE, E_ALL, E_COPY, E_CUT, E_UNDO, E_REDO, E_ENTER, E_BLINK, E_ESCAPE, E_PART, E_READING, E_CLICK, E_SHOW, E_SAY, E_BREAK, E_ARROW };

// The field that has the keyboard, as the program last told: for AppKit's
// thread only, as is all that follows.
static BOOL typing;
static NSString *field_text = @"";
static NSRange field_part;
static NSUInteger field_at;   // its caret
static NSRect field_caret;
// what an input method is composing, and what is selected in it
static NSString *composed;
static NSRange composed_part;
static NSTimer *blinks;
static BOOL bar_;

// While a password is typed, no other program is told of the keys. It holds
// for the whole Mac, so only while this program is in front.
static BOOL secret, hushed;
// Nor is an input method used: it would show the password, and may keep it.
static BOOL romans;
static void hush(void) {
  BOOL now = typing && secret && NSApp.active;
  if (now == hushed) return;
  hushed = now;
  if (now) EnableSecureEventInput(); else DisableSecureEventInput();
}

// Bytes of UTF-8 as UTF-16 units, and back.
static NSUInteger units_of(NSString *s, int64_t bytes) {
  NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
  if (bytes < 0) bytes = 0;
  if ((NSUInteger)bytes > d.length) bytes = (int64_t)d.length;
  return [[NSString alloc] initWithBytes:d.bytes length:(NSUInteger)bytes encoding:NSUTF8StringEncoding].length;
}
static double bytes_of(NSString *s, NSUInteger units) {
  return (double)[[s substringToIndex:MIN(units, s.length)] lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
}

// What a screen reader stops at, kept from one outline to the next by its id.
@class DrawnView;
@interface DrawnPart : NSAccessibilityElement
@property uint32_t name_, what;
@property BOOL focused;
@property NSRect place;
@property(copy) NSString *title, *text;
@property(copy) NSArray<NSNumber *> *lines;   // where each starts, in a field of several
@property(weak) DrawnView *view;
@end
enum { P_LABEL, P_BUTTON, P_OFF, P_ON, P_ENTRY, P_PASSWORD, P_PICTURE, P_AREA };
static BOOL typed_in(int what) { return what == P_ENTRY || what == P_PASSWORD || what == P_AREA; }
static NSArray<DrawnPart *> *parts;
static BOOL asked_parts;

@interface DrawnView : NSView <NSTextInputClient, NSMenuItemValidation>
@end
@implementation DrawnPart
- (BOOL)isAccessibilityElement { return YES; }
- (BOOL)isAccessibilityEnabled { return YES; }
- (id)accessibilityParent { return self.view; }
- (NSRect)accessibilityFrame { return [self.view.window convertRectToScreen:[self.view convertRect:self.place toView:nil]]; }
- (NSAccessibilityRole)accessibilityRole {
  switch (self.what) {
    case P_BUTTON: return NSAccessibilityButtonRole;
    case P_OFF: case P_ON: return NSAccessibilityCheckBoxRole;
    case P_ENTRY: case P_PASSWORD: return NSAccessibilityTextFieldRole;
    case P_AREA: return NSAccessibilityTextAreaRole;
    case P_PICTURE: return NSAccessibilityImageRole;
    default: return NSAccessibilityStaticTextRole;
  }
}
- (NSAccessibilitySubrole)accessibilitySubrole { return self.what == P_PASSWORD ? NSAccessibilitySecureTextFieldSubrole : self.what == P_OFF || self.what == P_ON ? NSAccessibilitySwitchSubrole : nil; }
- (NSString *)accessibilityLabel { return self.what == P_LABEL ? nil : self.title; }
- (id)accessibilityValue {
  switch (self.what) {
    case P_LABEL: return self.title;
    case P_OFF: return @0;
    case P_ON: return @1;
    case P_ENTRY: case P_PASSWORD: case P_AREA: return self.text;
    default: return nil;
  }
}
- (void)setAccessibilityValue:(id)v { if (typed_in(self.what) && [v isKindOfClass:NSString.class]) say(E_SAY, self.name_, v); }
- (BOOL)isAccessibilityFocused { return self.focused; }
- (void)setAccessibilityFocused:(BOOL)on { if (on && typed_in(self.what)) tell(E_CLICK, self.name_, 0, 0); }
- (BOOL)accessibilityPerformPress {
  if (self.what == P_LABEL || self.what == P_PICTURE) return NO;
  tell(E_CLICK, self.name_, 0, 0);
  return YES;
}
- (BOOL)mine { return self.focused && typing; }
- (NSInteger)accessibilityNumberOfCharacters { return (NSInteger)self.text.length; }
- (NSRange)accessibilitySelectedTextRange { return self.mine ? field_part : NSMakeRange(0, 0); }
- (void)setAccessibilitySelectedTextRange:(NSRange)r { if (self.mine) tell(E_PART, bytes_of(field_text, r.location), bytes_of(field_text, NSMaxRange(r)), 0); }
- (NSString *)accessibilitySelectedText { return self.mine && NSMaxRange(field_part) <= field_text.length ? [field_text substringWithRange:field_part] : @""; }
- (NSRange)accessibilityVisibleCharacterRange { return NSMakeRange(0, self.text.length); }
- (NSString *)accessibilityStringForRange:(NSRange)r { return r.location <= self.text.length && r.length <= self.text.length - r.location ? [self.text substringWithRange:r] : nil; }
- (NSInteger)accessibilityLineForIndex:(NSInteger)at {
  NSInteger n = 0;
  for (NSNumber *k in self.lines) if (k.integerValue <= at) n++;
  return MAX(n - 1, 0);
}
- (NSRange)accessibilityRangeForLine:(NSInteger)n {
  NSUInteger all = self.text.length, i = (NSUInteger)n;
  if (n < 0 || (n > 0 && i >= self.lines.count)) return NSMakeRange(NSNotFound, 0);
  NSUInteger from = i < self.lines.count ? MIN(self.lines[i].unsignedIntegerValue, all) : 0, to = i + 1 < self.lines.count ? MIN(self.lines[i + 1].unsignedIntegerValue, all) : all;
  return NSMakeRange(from, to > from ? to - from : 0);
}
- (NSInteger)accessibilityInsertionPointLineNumber { return self.mine ? [self accessibilityLineForIndex:(NSInteger)field_at] : 0; }
- (BOOL)isAccessibilitySelectorAllowed:(SEL)s {
  BOOL entry = typed_in(self.what);
  if (s == @selector(accessibilityPerformPress)) return self.what != P_LABEL && self.what != P_PICTURE;
  if (s == @selector(setAccessibilityValue:) || s == @selector(setAccessibilityFocused:)) return entry;
  if (s == @selector(accessibilitySelectedTextRange) || s == @selector(setAccessibilitySelectedTextRange:) || s == @selector(accessibilitySelectedText) || s == @selector(accessibilityNumberOfCharacters) || s == @selector(accessibilityVisibleCharacterRange) || s == @selector(accessibilityStringForRange:)) return entry;
  if (s == @selector(accessibilityLineForIndex:) || s == @selector(accessibilityRangeForLine:) || s == @selector(accessibilityInsertionPointLineNumber)) return entry;
  return [super isAccessibilitySelectorAllowed:s];
}
// the reader moved to what is out of sight in a list
- (NSArray<NSAccessibilityCustomAction *> *)accessibilityCustomActions {
  return @[[[NSAccessibilityCustomAction alloc] initWithName:@"Scroll to here" target:self selector:@selector(show)]];
}
- (BOOL)show { tell(E_SHOW, self.name_, 0, 0); return YES; }
@end

@implementation DrawnView
- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityGroupRole; }
- (NSArray *)accessibilityChildren {
  // nothing is made for a screen reader until one asks
  if (!asked_parts) { asked_parts = YES; tell(E_READING, 0, 0, 0); }
  return parts ?: @[];
}
- (id)accessibilityHitTest:(NSPoint)p {
  for (DrawnPart *k in self.accessibilityChildren.reverseObjectEnumerator) if (NSPointInRect(p, k.accessibilityFrame)) return k;
  return self;
}
- (id)accessibilityFocusedUIElement {
  // (many programs ask this of any window, so it alone starts nothing)
  for (DrawnPart *k in parts) if (k.focused) return k;
  return self;
}
- (CALayer *)makeBackingLayer { return layer; }
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { (void)e; return YES; }
- (void)sized {
  scale_ = self.window.backingScaleFactor ?: 2;
  NSSize s = self.bounds.size;
  layer.contentsScale = scale_;
  layer.drawableSize = CGSizeMake(s.width * scale_, s.height * scale_);
  if (tell_) tell(E_SIZE, s.width, s.height, scale_);
}
- (void)setFrameSize:(NSSize)s { [super setFrameSize:s]; [self sized]; }
- (void)viewDidChangeBackingProperties { [super viewDidChangeBackingProperties]; [self sized]; }
- (void)updateTrackingAreas {
  [super updateTrackingAreas];
  for (NSTrackingArea *t in self.trackingAreas) [self removeTrackingArea:t];
  [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingCursorUpdate | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect owner:self userInfo:nil]];
}
- (void)say:(int)what with:(NSEvent *)e {
  NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
  tell(what, p.x, p.y, what == E_WHEEL ? -e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 1 : 16) : 0);
}
- (void)mouseMoved:(NSEvent *)e { [self say:E_POINTER with:e]; }
- (void)mouseDragged:(NSEvent *)e { [self say:E_POINTER with:e]; }
- (void)mouseExited:(NSEvent *)e { (void)e; tell(E_LEFT, 0, 0, 0); }
- (void)cursorUpdate:(NSEvent *)e { (void)e; [bar_ ? NSCursor.IBeamCursor : NSCursor.arrowCursor set]; }
- (void)mouseDown:(NSEvent *)e {
  if (composed) { composed = nil; [self.inputContext discardMarkedText]; }
  NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
  tell(E_DOWN, p.x, p.y, e.modifierFlags & NSEventModifierFlagShift ? 16 : MIN(e.clickCount, 3));
}
- (void)mouseUp:(NSEvent *)e { [self say:E_UP with:e]; }
- (void)scrollWheel:(NSEvent *)e { [self say:E_WHEEL with:e]; }
- (void)keyDown:(NSEvent *)e {
  if (typing) { [self interpretKeyEvents:@[e]]; return; }
  NSString *c = e.characters;
  if (e.keyCode == 48) tell(e.modifierFlags & NSEventModifierFlagShift ? E_BEFORE : E_NEXT, 0, 0, 0);
  else if (e.keyCode == 36 || e.keyCode == 76) tell(E_ENTER, 0, 0, 0);
  else if (e.keyCode == 53) tell(E_ESCAPE, 0, 0, 0);
  else if (c.length && !(e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) && [c characterAtIndex:0] >= 32 && [c characterAtIndex:0] < 0xf700) say(E_TYPED, 0, c);
  else [super keyDown:e];
}
- (void)doCommandBySelector:(SEL)what {
  // which key it is, how far it goes (letter, word, line's end, a line up or
  // down, a page, the text's end), and which way
  static NSDictionary<NSString *, NSArray<NSNumber *> *> *all;
  if (!all) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    NSArray *moves = @[
      @[@"moveBackward", @0, @1], @[@"moveForward", @0, @0],
      @[@"moveWordBackward", @1, @1], @[@"moveWordForward", @1, @0],
      @[@"moveToBeginningOfLine", @2, @1], @[@"moveToBeginningOfParagraph", @2, @1], @[@"moveToBeginningOfDocument", @5, @1], @[@"moveUp", @3, @1], @[@"pageUp", @4, @1], @[@"scrollPageUp", @4, @1],
      @[@"moveToEndOfLine", @2, @0], @[@"moveToEndOfParagraph", @2, @0], @[@"moveToEndOfDocument", @5, @0], @[@"moveDown", @3, @0], @[@"pageDown", @4, @0], @[@"scrollPageDown", @4, @0],
    ];
    for (NSArray *m in moves) {
      d[[m[0] stringByAppendingString:@":"]] = @[@(E_GO), m[1], m[2], @0];
      d[[m[0] stringByAppendingString:@"AndModifySelection:"]] = @[@(E_GO), m[1], m[2], @1];
    }
    // the keys that point
    for (NSArray *m in @[@[@"moveLeft", @0, @1], @[@"moveRight", @0, @0], @[@"moveWordLeft", @1, @1], @[@"moveWordRight", @1, @0], @[@"moveToLeftEndOfLine", @2, @1], @[@"moveToRightEndOfLine", @2, @0]]) {
      d[[m[0] stringByAppendingString:@":"]] = @[@(E_ARROW), m[1], m[2], @0];
      d[[m[0] stringByAppendingString:@"AndModifySelection:"]] = @[@(E_ARROW), m[1], m[2], @1];
    }
    d[@"deleteBackward:"] = d[@"deleteBackwardByDecomposingPreviousCharacter:"] = @[@(E_ERASE), @0, @1, @0];
    d[@"deleteForward:"] = @[@(E_ERASE), @0, @0, @0];
    d[@"deleteWordBackward:"] = @[@(E_ERASE), @1, @1, @0];
    d[@"deleteWordForward:"] = @[@(E_ERASE), @1, @0, @0];
    d[@"deleteToBeginningOfLine:"] = d[@"deleteToBeginningOfParagraph:"] = @[@(E_ERASE), @2, @1, @0];
    d[@"deleteToEndOfLine:"] = d[@"deleteToEndOfParagraph:"] = @[@(E_ERASE), @2, @0, @0];
    d[@"insertNewline:"] = @[@(E_ENTER), @0, @0, @0];
    d[@"insertLineBreak:"] = d[@"insertNewlineIgnoringFieldEditor:"] = @[@(E_BREAK), @0, @0, @0];
    d[@"insertTab:"] = @[@(E_NEXT), @0, @0, @0];
    d[@"insertBacktab:"] = @[@(E_BEFORE), @0, @0, @0];
    d[@"cancelOperation:"] = @[@(E_ESCAPE), @0, @0, @0];
    all = d;
  }
  if (what == @selector(insertNewline:) && NSApp.currentEvent.modifierFlags & NSEventModifierFlagShift) what = @selector(insertLineBreak:);
  NSArray<NSNumber *> *a = all[NSStringFromSelector(what)];
  if (a) tell(a[0].intValue, a[1].doubleValue, a[2].doubleValue, a[3].doubleValue);
}

// the Edit menu
- (void)cut:(id)from { (void)from; tell(E_CUT, 0, 0, 0); }
- (void)copy:(id)from { (void)from; tell(E_COPY, 0, 0, 0); }
- (void)paste:(id)from { (void)from; NSString *s = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString]; if (s) say(E_TYPED, 0, s); }
- (void)selectAll:(id)from { (void)from; tell(E_ALL, 0, 0, 0); }
- (void)undo:(id)from { (void)from; tell(E_UNDO, 0, 0, 0); }
- (void)redo:(id)from { (void)from; tell(E_REDO, 0, 0, 0); }
- (BOOL)validateMenuItem:(NSMenuItem *)i { (void)i; return typing; }

// what input methods, dictation and the emoji picker talk to
- (NSTextInputContext *)inputContext { return typing ? [super inputContext] : nil; }
static NSString *plain(id s) { return [s isKindOfClass:NSAttributedString.class] ? [s string] : s; }
- (void)take:(NSRange)r {
  // a part of the text to replace, as the menu of accents has it
  if (!composed && r.location != NSNotFound) tell(E_PART, bytes_of(field_text, r.location), bytes_of(field_text, NSMaxRange(r)), 0);
}
- (void)insertText:(id)s replacementRange:(NSRange)r {
  [self take:r];
  composed = nil;
  say(E_TYPED, 0, plain(s));
}
- (void)setMarkedText:(id)s selectedRange:(NSRange)part replacementRange:(NSRange)r {
  [self take:r];
  NSString *t = plain(s);
  composed = t.length ? [t copy] : nil;
  composed_part = part;
  say(E_COMPOSED, bytes_of(t, NSMaxRange(part)), t);
}
- (void)unmarkText { NSString *s = composed; composed = nil; if (s) say(E_TYPED, 0, s); }
- (BOOL)hasMarkedText { return composed != nil; }
- (NSRange)markedRange {
  // the caret is in what is composed
  if (!composed) return NSMakeRange(NSNotFound, 0);
  NSUInteger in = NSMaxRange(composed_part), at = field_part.location;
  return NSMakeRange(at > in ? at - in : 0, composed.length);
}
- (NSRange)selectedRange { return field_part; }
- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText { return @[]; }
- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)r actualRange:(NSRangePointer)got {
  if (r.location > field_text.length) return nil;
  r.length = MIN(r.length, field_text.length - r.location);
  if (got) *got = r;
  return [[NSAttributedString alloc] initWithString:[field_text substringWithRange:r]];
}
- (NSUInteger)characterIndexForPoint:(NSPoint)p { (void)p; return NSNotFound; }
- (NSRect)firstRectForCharacterRange:(NSRange)r actualRange:(NSRangePointer)got {
  if (got) *got = r;
  return [self.window convertRectToScreen:[self convertRect:field_caret toView:nil]];
}
- (void)blink:(NSTimer *)t { (void)t; tell(E_BLINK, 0, 0, 0); }
- (void)tick:(CADisplayLink *)l {
  pthread_mutex_lock(&link_mu);
  int go = asked;
  asked = 0;
  quiet = go ? 0 : quiet + 1;
  int rest = quiet >= 3;
  if (rest) running = quiet = 0;
  pthread_mutex_unlock(&link_mu);
  if (rest) l.paused = YES;
  if (go) tell(E_TICK, l.targetTimestamp, 0, 0);
}
@end

@interface DrawnApp : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property NSWindow *win;
@property DrawnView *view;
@end
@implementation DrawnApp
- (void)applicationDidFinishLaunching:(NSNotification *)n {
  (void)n;
  self.win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, want_w, want_h) styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable backing:NSBackingStoreBuffered defer:NO];
  self.win.title = name_;
  self.win.delegate = self;
  self.win.releasedWhenClosed = NO;
  // Here, on AppKit's thread: a layer set up on a Limen task's is never put on the screen.
  layer = [CAMetalLayer layer];
  layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
  layer.framebufferOnly = YES;
  layer.opaque = YES;
  CGColorSpaceRef s = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  layer.colorspace = s;
  CGColorSpaceRelease(s);
  DrawnView *v = [[DrawnView alloc] initWithFrame:NSMakeRect(0, 0, want_w, want_h)];
  v.wantsLayer = YES;
  self.view = v;
  self.win.contentView = v;
  [v sized];
  link_ = [v displayLinkWithTarget:v selector:@selector(tick:)];
  link_.paused = YES;
  [link_ addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
  // there is nothing to show before the GPU can draw
  pthread_mutex_lock(&mu);
  while (!drawable) pthread_cond_wait(&cv, &mu);
  int ok = drawable == 1;
  if (!ok) { opened = 1; pthread_cond_broadcast(&cv); }
  pthread_mutex_unlock(&mu);
  if (!ok) return;
  layer.device = gpu;
  [self.win center];
  [self.win makeKeyAndOrderFront:nil];
  [self.win makeFirstResponder:v];
  [NSApp activateIgnoringOtherApps:YES];
  pthread_mutex_lock(&mu); opened = 1; pthread_cond_broadcast(&cv); pthread_mutex_unlock(&mu);
}
- (void)applicationDidBecomeActive:(NSNotification *)n { (void)n; hush(); }
- (void)applicationDidResignActive:(NSNotification *)n { (void)n; hush(); }
- (void)windowWillClose:(NSNotification *)n { (void)n; typing = NO; hush(); tell(E_CLOSE, 0, 0, 0); }
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)a { (void)a; tell(E_CLOSE, 0, 0, 0); return NSTerminateCancel; }
@end

static DrawnApp *app;

// Limen's tasks run on other threads once these are in place: the first one is
// AppKit's (limen_rt.h, WUiHooks).
static void h_help(const char *n) { (void)n; exit(1); }
static void h_files(const char *(*p)(const char *, const char *)) { (void)p; }
// only with --grant ui=window, and then h_loop runs
static int granted;
static void h_connect(int sandboxed) { (void)sandboxed; granted = 1; }
static void h_loop(void) {
  pthread_mutex_lock(&mu);
  while (!wanted && !over) pthread_cond_wait(&cv, &mu);
  int go = wanted;
  pthread_mutex_unlock(&mu);
  if (!go) return;
  @autoreleasepool {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    app = [[DrawnApp alloc] init];
    NSApp.delegate = app;
    NSMenu *bar = [[NSMenu alloc] init], *m = [[NSMenu alloc] init];
    NSMenuItem *it = [bar addItemWithTitle:@"" action:nil keyEquivalent:@""];
    [m addItemWithTitle:@"Quit" action:@selector(terminate:) keyEquivalent:@"q"];
    it.submenu = m;
    NSMenu *edit = [[NSMenu alloc] initWithTitle:@"Edit"];
    [edit addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    [edit addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"Z"];
    [edit addItem:NSMenuItem.separatorItem];
    [edit addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    [bar addItemWithTitle:@"" action:nil keyEquivalent:@""].submenu = edit;
    NSApp.mainMenu = bar;
    [NSApp run];
  }
}
static void h_done(void) {
  pthread_mutex_lock(&mu); over = 1; int w = wanted; pthread_cond_broadcast(&cv); pthread_mutex_unlock(&mu);
  if (w) dispatch_async(dispatch_get_main_queue(), ^{
    [NSApp stop:nil];
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:YES];
  });
}
typedef struct { void (*help)(const char *); void (*files)(const char *(*)(const char *, const char *)); void (*connect)(int); void (*loop)(void); void (*done)(void); } Hooks;
static const Hooks hooks = { h_help, h_files, h_connect, h_loop, h_done };
__attribute__((constructor)) static void drawn_hook(void) {
  const Hooks **at = (const Hooks **)dlsym(RTLD_DEFAULT, "w_ui_hooks");
  if (at) *at = &hooks;
}

static int gpu_start(void) {
  if (gpu) return 1;
  gpu = MTLCreateSystemDefaultDevice();
  if (!gpu) return 0;
  NSError *e = nil;
#if SHADER_COMPILED
  dispatch_data_t data = dispatch_data_create(shader_data, shader_data_len, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
  id<MTLLibrary> lib = [gpu newLibraryWithData:data error:&e];
#else
  NSString *source = [[NSString alloc] initWithBytes:shader_data length:shader_data_len encoding:NSUTF8StringEncoding];
  id<MTLLibrary> lib = [gpu newLibraryWithSource:source options:nil error:&e];
#endif
  if (!lib) { fprintf(stderr, "drawn: %s\n", e.localizedDescription.UTF8String); gpu = nil; return 0; }
  MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
  d.vertexFunction = [lib newFunctionWithName:@"v"];
  d.fragmentFunction = [lib newFunctionWithName:@"f"];
  MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[0];
  c.pixelFormat = MTLPixelFormatBGRA8Unorm;
  c.blendingEnabled = YES;
  c.sourceRGBBlendFactor = c.sourceAlphaBlendFactor = MTLBlendFactorOne;
  c.destinationRGBBlendFactor = c.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
  pipe_ = [gpu newRenderPipelineStateWithDescriptor:d error:&e];
  if (!pipe_) { fprintf(stderr, "drawn: %s\n", e.localizedDescription.UTF8String); gpu = nil; return 0; }
  MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:SHEET height:SHEET mipmapped:NO];
  page = [gpu newTextureWithDescriptor:t];
  queue = [gpu newCommandQueue];
  free_bufs = dispatch_semaphore_create(3);
  return 1;
}

// 0 when the window is open, 1 without the hooks (no --grant ui=window), 2 without a GPU.
int32_t drawn_open(const char *title, double w, double h, Event event) {
  if (!granted) return 1;
  @autoreleasepool { name_ = @(title); }
  want_w = w; want_h = h; tell_ = event;
  pthread_mutex_lock(&mu);
  wanted = 1;
  pthread_cond_broadcast(&cv);
  pthread_mutex_unlock(&mu);
  // while AppKit starts on its thread: each takes a while
  int ok;
  @autoreleasepool { ok = gpu_start(); }
  pthread_mutex_lock(&mu);
  drawable = ok ? 1 : 2;
  pthread_cond_broadcast(&cv);
  while (!opened) pthread_cond_wait(&cv, &mu);
  pthread_mutex_unlock(&mu);
  return ok ? 0 : 2;
}

double drawn_scale(void) { return scale_; }

int64_t drawn_image(const uint8_t *data, int64_t len, int64_t *w, int64_t *h) {
  @autoreleasepool {
    *w = *h = 0;
    NSData *d = [NSData dataWithBytes:data length:(NSUInteger)len];
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)d, NULL);
    if (!src) return 0;
    // the way up its camera was held
    NSDictionary *how = @{ (id)kCGImageSourceCreateThumbnailFromImageAlways : @YES, (id)kCGImageSourceCreateThumbnailWithTransform : @YES, (id)kCGImageSourceThumbnailMaxPixelSize : @8192 };
    CGImageRef im = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)how);
    CFRelease(src);
    if (!im) return 0;
    size_t iw = CGImageGetWidth(im), ih = CGImageGetHeight(im);
    uint8_t *px = calloc(iw * ih, 4);
    CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = px ? CGBitmapContextCreate(px, iw, ih, 8, iw * 4, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast | (CGBitmapInfo)kCGBitmapByteOrder32Big) : NULL;
    if (c) { CGContextDrawImage(c, CGRectMake(0, 0, iw, ih), im); CGContextRelease(c); }
    CGColorSpaceRelease(rgb);
    CGImageRelease(im);
    if (!c) { free(px); return 0; }
    *w = (int64_t)iw; *h = (int64_t)ih;
    return pic_add(px, *w, *h);
  }
}

void drawn_image_gone(int64_t id) {
  pthread_mutex_lock(&pics_mu);
  if (id > 0 && id <= pics_n) {
    Pic *p = &pics[id - 1];
    free(p->px);
    if (p->gpu) CFRelease(p->gpu);
    *p = (Pic){ 0 };
  }
  pthread_mutex_unlock(&pics_mu);
}

// The GPU's copy of a picture, made when it is first drawn, with smaller ones
// for when it is drawn small.
static id<MTLTexture> picture(uint32_t name) {
  id<MTLTexture> t = nil;
  pthread_mutex_lock(&pics_mu);
  if (name && name <= pics_n && pics[name - 1].px) {
    Pic *p = &pics[name - 1];
    if (p->fresh && p->gpu) { CFRelease(p->gpu); p->gpu = NULL; }   // (a frame may still be drawn from it: a new one)
    p->fresh = 0;
    t = (__bridge id<MTLTexture>)p->gpu;
    if (!t) {
      MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:(NSUInteger)p->w height:(NSUInteger)p->h mipmapped:!p->moves];
      t = [gpu newTextureWithDescriptor:d];
      if (t) {
        [t replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)p->w, (NSUInteger)p->h) mipmapLevel:0 withBytes:p->px bytesPerRow:(NSUInteger)p->w * 4];
        if (t.mipmapLevelCount > 1) {
          id<MTLCommandBuffer> cb = [queue commandBuffer];
          id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
          [b generateMipmapsForTexture:t];
          [b endEncoding];
          [cb commit];
        }
        p->gpu = CFBridgingRetain(t);
      }
    }
  }
  pthread_mutex_unlock(&pics_mu);
  return t;
}

// Draws a frame, and asks for a tick at the next one when there is more.
static void draw(id<MTLTexture> to, id<CAMetalDrawable> show, const uint8_t *shapes, int64_t n, int64_t ground, double w, double h, double scale) {
  dispatch_semaphore_wait(free_bufs, DISPATCH_TIME_FOREVER);
  int k = buf_at; buf_at = (buf_at + 1) % 3;
  NSUInteger bytes = (NSUInteger)(n ? n : 1) * 64;
  if (bufs[k].length < bytes) bufs[k] = [gpu newBufferWithLength:bytes * 2 options:MTLResourceStorageModeShared];
  memcpy(bufs[k].contents, shapes, (size_t)n * 64);
  pthread_mutex_lock(&sheet_mu);
  if (sheet_lo < sheet_hi) {
    [page replaceRegion:MTLRegionMake2D(0, (NSUInteger)sheet_lo, SHEET, (NSUInteger)(sheet_hi - sheet_lo)) mipmapLevel:0 withBytes:sheet + (size_t)sheet_lo * SHEET bytesPerRow:SHEET];
    sheet_lo = SHEET; sheet_hi = 0;
  }
  pthread_mutex_unlock(&sheet_mu);
  id<MTLCommandBuffer> cb = [queue commandBuffer];
  MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
  p.colorAttachments[0].texture = to;
  p.colorAttachments[0].loadAction = MTLLoadActionClear;
  p.colorAttachments[0].storeAction = MTLStoreActionStore;
  p.colorAttachments[0].clearColor = MTLClearColorMake((double)(ground >> 16 & 255) / 255, (double)(ground >> 8 & 255) / 255, (double)(ground & 255) / 255, 1);
  id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:p];
  float win[4] = { (float)w, (float)h, (float)scale, 0 };
  [e setRenderPipelineState:pipe_];
  [e setVertexBuffer:bufs[k] offset:0 atIndex:0];
  [e setVertexBytes:win length:sizeof win atIndex:1];
  [e setFragmentTexture:page atIndex:0];
  [e setFragmentTexture:page atIndex:1];
  // all at once, but for the pictures: each has a texture of its own
  int64_t from = 0;
  for (int64_t i = 0; i <= n; i++) {
    Shape s = { .kind = 0 };
    if (i < n) memcpy(&s, shapes + i * 64, 64);
    if (i < n && s.kind != 3) continue;
    if (i > from) [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:(NSUInteger)(i - from) baseInstance:(NSUInteger)from];
    from = i + 1;
    id<MTLTexture> t = i < n ? picture(s.uv0) : nil;
    if (!t) continue;
    [e setFragmentTexture:t atIndex:1];
    [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:1 baseInstance:(NSUInteger)i];
  }
  [e endEncoding];
  [cb addCompletedHandler:^(id<MTLCommandBuffer> c) { (void)c; dispatch_semaphore_signal(free_bufs); }];
  if (show) [cb presentDrawable:show];
  [cb commit];
  if (!show) [cb waitUntilCompleted];
}

void drawn_present(const uint8_t *shapes, int64_t n, int64_t ground, int64_t more) {
  @autoreleasepool {
    if (n >= 0) {
      id<CAMetalDrawable> d = [layer nextDrawable];
      if (d) draw(d.texture, d, shapes, n, ground, (double)d.texture.width / scale_, (double)d.texture.height / scale_, scale_);
    }
    if (more) {
      pthread_mutex_lock(&link_mu);
      asked = 1;
      int wake = !running;
      running = 1;
      pthread_mutex_unlock(&link_mu);
      if (wake) dispatch_async(dispatch_get_main_queue(), ^{ link_.paused = NO; });
    }
  }
}

// Which field has the keyboard, if any: its text, the bytes of it that are
// selected, and where its caret is, in it and in the window. `on` is 2 for a
// password's.
void drawn_editing(int64_t on, int64_t part, const char *text, int64_t from, int64_t to, int64_t caret, double x, double y, double tall) {
  (void)part;
  @autoreleasepool {
    NSString *s = @(text) ?: @"";
    dispatch_async(dispatch_get_main_queue(), ^{
      typing = on != 0;
      secret = on == 2;
      hush();
      field_text = s;
      NSUInteger a = units_of(s, from);
      field_part = NSMakeRange(a, units_of(s, to) - a);
      field_at = units_of(s, caret);
      field_caret = NSMakeRect(x, y, 1, tall);
      if ((!typing || (secret && !romans)) && composed) { composed = nil; [NSTextInputContext.currentInputContext discardMarkedText]; }
      if (typing && romans != secret) {
        romans = secret;
        app.view.inputContext.allowedInputSourceLocales = romans ? @[ NSAllRomanInputSourcesLocaleIdentifier ] : nil;
      }
      // the caret shows for a while after each change
      [blinks invalidate];
      blinks = typing ? [NSTimer scheduledTimerWithTimeInterval:0.53 target:app.view selector:@selector(blink:) userInfo:nil repeats:YES] : nil;
      [app.view.inputContext invalidateCharacterCoordinates];
    });
  }
}

// What a screen reader is told, as window.lmn packs it.
void drawn_outline(const uint8_t *b, int64_t len) {
  @autoreleasepool {
    NSData *d = [NSData dataWithBytes:b length:(NSUInteger)len];
    dispatch_async(dispatch_get_main_queue(), ^{
      const uint8_t *p = d.bytes, *end = p + d.length;
      NSMutableDictionary<NSNumber *, DrawnPart *> *was = [NSMutableDictionary dictionary];
      for (DrawnPart *k in parts) was[@(k.name_)] = k;
      NSMutableArray<DrawnPart *> *now = [NSMutableArray array], *said = [NSMutableArray array];
      DrawnPart *focus = nil;
      while (end - p >= 40) {
        uint32_t n[3], long_[3]; float r[4];
        memcpy(n, p, 12); memcpy(r, p + 12, 16); memcpy(long_, p + 28, 12);
        p += 40;
        if ((uint64_t)(end - p) < (uint64_t)long_[0] + long_[1] + (uint64_t)long_[2] * 4) break;
        NSString *title = [[NSString alloc] initWithBytes:p length:long_[0] encoding:NSUTF8StringEncoding] ?: @"";
        NSString *text = [[NSString alloc] initWithBytes:p + long_[0] length:long_[1] encoding:NSUTF8StringEncoding] ?: @"";
        const uint8_t *value = p + long_[0], *starts = value + long_[1];
        NSMutableArray<NSNumber *> *lines = [NSMutableArray array];
        NSUInteger unit = 0;
        for (uint32_t i = 0, byte = 0; i < long_[2]; i++) {
          uint32_t start;
          memcpy(&start, starts + (size_t)i * 4, 4);
          for (; byte < start && byte < long_[1]; byte++) unit += (value[byte] & 0xc0) == 0x80 ? 0 : value[byte] >= 0xf0 ? 2 : 1;
          [lines addObject:@(unit)];
        }
        p = starts + (size_t)long_[2] * 4;
        DrawnPart *k = was[@(n[0])] ?: [[DrawnPart alloc] init];
        BOOL old = k.view != nil;
        if (old && (k.what != n[1] || ![k.text isEqual:text] || (n[1] == P_LABEL && ![k.title isEqual:title]))) [said addObject:k];
        if (n[2] && !k.focused) focus = k;
        k.name_ = n[0]; k.what = n[1]; k.focused = n[2] != 0;
        k.place = NSMakeRect(r[0], r[1], r[2], r[3]);
        k.title = title; k.text = text; k.lines = lines; k.view = app.view;
        [now addObject:k];
      }
      BOOL same = parts && [parts isEqualToArray:now];
      parts = now;
      if (!same) NSAccessibilityPostNotification(app.view, NSAccessibilityLayoutChangedNotification);
      for (DrawnPart *k in said) NSAccessibilityPostNotification(k, NSAccessibilityValueChangedNotification);
      if (focus) NSAccessibilityPostNotification(focus, NSAccessibilityFocusedUIElementChangedNotification);
    });
  }
}

void drawn_copy(const char *text) {
  @autoreleasepool {
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:@(text) ?: @"" forType:NSPasteboardTypeString];
  }
}

// The pointer is over text to edit, where it is a bar.
void drawn_pointer(int64_t bar) {
  dispatch_async(dispatch_get_main_queue(), ^{ bar_ = bar != 0; [bar_ ? NSCursor.IBeamCursor : NSCursor.arrowCursor set]; });
}

// The same frame drawn by the GPU into memory, RGBA: what the tests compare.
int32_t drawn_gpu_snap(const uint8_t *shapes, int64_t n, int64_t w, int64_t h, double scale, int64_t ground, uint8_t *out) {
  @autoreleasepool {
    if (!gpu_start()) return 2;
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:(NSUInteger)w height:(NSUInteger)h mipmapped:NO];
    t.usage = MTLTextureUsageRenderTarget;
    t.storageMode = MTLStorageModeShared;
    id<MTLTexture> to = [gpu newTextureWithDescriptor:t];
    draw(to, nil, shapes, n, ground, (double)w / scale, (double)h / scale, scale);
    [to getBytes:out bytesPerRow:(NSUInteger)w * 4 fromRegion:MTLRegionMake2D(0, 0, (NSUInteger)w, (NSUInteger)h) mipmapLevel:0];
    for (int64_t i = 0; i < w * h; i++) { uint8_t b = out[i * 4]; out[i * 4] = out[i * 4 + 2]; out[i * 4 + 2] = b; }
    return 0;
  }
}

void drawn_close(void) {}
