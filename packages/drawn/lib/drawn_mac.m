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

int64_t drawn_shape(const char *text, int64_t len, double size, int64_t weight, double scale, uint8_t *out, int64_t cap, double *width, double *up, double *down) {
  @autoreleasepool {
    pthread_mutex_lock(&sheet_mu);
    CTFontRef base = font_of(size, weight);
    *up = CTFontGetAscent(base); *down = CTFontGetDescent(base); *width = 0;
    NSString *str = [[NSString alloc] initWithBytes:text length:(NSUInteger)len encoding:NSUTF8StringEncoding] ?: @"";
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:str attributes:@{ (id)kCTFontAttributeName : (__bridge id)base }];
    CTLineRef line = CTLineCreateWithAttributedString((CFAttributedStringRef)as);
    *width = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    // where each UTF-16 unit is in the UTF-8 text
    NSUInteger units = str.length;
    uint32_t *at = malloc((units + 1) * sizeof *at);
    if (!at) abort();
    uint32_t b = 0;
    for (NSUInteger i = 0; i < units; i++) {
      unichar c = [str characterAtIndex:i];
      at[i] = b;
      b += c < 0x80 ? 1 : c < 0x800 ? 2 : CFStringIsSurrogateHighCharacter(c) ? 4 : CFStringIsSurrogateLowCharacter(c) ? 0 : 3;
    }
    int64_t n = 0;
    for (id r in (__bridge NSArray *)CTLineGetGlyphRuns(line)) {
      CTRunRef run = (__bridge CTRunRef)r;
      CTFontRef f = (CTFontRef)CFDictionaryGetValue(CTRunGetAttributes(run), kCTFontAttributeName);
      uint64_t id_ = font_id(f, size, scale);
      CFIndex count = CTRunGetGlyphCount(run);
      for (CFIndex i = 0; i < count; i++) {
        CGGlyph g; CGPoint p; CFIndex u;
        CTRunGetGlyphs(run, CFRangeMake(i, 1), &g);
        CTRunGetPositions(run, CFRangeMake(i, 1), &p);
        CTRunGetStringIndices(run, CFRangeMake(i, 1), &u);
        uint32_t sub = sub_of(p.x, scale);
        Slot *s = slot_of(id_, g, sub);
        if (!s->used) {
          CGRect box = CTFontGetBoundingRectsForGlyphs(f, kCTFontOrientationHorizontal, &g, NULL, 1);
          int x0 = (int)floor(box.origin.x * scale) - 1, y0 = (int)floor(box.origin.y * scale) - 1;
          int w = (int)ceil((box.origin.x + box.size.width) * scale) + 2 - x0, h = (int)ceil((box.origin.y + box.size.height) * scale) + 1 - y0, x, y;
          if (box.size.width > 0 && sheet_take(w, h, &x, &y)) {
            CGContextRef c = CGBitmapContextCreate(sheet + (size_t)y * SHEET + x, (size_t)w, (size_t)h, 8, SHEET, NULL, (CGBitmapInfo)kCGImageAlphaOnly);
            CGContextTranslateCTM(c, sub / 4.0 - x0, -y0);
            CGContextScaleCTM(c, scale, scale);
            CGPoint zero = CGPointZero;
            CTFontDrawGlyphs(f, &g, &zero, 1, c);
            CGContextRelease(c);
            s->x = (uint16_t)x; s->y = (uint16_t)y; s->w = (uint16_t)w; s->h = (uint16_t)h;
            s->left = (float)x0; s->top = (float)-(y0 + h);
          }
          s->used = 1; slots_n++;
        }
        if (n < cap) { Glyph o; glyph_put(&o, s, p.x, u < (CFIndex)units ? at[u] : b, scale); memcpy(out + n * 32, &o, 32); }
        n++;
      }
    }
    free(at);
    CFRelease(line);
    pthread_mutex_unlock(&sheet_mu);
    return n;
  }
}

