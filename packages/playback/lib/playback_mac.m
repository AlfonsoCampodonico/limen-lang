// The Mac's half of playback.lmn: AVFoundation decodes, mixes and shows a plan
// of clips, with its sound, in a view of the program's window. The system keeps
// sound and picture together: both follow the clock of the sound's device.
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <string.h>

// Times are in this many parts of a second: the length of a frame is a whole
// number of them at 24, 25, 30, 50 and 60 frames a second, and at 23.976,
// 29.97 and 59.94.
#define PARTS 180000
static CMTime at_second(double s) { return CMTimeMake(llround(s * PARTS), PARTS); }

enum { TICK = 0, ENDED = 1, FAILED = 2, READY = 3 };
typedef void (*Tell)(int64_t what, double at, const char *why);

// ---- a file ----

static const char *kept(NSString *s) {
  static _Thread_local char *last;
  free(last);
  return last = strdup(s.UTF8String ?: "");
}
static NSString *json(NSDictionary *d) {
  NSData *b = [NSJSONSerialization dataWithJSONObject:d options:NSJSONWritingSortedKeys error:nil];
  return [[NSString alloc] initWithData:b encoding:NSUTF8StringEncoding];
}
static NSString *said(NSError *e, NSString *otherwise) {
  NSString *why = e.localizedFailureReason ? [NSString stringWithFormat:@"%@ %@", e.localizedDescription, e.localizedFailureReason] : e.localizedDescription;
  return why ?: otherwise;
}

// A file's asset, once it knows its tracks and how long it is. Each is kept,
// because a timeline has many clips of one file, and asks for it again at each
// change. A file that was written since is read anew.
static AVURLAsset *asset_of(NSString *path, NSError **err) {
  static NSMutableDictionary<NSString *, NSArray *> *all;
  static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
  NSDictionary *is = [NSFileManager.defaultManager attributesOfItemAtPath:path error:err];
  if (!is) return nil;
  NSArray *stamp = @[ is[NSFileModificationDate] ?: NSNull.null, is[NSFileSize] ?: @0 ];
  pthread_mutex_lock(&mu);
  if (!all) all = [NSMutableDictionary dictionary];
  NSArray *had = all[path];
  pthread_mutex_unlock(&mu);
  if (had && [had[1] isEqual:stamp]) return had[0];
  AVURLAsset *a = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:@{ AVURLAssetPreferPreciseDurationAndTimingKey : @YES }];
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  [a loadValuesAsynchronouslyForKeys:@[ @"tracks", @"duration" ] completionHandler:^{ dispatch_semaphore_signal(done); }];
  if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC))) return nil;
  if ([a statusOfValueForKey:@"tracks" error:err] != AVKeyValueStatusLoaded || [a statusOfValueForKey:@"duration" error:err] != AVKeyValueStatusLoaded) return nil;
  pthread_mutex_lock(&mu);
  all[path] = @[ a, stamp ];
  pthread_mutex_unlock(&mu);
  return a;
}
static AVAssetTrack *first(AVAsset *a, AVMediaType kind) { return [a tracksWithMediaType:kind].firstObject; }

// How large its pictures are once they are turned the way they were taken.
static CGRect upright(AVAssetTrack *t) { return CGRectApplyAffineTransform((CGRect){ CGPointZero, t.naturalSize }, t.preferredTransform); }

const char *playback_probe(const char *path) {
  @autoreleasepool {
    NSError *e = nil;
    AVURLAsset *a = asset_of(@(path), &e);
    if (!a) return kept(json(@{ @"why" : said(e, @"it took too long to open") }));
    AVAssetTrack *v = first(a, AVMediaTypeVideo), *s = first(a, AVMediaTypeAudio);
    if (!v && !s) return kept(json(@{ @"why" : @"there are no pictures and no sound in it" }));
    if (v && !v.isDecodable) return kept(json(@{ @"why" : @"macOS can't decode its pictures" }));
    CGRect r = v ? upright(v) : CGRectZero;
    double secs = CMTimeGetSeconds(a.duration);
    return kept(json(@{
      @"why" : @"", @"seconds" : @(isfinite(secs) ? secs : 0), @"width" : @(llround(CGRectGetWidth(r))), @"height" : @(llround(CGRectGetHeight(r))),
      @"fps" : @(v ? v.nominalFrameRate : 0), @"pictures" : @(v != nil), @"sound" : @(s != nil)
    }));
  }
}