// ---- drawing ----

static NSString *const shader = @"\
#include <metal_stdlib>\n\
using namespace metal;\n\
struct Shape { packed_float4 rect, clip; float radius, edge, blur, kind; uint fill, border, uv0, uv1; };\n\
struct V { float4 at [[position]]; float2 p, uv; float2 half_ [[flat]]; float4 clip [[flat]]; float4 how [[flat]]; float4 fill [[flat]], border [[flat]]; };\n\
vertex V v(uint i [[vertex_id]], uint n [[instance_id]], constant Shape *all [[buffer(0)]], constant float4 &win [[buffer(1)]]) {\n\
  constant Shape &s = all[n];\n\
  float2 c = float2(i & 1, i >> 1), at = float2(s.rect[0], s.rect[1]), size = float2(s.rect[2], s.rect[3]);\n\
  float out = s.kind == 1 ? 0 : s.kind == 2 ? s.blur * 1.5 : 1;\n\
  float2 p = at - out + c * (size + 2 * out);\n\
  V o;\n\
  o.at = float4(p.x / win.x * 2 - 1, 1 - p.y / win.y * 2, 0, 1);\n\
  o.p = (p - at - size / 2) * win.z; o.half_ = size / 2 * win.z;\n\
  o.uv = mix(float2(s.uv0 & 65535, s.uv0 >> 16), float2(s.uv1 & 65535, s.uv1 >> 16), c);\n\
  if (s.kind == 3) o.uv = float2(s.edge, s.blur);\n\
  o.clip = float4(s.clip) * win.z; o.how = float4(s.radius * win.z, s.edge * win.z, s.blur * win.z, s.kind);\n\
  o.fill = unpack_unorm4x8_to_float(s.fill); o.border = unpack_unorm4x8_to_float(s.border);\n\
  return o;\n\
}\n\
static float far(float2 p, float2 h, float r) { r = min(r, min(h.x, h.y)); float2 q = abs(p) - h + r; return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r; }\n\
fragment float4 f(V i [[stage_in]], texture2d<float> sheet [[texture(0)]], texture2d<float> pic [[texture(1)]]) {\n\
  if (i.at.x < i.clip.x || i.at.y < i.clip.y || i.at.x >= i.clip.z || i.at.y >= i.clip.w) discard_fragment();\n\
  constexpr sampler s(coord::pixel, filter::linear);\n\
  if (i.how.w == 3) {\n\
    constexpr sampler t(coord::normalized, filter::linear, mip_filter::linear, address::clamp_to_edge);\n\
    return pic.sample(t, i.uv + (i.p / i.half_ / 2 + 0.5) * (1 - 2 * i.uv)) * saturate(0.5 - far(i.p, i.half_, i.how.x)) * i.fill.a;\n\
  }\n\
  float a, b = 0;\n\
  if (i.how.w == 1) a = sheet.sample(s, i.uv).r;\n\
  else {\n\
    float d = far(i.p, i.half_, i.how.x);\n\
    if (i.how.w == 2) { float x = d / (i.how.z * 0.7); float t = 1 / (1 + 0.47047 * abs(x)); float e = 1 - t * (0.3480242 + t * (-0.0958798 + t * 0.7478556)) * exp(-x * x); a = 0.5 * (1 - sign(x) * e); }\n\
    else { float all = saturate(0.5 - d); a = i.how.y > 0 ? saturate(0.5 - d - i.how.y) : all; b = all - a; }\n\
  }\n\
  float fa = a * i.fill.a, ba = b * i.border.a;\n\
  return float4(i.fill.rgb * fa + i.border.rgb * ba, fa + ba);\n\
}\n";

typedef void (*Event)(int64_t, double, double, double, const char *);
static Event tell_;
// what is said is copied before this is back
static void tell(int what, double x, double y, double z) { tell_(what, x, y, z, ""); }
static void say(int what, double x, NSString *s) { tell_(what, x, 0, 0, s.UTF8String ?: ""); }
static NSString *name_;
static double want_w, want_h;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cv = PTHREAD_COND_INITIALIZER;
static int wanted, opened, over;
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

enum { E_TICK = 0, E_POINTER, E_DOWN, E_UP, E_WHEEL, E_SIZE, E_LEFT, E_NEXT, E_BEFORE, E_CLOSE, E_TYPED, E_COMPOSED, E_GO, E_ERASE, E_ALL, E_COPY, E_CUT, E_UNDO, E_REDO, E_ENTER, E_BLINK, E_ESCAPE, E_PART, E_READING, E_CLICK, E_SHOW, E_SAY };

// The field that has the keyboard, as the program last told: for AppKit's
// thread only, as is all that follows.
static BOOL typing;
static NSString *field_text = @"";
static NSRange field_part;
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
@property(weak) DrawnView *view;
@end
enum { P_LABEL, P_BUTTON, P_OFF, P_ON, P_ENTRY, P_PASSWORD, P_PICTURE };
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
    case P_ENTRY: case P_PASSWORD: return self.text;
    default: return nil;
  }
}
- (void)setAccessibilityValue:(id)v { if ((self.what == P_ENTRY || self.what == P_PASSWORD) && [v isKindOfClass:NSString.class]) say(E_SAY, self.name_, v); }
- (BOOL)isAccessibilityFocused { return self.focused; }
- (void)setAccessibilityFocused:(BOOL)on { if (on && (self.what == P_ENTRY || self.what == P_PASSWORD)) tell(E_CLICK, self.name_, 0, 0); }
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
- (BOOL)isAccessibilitySelectorAllowed:(SEL)s {
  BOOL entry = self.what == P_ENTRY || self.what == P_PASSWORD;
  if (s == @selector(accessibilityPerformPress)) return self.what != P_LABEL && self.what != P_PICTURE;
  if (s == @selector(setAccessibilityValue:) || s == @selector(setAccessibilityFocused:)) return entry;
  if (s == @selector(accessibilitySelectedTextRange) || s == @selector(setAccessibilitySelectedTextRange:) || s == @selector(accessibilitySelectedText) || s == @selector(accessibilityNumberOfCharacters) || s == @selector(accessibilityVisibleCharacterRange) || s == @selector(accessibilityStringForRange:)) return entry;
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
  // which key it is, how far it goes (letter, word, line), and which way
  static NSDictionary<NSString *, NSArray<NSNumber *> *> *all;
  if (!all) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    NSArray *moves = @[
      @[@"moveLeft", @0, @1], @[@"moveBackward", @0, @1], @[@"moveRight", @0, @0], @[@"moveForward", @0, @0],
      @[@"moveWordLeft", @1, @1], @[@"moveWordBackward", @1, @1], @[@"moveWordRight", @1, @0], @[@"moveWordForward", @1, @0],
      @[@"moveToBeginningOfLine", @2, @1], @[@"moveToLeftEndOfLine", @2, @1], @[@"moveToBeginningOfParagraph", @2, @1], @[@"moveToBeginningOfDocument", @2, @1], @[@"moveUp", @2, @1],
      @[@"moveToEndOfLine", @2, @0], @[@"moveToRightEndOfLine", @2, @0], @[@"moveToEndOfParagraph", @2, @0], @[@"moveToEndOfDocument", @2, @0], @[@"moveDown", @2, @0],
    ];
    for (NSArray *m in moves) {
      d[[m[0] stringByAppendingString:@":"]] = @[@(E_GO), m[1], m[2], @0];
      d[[m[0] stringByAppendingString:@"AndModifySelection:"]] = @[@(E_GO), m[1], m[2], @1];
    }
    d[@"deleteBackward:"] = d[@"deleteBackwardByDecomposingPreviousCharacter:"] = @[@(E_ERASE), @0, @1, @0];
    d[@"deleteForward:"] = @[@(E_ERASE), @0, @0, @0];
    d[@"deleteWordBackward:"] = @[@(E_ERASE), @1, @1, @0];
    d[@"deleteWordForward:"] = @[@(E_ERASE), @1, @0, @0];
    d[@"deleteToBeginningOfLine:"] = d[@"deleteToBeginningOfParagraph:"] = @[@(E_ERASE), @2, @1, @0];
    d[@"deleteToEndOfLine:"] = d[@"deleteToEndOfParagraph:"] = @[@(E_ERASE), @2, @0, @0];
    d[@"insertNewline:"] = @[@(E_ENTER), @0, @0, @0];
    d[@"insertTab:"] = @[@(E_NEXT), @0, @0, @0];
    d[@"insertBacktab:"] = @[@(E_BEFORE), @0, @0, @0];
    d[@"cancelOperation:"] = @[@(E_ESCAPE), @0, @0, @0];
    all = d;
  }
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
  layer.device = gpu;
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
static void h_connect(int sandboxed) { (void)sandboxed; }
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
static int hooked;
__attribute__((constructor)) static void drawn_hook(void) {
  const Hooks **at = (const Hooks **)dlsym(RTLD_DEFAULT, "w_ui_hooks");
  if (at) { *at = &hooks; hooked = 1; }
}