// ---- a plan ----

@interface Plan : NSObject
@property AVMutableComposition *all;
@property AVMutableVideoComposition *look;   // nil without pictures
@property AVMutableAudioMix *mix;
@property double seconds;
@property NSArray<NSDictionary *> *titles;
@property CGSize size;
@end
@implementation Plan
@end

static double num(NSDictionary *d, NSString *k, double otherwise) { NSNumber *n = d[k]; return [n isKindOfClass:NSNumber.class] ? n.doubleValue : otherwise; }

// Puts each track's clips one after the other in a track of the composition.
// Clips of one track don't overlap, and come in order: the program sees to it.
static Plan *plan_of(NSString *text, NSString **why) {
  NSDictionary *d = [NSJSONSerialization JSONObjectWithData:[text dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
  if (![d isKindOfClass:NSDictionary.class]) { *why = @"the plan is no JSON"; return nil; }
  Plan *p = [[Plan alloc] init];
  p.all = [AVMutableComposition composition];
  p.mix = [AVMutableAudioMix audioMix];
  p.size = CGSizeMake(num(d, @"width", 1280), num(d, @"height", 720));
  p.titles = d[@"titles"] ?: @[];
  p.seconds = num(d, @"seconds", 0);
  CMTime end = at_second(p.seconds);
  NSError *e = nil;
  // every moment at which another set of clips is seen
  NSMutableSet<NSNumber *> *cuts = [NSMutableSet setWithObjects:@0, @(end.value), nil];
  NSMutableArray<NSArray *> *seen = [NSMutableArray array];   // track, clip, its source: from the bottom up
  for (NSArray *clips in d[@"pictures"]) {
    if (!clips.count) continue;
    AVMutableCompositionTrack *t = [p.all addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
    for (NSDictionary *c in clips) {
      AVURLAsset *a = asset_of(c[@"file"], &e);
      AVAssetTrack *v = a ? first(a, AVMediaTypeVideo) : nil;
      if (!v) { *why = [NSString stringWithFormat:@"%@: %@", [c[@"file"] lastPathComponent], said(e, @"no pictures in it")]; return nil; }
      CMTime at = at_second(num(c, @"at", 0)), from = at_second(num(c, @"from", 0)), to = at_second(num(c, @"to", 0));
      if (![t insertTimeRange:CMTimeRangeFromTimeToTime(from, to) ofTrack:v atTime:at error:&e]) { *why = said(e, @"a clip does not fit"); return nil; }
      [seen addObject:@[ t, c, v ]];
      [cuts addObject:@(at.value)];
      [cuts addObject:@(CMTimeAdd(at, CMTimeSubtract(to, from)).value)];
    }
  }
  NSMutableArray *volumes = [NSMutableArray array];
  for (NSArray *clips in d[@"sounds"]) {
    if (!clips.count) continue;
    AVMutableCompositionTrack *t = [p.all addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
    AVMutableAudioMixInputParameters *how = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:t];
    for (NSDictionary *c in clips) {
      AVURLAsset *a = asset_of(c[@"file"], &e);
      AVAssetTrack *s = a ? first(a, AVMediaTypeAudio) : nil;
      if (!s) { *why = [NSString stringWithFormat:@"%@: %@", [c[@"file"] lastPathComponent], said(e, @"no sound in it")]; return nil; }
      double at = num(c, @"at", 0), from = num(c, @"from", 0), to = num(c, @"to", 0), long_ = to - from;
      // a file's sound can be a little shorter than its pictures
      CMTimeRange has = s.timeRange, want = CMTimeRangeFromTimeToTime(at_second(from), at_second(to)), is = CMTimeRangeGetIntersection(has, want);
      if (CMTIMERANGE_IS_EMPTY(is)) continue;
      if (![t insertTimeRange:is ofTrack:s atTime:CMTimeAdd(at_second(at), CMTimeSubtract(is.start, want.start)) error:&e]) { *why = said(e, @"a clip does not fit"); return nil; }
      double loud = num(c, @"volume", 1), in = fmin(num(c, @"fade_in", 0), long_), out = fmin(num(c, @"fade_out", 0), long_ - in);
      if (in > 0) [how setVolumeRampFromStartVolume:0 toEndVolume:(float)loud timeRange:CMTimeRangeMake(at_second(at), at_second(in))];
      else [how setVolume:(float)loud atTime:at_second(at)];
      if (out > 0) [how setVolumeRampFromStartVolume:(float)loud toEndVolume:0 timeRange:CMTimeRangeMake(at_second(at + long_ - out), at_second(out))];
    }
    [volumes addObject:how];
  }
  p.mix.inputParameters = volumes;
  if (!seen.count) return p;
  AVMutableVideoComposition *look = [AVMutableVideoComposition videoComposition];
  look.renderSize = p.size;
  // the length of a frame, as a whole number of parts
  look.frameDuration = CMTimeMake(llround(PARTS / num(d, @"fps", 30)), PARTS);
  NSMutableArray *steps = [NSMutableArray array];
  NSArray<NSNumber *> *order = [cuts.allObjects sortedArrayUsingSelector:@selector(compare:)];
  for (NSUInteger i = 0; i + 1 < order.count; i++) {
    int64_t a = order[i].longLongValue, b = order[i + 1].longLongValue;
    if (a >= end.value) break;
    AVMutableVideoCompositionInstruction *step = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
    step.timeRange = CMTimeRangeFromTimeToTime(CMTimeMake(a, PARTS), CMTimeMake(MIN(b, end.value), PARTS));
    step.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    NSMutableArray *layers = [NSMutableArray array];
    for (NSArray *one in seen.reverseObjectEnumerator) {   // the top one first
      NSDictionary *c = one[1];
      int64_t at = at_second(num(c, @"at", 0)).value, till = at + at_second(num(c, @"to", 0)).value - at_second(num(c, @"from", 0)).value;
      if (at > a || till < b) continue;
      AVAssetTrack *v = one[2];
      AVMutableVideoCompositionLayerInstruction *l = [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:one[0]];
      // upright, then as large as its box
      CGRect r = upright(v);
      double x = num(c, @"x", 0), y = num(c, @"y", 0), w = num(c, @"w", p.size.width), h = num(c, @"h", p.size.height);
      CGAffineTransform m = CGAffineTransformConcat(v.preferredTransform, CGAffineTransformMakeTranslation(-CGRectGetMinX(r), -CGRectGetMinY(r)));
      m = CGAffineTransformConcat(m, CGAffineTransformMakeScale(w / CGRectGetWidth(r), h / CGRectGetHeight(r)));
      m = CGAffineTransformConcat(m, CGAffineTransformMakeTranslation(x, y));
      CMTime since = step.timeRange.start;
      [l setTransform:m atTime:since];
      // what is out of its place is cut off, in the file's own pixels
      NSArray<NSNumber *> *in = c[@"within"];
      if (in.count == 4) {
        CGRect most = CGRectMake(in[0].doubleValue, in[1].doubleValue, in[2].doubleValue, in[3].doubleValue);
        if (!CGRectContainsRect(most, CGRectMake(x, y, w, h))) [l setCropRectangle:CGRectApplyAffineTransform(most, CGAffineTransformInvert(m)) atTime:since];
      }
      // each fade is one straight line, of which a step may have a part
      double full = num(c, @"opacity", 1), rise = num(c, @"fade_in", 0) * PARTS, fall = num(c, @"fade_out", 0) * PARTS;
      double (^seen_at)(double) = ^double(double t) {
        return full * (rise > 0 ? fmin(1, fmax(0, (t - at) / rise)) : 1) * (fall > 0 ? fmin(1, fmax(0, (till - t) / fall)) : 1);
      };
      double stops[] = { a, at + rise, till - fall, MIN(b, end.value) };
      [l setOpacity:(float)seen_at(a) atTime:since];
      for (int k = 0; k < 3; k++) {
        double s0 = fmax(a, stops[k]), s1 = fmin(MIN(b, end.value), stops[k + 1]);
        if (s1 <= s0 || seen_at(s0) == seen_at(s1)) continue;
        [l setOpacityRampFromStartOpacity:(float)seen_at(s0) toEndOpacity:(float)seen_at(s1)
                                timeRange:CMTimeRangeFromTimeToTime(CMTimeMake(llround(s0), PARTS), CMTimeMake(llround(s1), PARTS))];
      }
      [layers addObject:l];
    }
    step.layerInstructions = layers;
    [steps addObject:step];
  }
  look.instructions = steps;
  p.look = look;
  return p;
}

// ---- the player ----

@interface PlaybackView : NSView
@property AVPlayerLayer *film;
@end
@implementation PlaybackView
- (NSView *)hitTest:(NSPoint)p { (void)p; return nil; }   // what is under it hears the pointer
- (BOOL)isAccessibilityElement { return NO; }
- (void)layout {
  [super layout];
  [CATransaction begin];
  CATransaction.disableActions = YES;
  self.film.frame = self.bounds;
  [CATransaction commit];
}
@end

// All on the main thread.
static AVPlayer *player;
static PlaybackView *view;
static NSString *place;
static Plan *plan;
static Tell tell;
static id ticks, ends, fails;
static float speed;          // what was asked for; 0 is a pause
static BOOL seeking;
static double wants = -1;    // where to go once the seek that runs is done

@interface Watch : NSObject
@end
@implementation Watch
- (void)observeValueForKeyPath:(NSString *)k ofObject:(id)o change:(NSDictionary *)c context:(void *)x {
  (void)k; (void)c; (void)x;
  AVPlayerItem *i = o;
  dispatch_async(dispatch_get_main_queue(), ^{
    if (i != player.currentItem) return;
    if (i.status == AVPlayerItemStatusFailed) tell(FAILED, 0, said(i.error, @"it can't be played").UTF8String);
    else if (i.status == AVPlayerItemStatusReadyToPlay) tell(READY, plan.seconds, "");
  });
}
@end
static Watch *watch;

static NSView *labelled(NSView *in, NSString *label) {
  if ([in.accessibilityLabel isEqual:label]) return in;
  for (NSView *k in in.subviews) { NSView *v = labelled(k, label); if (v) return v; }
  return nil;
}

// Lays the film over the widget that has this label, wherever it is now.
static void settle(int tries) {
  if (view.window || !place) return;
  NSView *under = nil;
  for (NSWindow *w in NSApp.windows) if ((under = labelled(w.contentView, place))) break;
  if (!under) {
    // the window may not have it yet
    if (tries > 0) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ settle(tries - 1); });
    return;
  }
  [view removeFromSuperview];
  view = [[PlaybackView alloc] initWithFrame:under.bounds];
  view.wantsLayer = YES;
  view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  view.film = [AVPlayerLayer playerLayerWithPlayer:player];
  view.film.videoGravity = AVLayerVideoGravityResizeAspect;
  view.film.frame = view.bounds;
  [view.layer addSublayer:view.film];
  [under addSubview:view];
}

static void start(Tell t) {
  tell = t;
  if (player) return;
  player = [[AVPlayer alloc] init];
  player.actionAtItemEnd = AVPlayerActionAtItemEndPause;
  player.automaticallyWaitsToMinimizeStalling = NO;   // the files are here
  watch = [[Watch alloc] init];
  ticks = [player addPeriodicTimeObserverForInterval:CMTimeMake(1, 30) queue:dispatch_get_main_queue() usingBlock:^(CMTime at) {
    if (!seeking && speed != 0) tell(TICK, CMTimeGetSeconds(at), "");
  }];
  ends = [NSNotificationCenter.defaultCenter addObserverForName:AVPlayerItemDidPlayToEndTimeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
    if (n.object != player.currentItem) return;
    speed = 0;
    tell(ENDED, CMTimeGetSeconds(player.currentTime), "");
  }];
  fails = [NSNotificationCenter.defaultCenter addObserverForName:AVPlayerItemFailedToPlayToEndTimeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
    if (n.object == player.currentItem) tell(FAILED, 0, said(n.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey], @"it stopped").UTF8String);
  }];
}