static int gpu_start(void) {
  if (gpu) return 1;
  gpu = MTLCreateSystemDefaultDevice();
  if (!gpu) return 0;
  NSError *e = nil;
  id<MTLLibrary> lib = [gpu newLibraryWithSource:shader options:nil error:&e];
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
  if (!hooked) return 1;
  @autoreleasepool {
    if (!gpu_start()) return 2;
    name_ = @(title);
  }
  want_w = w; want_h = h; tell_ = event;
  pthread_mutex_lock(&mu);
  wanted = 1;
  pthread_cond_broadcast(&cv);
  while (!opened) pthread_cond_wait(&cv, &mu);
  pthread_mutex_unlock(&mu);
  return 0;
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
    t = (__bridge id<MTLTexture>)p->gpu;
    if (!t) {
      MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:(NSUInteger)p->w height:(NSUInteger)p->h mipmapped:YES];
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
// selected, and where its caret is. `on` is 2 for a password's.
void drawn_editing(int64_t on, const char *text, int64_t from, int64_t to, double x, double y, double tall) {
  @autoreleasepool {
    NSString *s = @(text) ?: @"";
    dispatch_async(dispatch_get_main_queue(), ^{
      typing = on != 0;
      secret = on == 2;
      hush();
      field_text = s;
      NSUInteger a = units_of(s, from);
      field_part = NSMakeRange(a, units_of(s, to) - a);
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
      while (end - p >= 36) {
        uint32_t n[3], long_[2]; float r[4];
        memcpy(n, p, 12); memcpy(r, p + 12, 16); memcpy(long_, p + 28, 8);
        p += 36;
        if ((uint64_t)(end - p) < (uint64_t)long_[0] + long_[1]) break;
        NSString *title = [[NSString alloc] initWithBytes:p length:long_[0] encoding:NSUTF8StringEncoding] ?: @"";
        NSString *text = [[NSString alloc] initWithBytes:p + long_[0] length:long_[1] encoding:NSUTF8StringEncoding] ?: @"";
        p += long_[0] + long_[1];
        DrawnPart *k = was[@(n[0])] ?: [[DrawnPart alloc] init];
        BOOL old = k.view != nil;
        if (old && (k.what != n[1] || ![k.text isEqual:text] || (n[1] == P_LABEL && ![k.title isEqual:title]))) [said addObject:k];
        if (n[2] && !k.focused) focus = k;
        k.name_ = n[0]; k.what = n[1]; k.focused = n[2] != 0;
        k.place = NSMakeRect(r[0], r[1], r[2], r[3]);
        k.title = title; k.text = text; k.view = app.view;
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