// One seek at a time, each to the very frame: while one runs, only the last
// place that was asked for is kept, so that a drag along the timeline shows
// what the machine can and never falls behind.
static void go(double to) {
  if (seeking) { wants = to; return; }
  seeking = YES; wants = -1;
  [player seekToTime:at_second(to) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL done) {
    (void)done;
    dispatch_async(dispatch_get_main_queue(), ^{
      seeking = NO;
      if (wants >= 0) go(wants);
      else if (speed != 0) player.rate = speed;
    });
  }];
}

void playback_open(const char *label, Tell t) {
  NSString *l = @(label);
  dispatch_async(dispatch_get_main_queue(), ^{ place = l; start(t); settle(100); });
}

// Gives the player another plan, at that second. NULL text is none; an empty
// answer is that it was taken.
const char *playback_set(const char *text, double at) {
  @autoreleasepool {
    NSString *why = nil;
    Plan *p = plan_of(@(text), &why);
    if (!p) return kept(why);
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!player) return;
      settle(100);
      // (with nothing in it, there is no item)
      if (player.currentItem) [player.currentItem removeObserver:watch forKeyPath:@"status"];
      plan = p;
      seeking = NO; wants = -1;
      if (!p.all.tracks.count) { speed = 0; [player replaceCurrentItemWithPlayerItem:nil]; return; }
      // (the composition is copied: the player reads it on threads of its own)
      AVPlayerItem *i = [AVPlayerItem playerItemWithAsset:[p.all copy]];
      if (p.look) i.videoComposition = p.look;
      i.audioMix = p.mix;
      [i addObserver:watch forKeyPath:@"status" options:0 context:NULL];
      [player replaceCurrentItemWithPlayerItem:i];
      go(at);
    });
    return kept(@"");
  }
}

void playback_play(double rate) {
  dispatch_async(dispatch_get_main_queue(), ^{
    speed = (float)rate;
    if (!seeking) player.rate = speed;
  });
}
void playback_seek(double to) { dispatch_async(dispatch_get_main_queue(), ^{ go(to); }); }

// ---- still pictures and sound, without a window ----

static int64_t png(CGImageRef i, uint8_t *out, int64_t cap) {
  NSBitmapImageRep *r = [[NSBitmapImageRep alloc] initWithCGImage:i];
  NSData *b = [r representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  if ((int64_t)b.length <= cap) memcpy(out, b.bytes, b.length);
  return (int64_t)b.length;
}
static CGImageRef still(AVAsset *a, AVVideoComposition *look, double at, double tall, BOOL exact) CF_RETURNS_RETAINED {
  AVAssetImageGenerator *g = [AVAssetImageGenerator assetImageGeneratorWithAsset:a];
  g.appliesPreferredTrackTransform = YES;
  if (look) g.videoComposition = look;
  if (tall > 0) g.maximumSize = CGSizeMake(0, tall);
  g.requestedTimeToleranceBefore = g.requestedTimeToleranceAfter = exact ? kCMTimeZero : CMTimeMake(1, 2);
  return [g copyCGImageAtTime:at_second(at) actualTime:NULL error:nil];
}

// A small PNG of a file near a second, `tall` pixels high: how many bytes it
// has, 0 for none, and `out` has it if there was room.
int64_t playback_still(const char *path, double at, double tall, uint8_t *out, int64_t cap) {
  @autoreleasepool {
    AVURLAsset *a = asset_of(@(path), nil);
    CGImageRef i = a ? still(a, nil, at, tall, NO) : NULL;
    if (!i) return 0;
    int64_t n = png(i, out, cap);
    CGImageRelease(i);
    return n;
  }
}

// The very frame that a plan has at a second, as the window shows it: `w` by
// `h` pixels of red, green, blue and 255, squeezed to that size. 1 when it is
// there.
int32_t playback_frame(const char *text, double at, int64_t w, int64_t h, uint8_t *out, int64_t cap) {
  if (w < 1 || h < 1 || w > 8192 || h > 8192 || cap < w * h * 4) return 0;
  @autoreleasepool {
    NSString *why = nil;
    Plan *p = plan_of(@(text), &why);
    CGImageRef i = p && p.look ? still(p.all, p.look, at, 0, YES) : NULL;
    if (!i) return 0;
    CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(out, (size_t)w, (size_t)h, 8, (size_t)w * 4, rgb, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    if (c) CGContextDrawImage(c, CGRectMake(0, 0, (double)w, (double)h), i);
    CGContextRelease(c);
    CGColorSpaceRelease(rgb);
    CGImageRelease(i);
    return c != NULL;
  }
}

// The loudest of each of `n` equal parts of the sound, 0 to 255, over all of
// its channels. The number of parts filled in, or -1.
static int64_t peaks(AVAssetReaderOutput *o, AVAsset *a, double seconds, int64_t n, uint8_t *out) {
  NSError *e = nil;
  AVAssetReader *r = [AVAssetReader assetReaderWithAsset:a error:&e];
  if (!r || ![r canAddOutput:o]) return -1;
  [r addOutput:o];
  if (![r startReading]) return -1;
  memset(out, 0, (size_t)n);
  double each = seconds * 22050 / (double)n;
  CMSampleBufferRef b;
  while ((b = [o copyNextSampleBuffer])) {
    int64_t i = llround(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(b)) * 22050);
    CMBlockBufferRef d = CMSampleBufferGetDataBuffer(b);
    size_t len = 0;
    char *px = NULL;
    if (d && CMBlockBufferGetDataPointer(d, 0, NULL, &len, &px) == noErr && len == CMBlockBufferGetDataLength(d)) {
      const int16_t *s = (const int16_t *)px;
      for (size_t k = 0; k < len / 2; k++, i++) {
        int64_t at = each > 0 ? (int64_t)((double)i / each) : 0;
        int v = abs(s[k]) >> 7;
        if (at >= 0 && at < n && v > out[at]) out[at] = (uint8_t)(v > 255 ? 255 : v);
      }
    }
    CFRelease(b);
  }
  return r.status == AVAssetReaderStatusCompleted ? n : -1;
}
static NSDictionary *plain(void) {
  return @{ AVFormatIDKey : @(kAudioFormatLinearPCM), AVSampleRateKey : @22050, AVNumberOfChannelsKey : @1, AVLinearPCMBitDepthKey : @16,
            AVLinearPCMIsFloatKey : @NO, AVLinearPCMIsBigEndianKey : @NO, AVLinearPCMIsNonInterleaved : @NO };
}

int64_t playback_wave(const char *path, int64_t n, uint8_t *out) {
  @autoreleasepool {
    AVURLAsset *a = asset_of(@(path), nil);
    AVAssetTrack *s = a ? first(a, AVMediaTypeAudio) : nil;
    if (!s || n < 1) return -1;
    return peaks([AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:s outputSettings:plain()], a, CMTimeGetSeconds(a.duration), n, out);
  }
}

// The same of what a plan sounds like, with its volumes and fades.
int64_t playback_mixed(const char *text, int64_t n, uint8_t *out) {
  @autoreleasepool {
    NSString *why = nil;
    Plan *p = plan_of(@(text), &why);
    NSArray *all = p ? [p.all tracksWithMediaType:AVMediaTypeAudio] : @[];
    if (!all.count || n < 1) return -1;
    AVAssetReaderAudioMixOutput *o = [AVAssetReaderAudioMixOutput assetReaderAudioMixOutputWithAudioTracks:all audioSettings:plain()];
    o.audioMix = p.mix;
    return peaks(o, p.all, p.seconds, n, out);
  }
}

// ---- to a file ----

static pthread_mutex_t out_mu = PTHREAD_MUTEX_INITIALIZER;
static AVAssetExportSession *out_now;

// Writes the plan as MP4, H.264 and AAC, to a file that is not there. Empty
// when it is done, or else why it is not.
const char *playback_export(const char *text, const char *path) {
  @autoreleasepool {
    NSString *why = nil;
    Plan *p = plan_of(@(text), &why);
    if (!p) return kept(why);
    AVAssetExportSession *s = [AVAssetExportSession exportSessionWithAsset:p.all presetName:p.look ? AVAssetExportPresetHighestQuality : AVAssetExportPresetAppleM4A];
    if (!s) return kept(@"macOS can't export this film");
    NSURL *to = [NSURL fileURLWithPath:@(path)];
    s.outputURL = to;
    s.outputFileType = p.look ? AVFileTypeMPEG4 : AVFileTypeAppleM4A;
    s.shouldOptimizeForNetworkUse = YES;   // it can be played while it is loaded
    if (p.look) s.videoComposition = p.look;
    s.audioMix = p.mix;
    pthread_mutex_lock(&out_mu);
    out_now = s;
    pthread_mutex_unlock(&out_mu);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [s exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    pthread_mutex_lock(&out_mu);
    out_now = nil;
    pthread_mutex_unlock(&out_mu);
    if (s.status == AVAssetExportSessionStatusCompleted) return kept(@"");
    [NSFileManager.defaultManager removeItemAtURL:to error:nil];
    return kept(s.status == AVAssetExportSessionStatusCancelled ? @"The export was stopped" : said(s.error, @"the export failed"));
  }
}
double playback_exported(void) {
  pthread_mutex_lock(&out_mu);
  double x = out_now ? out_now.progress : 0;
  pthread_mutex_unlock(&out_mu);
  return x;
}
void playback_stop_export(void) {
  pthread_mutex_lock(&out_mu);
  [out_now cancelExport];
  pthread_mutex_unlock(&out_mu);
}
