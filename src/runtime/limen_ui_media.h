/* The std `ui` module's sound and film on Apple's systems, the part both
   backends share; it is pasted into limen_ui_mac.m and limen_ui_ios.m
   (selfhost/sources.lmn). The system decodes, with its hardware where it can,
   and plays; when each thing is shown and heard is the program's to say.

   A speaker or a decoder is a number, which is never used again. */
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>
#include <mach/mach_time.h>

static double ui_seconds(void) {
  static mach_timebase_info_data_t t;
  if (!t.denom) mach_timebase_info(&t);
  return (double)mach_absolute_time() * t.numer / t.denom / 1e9;
}

/* ---------- a speaker */

/* The queue plays UI_TURNS small buffers in turn, and each that was played is
   filled again from `ring`, or with silence when there is nothing in it. */
enum { UI_TURNS = 3 };
typedef struct {
  AudioQueueRef q;
  AudioQueueBufferRef turns[UI_TURNS];
  pthread_mutex_t mu;
  pthread_cond_t room;
  int refs, wide;                    /* wide: bytes for one moment, of every channel */
  bool started, held, closed;
  char *ring;
  size_t size, at, len;              /* in bytes */
  double rate, turn;                 /* turn: how many moments a buffer has */
  double taken, idle;                /* moments of the program's put in buffers, and of silence since */
  double when, stopped;              /* when a buffer was last filled, and when it was held */
  double last;                       /* what was heard at most, in moments */
} UiSpeaker;
static UiSpeaker **us_all;           /* under us_mu, with us_n */
static int64_t us_n;
static pthread_mutex_t us_mu = PTHREAD_MUTEX_INITIALIZER;

static void ui_speaker_drop(UiSpeaker *s) {
  pthread_mutex_lock(&us_mu);
  bool last = !--s->refs;
  pthread_mutex_unlock(&us_mu);
  if (!last) return;
  if (s->q) AudioQueueDispose(s->q, true);   /* with its buffers, and no call comes after */
  pthread_mutex_destroy(&s->mu);
  pthread_cond_destroy(&s->room);
  free(s->ring);
  free(s);
}
static UiSpeaker *ui_speaker_get(int64_t id) {
  pthread_mutex_lock(&us_mu);
  UiSpeaker *s = id >= 0 && id < us_n ? us_all[id] : NULL;
  if (s) s->refs++;
  pthread_mutex_unlock(&us_mu);
  return s;
}
static void ui_speaker_fill(void *own, AudioQueueRef q, AudioQueueBufferRef b) {
  UiSpeaker *s = own;
  pthread_mutex_lock(&s->mu);
  size_t want = b->mAudioDataBytesCapacity, n = s->len < want ? s->len : want, till = s->size - s->at;
  char *to = b->mAudioData;
  if (n <= till) memcpy(to, s->ring + s->at, n);
  else { memcpy(to, s->ring + s->at, till); memcpy(to + till, s->ring, n - till); }
  memset(to + n, 0, want - n);
  s->at = (s->at + n) % s->size;
  s->len -= n;
  s->taken += (double)(n / (size_t)s->wide);
  s->idle = n ? (double)((want - n) / (size_t)s->wide) : s->idle + s->turn;
  s->when = ui_seconds();
  b->mAudioDataByteSize = (UInt32)want;
  pthread_cond_broadcast(&s->room);
  bool closed = s->closed;
  pthread_mutex_unlock(&s->mu);
  if (!closed) AudioQueueEnqueueBuffer(q, b, 0, NULL);
}
int64_t limen_ui_speaker(int64_t rate, int64_t channels) {
  if (rate < 8000 || rate > 192000 || channels < 1 || channels > 2) return -1;
  UiSpeaker *s = calloc(1, sizeof *s);
  if (!s) abort();
  s->refs = 1;
  s->wide = (int)channels * 2;
  s->rate = (double)rate;
  s->turn = (double)(rate / 50);
  s->size = (size_t)(rate / 2) * (size_t)s->wide;
  s->ring = malloc(s->size);
  if (!s->ring) abort();
  pthread_mutex_init(&s->mu, NULL);
  pthread_cond_init(&s->room, NULL);
  AudioStreamBasicDescription as = { .mSampleRate = rate, .mFormatID = kAudioFormatLinearPCM, .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
    .mBytesPerPacket = (UInt32)s->wide, .mFramesPerPacket = 1, .mBytesPerFrame = (UInt32)s->wide, .mChannelsPerFrame = (UInt32)channels, .mBitsPerChannel = 16 };
  bool ok = !AudioQueueNewOutput(&as, ui_speaker_fill, s, NULL, NULL, 0, &s->q);
  for (int i = 0; ok && i < UI_TURNS; i++) ok = !AudioQueueAllocateBuffer(s->q, (UInt32)(s->turn * s->wide), &s->turns[i]);
  if (!ok) { ui_speaker_drop(s); return -1; }
  pthread_mutex_lock(&us_mu);
  us_all = realloc(us_all, sizeof *us_all * (size_t)(us_n + 1));
  if (!us_all) abort();
  us_all[us_n] = s;
  int64_t id = us_n++;
  pthread_mutex_unlock(&us_mu);
  return id;
}
/* Its first sound starts it, so that what waits to be heard is no silence. */
static int ui_speaker_start(UiSpeaker *s) {
  for (int i = 0; i < UI_TURNS; i++) ui_speaker_fill(s, s->q, s->turns[i]);
  return AudioQueueStart(s->q, NULL) == 0;
}
/* Waits until there is room for all of it: 0 when it will never be heard. */
int64_t limen_ui_speaker_play(int64_t id, const char *data, int64_t n) {
  UiSpeaker *s = ui_speaker_get(id);
  if (!s) return 0;
  size_t left = (size_t)n - (size_t)n % (size_t)s->wide;
  bool ok = true;
  pthread_mutex_lock(&s->mu);
  while (left && ok) {
    while (s->len == s->size && !s->closed) pthread_cond_wait(&s->room, &s->mu);
    if (s->closed) { ok = false; break; }
    size_t to = (s->at + s->len) % s->size, can = s->size - s->len, till = s->size - to;
    if (can > till) can = till;
    if (can > left) can = left;
    memcpy(s->ring + to, data, can);
    s->len += can;
    data += can;
    left -= can;
    if (!s->started && !s->held) {
      s->started = true;
      pthread_mutex_unlock(&s->mu);
      ok = ui_speaker_start(s);
      pthread_mutex_lock(&s->mu);
    }
  }
  pthread_mutex_unlock(&s->mu);
  ui_speaker_drop(s);
  return ok;
}
/* How much of what it was given has been heard, in millionths of a second. The
   buffers that were filled are heard one after another, the last one after
   the UI_TURNS - 1 before it. */
int64_t limen_ui_speaker_heard(int64_t id) {
  UiSpeaker *s = ui_speaker_get(id);
  if (!s) return 0;
  pthread_mutex_lock(&s->mu);
  double x = 0;
  if (s->started) {
    double since = ((s->held ? s->stopped : ui_seconds()) - s->when) * s->rate;
    x = s->taken + s->idle - s->turn * UI_TURNS + (since < s->turn ? since : s->turn);
    if (x > s->taken) x = s->taken;
    if (x < s->last) x = s->last;
    s->last = x;
  }
  pthread_mutex_unlock(&s->mu);
  int64_t is = (int64_t)(x / s->rate * 1e6);
  ui_speaker_drop(s);
  return is;
}
void limen_ui_speaker_hold(int64_t id, int64_t yes) {
  UiSpeaker *s = ui_speaker_get(id);
  if (!s) return;
  pthread_mutex_lock(&s->mu);
  bool other = s->held != !!yes, started = s->started, start = other && !yes && !started && s->len;
  if (other) {
    s->held = !!yes;
    if (yes) s->stopped = ui_seconds();
    else s->when += ui_seconds() - s->stopped;
    if (start) s->started = true;
  }
  pthread_mutex_unlock(&s->mu);
  if (start) ui_speaker_start(s);
  else if (other && started) { if (yes) AudioQueuePause(s->q); else AudioQueueStart(s->q, NULL); }
  ui_speaker_drop(s);
}
void limen_ui_speaker_loud(int64_t id, int64_t thousandths) {
  UiSpeaker *s = ui_speaker_get(id);
  if (!s) return;
  AudioQueueSetParameter(s->q, kAudioQueueParam_Volume, (Float32)(thousandths < 0 ? 0 : thousandths > 1000 ? 1000 : thousandths) / 1000);
  ui_speaker_drop(s);
}
/* Nothing it was given is to be heard any more, and it counts from 0 again. */
void limen_ui_speaker_hush(int64_t id) {
  UiSpeaker *s = ui_speaker_get(id);
  if (!s) return;
  pthread_mutex_lock(&s->mu);
  s->at = s->len = 0;
  s->taken = s->idle = s->last = 0;
  pthread_cond_broadcast(&s->room);
  pthread_mutex_unlock(&s->mu);
  ui_speaker_drop(s);
}
void limen_ui_speaker_close(int64_t id) {
  pthread_mutex_lock(&us_mu);
  UiSpeaker *s = id >= 0 && id < us_n ? us_all[id] : NULL;
  if (s) us_all[id] = NULL;
  pthread_mutex_unlock(&us_mu);
  if (!s) return;
  pthread_mutex_lock(&s->mu);
  s->closed = true;
  pthread_cond_broadcast(&s->room);
  pthread_mutex_unlock(&s->mu);
  AudioQueueStop(s->q, true);
  ui_speaker_drop(s);
}

/* ---------- decoders */

typedef struct {
  pthread_mutex_t mu;                /* one piece at a time */
  int refs;
  VTDecompressionSessionRef film;
  CMVideoFormatDescriptionRef about;
  CVPixelBufferRef got;
  AudioConverterRef sound;
  AudioStreamBasicDescription in, out;
  const char *piece;                 /* while one is decoded */
  int64_t size;
  AudioStreamPacketDescription packet;
  char *made;                        /* what the last one gave */
  size_t len, room;
} UiDecoder;
static UiDecoder **ud_all;           /* under us_mu too, with ud_n */
static int64_t ud_n;

static void ui_decoder_drop(UiDecoder *d) {
  pthread_mutex_lock(&us_mu);
  bool last = !--d->refs;
  pthread_mutex_unlock(&us_mu);
  if (!last) return;
  if (d->film) { VTDecompressionSessionInvalidate(d->film); CFRelease(d->film); }
  if (d->about) CFRelease(d->about);
  if (d->got) CVPixelBufferRelease(d->got);
  if (d->sound) AudioConverterDispose(d->sound);
  pthread_mutex_destroy(&d->mu);
  free(d->made);
  free(d);
}
static UiDecoder *ui_decoder_get(int64_t id) {
  pthread_mutex_lock(&us_mu);
  UiDecoder *d = id >= 0 && id < ud_n ? ud_all[id] : NULL;
  if (d) d->refs++;
  pthread_mutex_unlock(&us_mu);
  return d;
}
static int64_t ui_decoder_keep(UiDecoder *d) {
  pthread_mutex_lock(&us_mu);
  ud_all = realloc(ud_all, sizeof *ud_all * (size_t)(ud_n + 1));
  if (!ud_all) abort();
  ud_all[ud_n] = d;
  int64_t id = ud_n++;
  pthread_mutex_unlock(&us_mu);
  return id;
}
static UiDecoder *ui_decoder_new(void) {
  UiDecoder *d = calloc(1, sizeof *d);
  if (!d) abort();
  d->refs = 1;
  pthread_mutex_init(&d->mu, NULL);
  return d;
}
void limen_ui_decoder_close(int64_t id) {
  pthread_mutex_lock(&us_mu);
  UiDecoder *d = id >= 0 && id < ud_n ? ud_all[id] : NULL;
  if (d) ud_all[id] = NULL;
  pthread_mutex_unlock(&us_mu);
  if (d) ui_decoder_drop(d);
}
static void ui_film_got(void *own, void *of, OSStatus bad, VTDecodeInfoFlags how, CVImageBufferRef image, CMTime at, CMTime lasts) {
  UiDecoder *d = own;
  if (!bad && image && !d->got) d->got = CVPixelBufferRetain(image);
}
static bool ui_film_open(UiDecoder *d) {
  NSDictionary *as = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA), (id)kCVPixelBufferIOSurfacePropertiesKey: @{} };
  VTDecompressionOutputCallbackRecord to = { ui_film_got, d };
  return !VTDecompressionSessionCreate(NULL, d->about, NULL, (__bridge CFDictionaryRef)as, &to, &d->film);
}
/* `setup` is the part of an MP4 file that says it: avcC, hvcC, vpcC or av1C. */
int64_t limen_ui_film_decoder(const char *codec, const char *setup, int64_t n, int64_t width, int64_t height) {
  @autoreleasepool {
    CMVideoCodecType kind;
    NSString *part;
    if (!strncmp(codec, "avc", 3)) { kind = kCMVideoCodecType_H264; part = @"avcC"; }
    else if (!strncmp(codec, "hvc1", 4) || !strncmp(codec, "hev1", 4)) { kind = kCMVideoCodecType_HEVC; part = @"hvcC"; }
    else if (!strncmp(codec, "vp09", 4)) { kind = 'vp09'; part = @"vpcC"; }
    else if (!strncmp(codec, "av01", 4)) { kind = 'av01'; part = @"av1C"; }
    else return -1;
    if (width < 1 || height < 1 || width > 16384 || height > 16384) return -1;
#if TARGET_OS_OSX
    if (kind == 'vp09') { if (@available(macOS 11.0, *)) VTRegisterSupplementalVideoDecoderIfAvailable(kind); }
#endif
    if ((kind == 'vp09' || kind == 'av01') && !VTIsHardwareDecodeSupported(kind)) return -1;
    UiDecoder *d = ui_decoder_new();
    NSDictionary *more = @{ (id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: @{ part: [NSData dataWithBytes:setup length:(NSUInteger)n] } };
    if (CMVideoFormatDescriptionCreate(NULL, kind, (int32_t)width, (int32_t)height, (__bridge CFDictionaryRef)more, &d->about) || !ui_film_open(d)) { ui_decoder_drop(d); return -1; }
    return ui_decoder_keep(d);
  }
}
static int64_t ui_photo_keep(void *is, double w, double h);
/* A photo of the picture that a piece is, -1 when it is broken, or -2 when it
   shows nothing by itself. */
int64_t limen_ui_decode_film(int64_t id, const char *data, int64_t n) {
  UiDecoder *d = ui_decoder_get(id);
  if (!d) return -1;
  pthread_mutex_lock(&d->mu);
  int64_t photo = -1;
  CMBlockBufferRef block = NULL;
  CMSampleBufferRef piece = NULL;
  size_t size = (size_t)n;
  if (d->film && n > 0 && !CMBlockBufferCreateWithMemoryBlock(NULL, NULL, size, NULL, NULL, 0, size, kCMBlockBufferAssureMemoryNowFlag, &block) && !CMBlockBufferReplaceDataBytes(data, block, 0, size)
      && !CMSampleBufferCreateReady(NULL, block, d->about, 1, 0, NULL, 1, &size, &piece)) {
    OSStatus bad = VTDecompressionSessionDecodeFrame(d->film, piece, 0, NULL, NULL);
    if (bad == kVTInvalidSessionErr) {   /* the system took it away, as when it slept: the next whole picture starts it anew */
      VTDecompressionSessionInvalidate(d->film);
      CFRelease(d->film);
      d->film = NULL;
      ui_film_open(d);
    }
    if (d->got) photo = ui_photo_keep(d->got, (double)CVPixelBufferGetWidth(d->got), (double)CVPixelBufferGetHeight(d->got));
    else if (!bad) photo = -2;
    d->got = NULL;
  }
  if (piece) CFRelease(piece);
  if (block) CFRelease(block);
  pthread_mutex_unlock(&d->mu);
  ui_decoder_drop(d);
  return photo;
}
/* What AudioToolbox wants to know of AAC: its setup as MPEG-4 wraps it. */
static NSData *ui_sound_wrapped(const char *setup, size_t n) {
  if (n > 100) return nil;
  unsigned char head[] = { 3, (unsigned char)(23 + n), 0, 0, 0, 4, (unsigned char)(15 + n), 0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5, (unsigned char)n }, tail[] = { 6, 1, 2 };
  NSMutableData *d = [NSMutableData dataWithBytes:head length:sizeof head];
  [d appendBytes:setup length:n];
  [d appendBytes:tail length:sizeof tail];
  return d;
}
int64_t limen_ui_sound_decoder(const char *codec, const char *setup, int64_t n, int64_t rate, int64_t channels) {
  @autoreleasepool {
    if (rate < 1 || rate > 192000 || channels < 1 || channels > 8) return -1;
    UiDecoder *d = ui_decoder_new();
    AudioStreamBasicDescription *in = &d->in;
    NSData *cookie = nil;
    in->mSampleRate = rate;
    in->mChannelsPerFrame = (UInt32)channels;
    if (!strncmp(codec, "mp4a.40.", 8)) {
      in->mFormatID = kAudioFormatMPEG4AAC;
      in->mFramesPerPacket = 1024;
      cookie = ui_sound_wrapped(setup, (size_t)n);
      /* which of its kinds it is, and how fast that is */
      AudioFormatInfo about = { *in, cookie.bytes, (UInt32)cookie.length };
      UInt32 size = 0;
      if (cookie && !AudioFormatGetPropertyInfo(kAudioFormatProperty_FormatList, sizeof about, &about, &size) && size >= sizeof(AudioFormatListItem)) {
        AudioFormatListItem *all = calloc(1, size);
        if (!all) abort();
        /* the first is the fullest */
        if (!AudioFormatGetProperty(kAudioFormatProperty_FormatList, sizeof about, &about, &size, all) && size >= sizeof *all) *in = all[0].mASBD;
        free(all);
      }
    } else if (!strcmp(codec, "mp3")) {
      in->mFormatID = kAudioFormatMPEGLayer3;
      in->mFramesPerPacket = rate < 32000 ? 576 : 1152;
    } else if (!strcmp(codec, "opus")) {
      in->mFormatID = kAudioFormatOpus;
      in->mFramesPerPacket = 960;
    } else if (!strcmp(codec, "flac")) {
      in->mFormatID = kAudioFormatFLAC;
      in->mFramesPerPacket = n >= 8 ? (UInt32)((unsigned char)setup[6] << 8 | (unsigned char)setup[7]) : 4096;
      cookie = [NSData dataWithBytes:setup length:(NSUInteger)n];
    } else { ui_decoder_drop(d); return -1; }
    UInt32 wide = 2 * in->mChannelsPerFrame;
    d->out = (AudioStreamBasicDescription){ .mSampleRate = in->mSampleRate, .mFormatID = kAudioFormatLinearPCM, .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
      .mBytesPerPacket = wide, .mFramesPerPacket = 1, .mBytesPerFrame = wide, .mChannelsPerFrame = in->mChannelsPerFrame, .mBitsPerChannel = 16 };
    if (AudioConverterNew(in, &d->out, &d->sound)) { ui_decoder_drop(d); return -1; }
    if (cookie.length) AudioConverterSetProperty(d->sound, kAudioConverterDecompressionMagicCookie, (UInt32)cookie.length, cookie.bytes);
    return ui_decoder_keep(d);
  }
}
/* What it gives: 0 its rate, 1 its channels, two at most. */
int64_t limen_ui_sound_says(int64_t id, int64_t what) {
  UiDecoder *d = ui_decoder_get(id);
  if (!d) return 0;
  int64_t x = what ? (d->out.mChannelsPerFrame > 2 ? 2 : (int64_t)d->out.mChannelsPerFrame) : (int64_t)d->out.mSampleRate;
  ui_decoder_drop(d);
  return x;
}
enum { UI_NO_MORE = 'more' };
static OSStatus ui_sound_wants(AudioConverterRef c, UInt32 *packets, AudioBufferList *to, AudioStreamPacketDescription **about, void *own) {
  UiDecoder *d = own;
  if (!d->piece) { *packets = 0; return UI_NO_MORE; }
  *packets = 1;
  to->mNumberBuffers = 1;
  to->mBuffers[0] = (AudioBuffer){ d->in.mChannelsPerFrame, (UInt32)d->size, (void *)d->piece };
  d->packet = (AudioStreamPacketDescription){ 0, 0, (UInt32)d->size };
  if (about) *about = &d->packet;
  d->piece = NULL;
  return noErr;
}
/* More channels than two, made two: the middle and those behind are in both,
   or on their side. The order is that of AAC: middle, left, right, then those
   behind, and the lowest last. */
static size_t ui_sound_folded(int16_t *s, size_t n, int channels) {
  for (size_t i = 0; i < n; i++) {
    const int16_t *f = s + i * (size_t)channels;
    double l = f[1] + 0.7 * f[0], r = f[2] + 0.7 * f[0];
    if (channels == 4) { l += 0.5 * f[3]; r += 0.5 * f[3]; }
    if (channels > 4) { l += 0.7 * f[3]; r += 0.7 * f[4]; }
    l *= 0.6; r *= 0.6;
    s[i * 2] = (int16_t)(l > 32767 ? 32767 : l < -32768 ? -32768 : l);
    s[i * 2 + 1] = (int16_t)(r > 32767 ? 32767 : r < -32768 ? -32768 : r);
  }
  return n * 4;
}
/* How many bytes of sound a piece is, for limen_ui_decoded to give, or -1 when
   it is broken. */
int64_t limen_ui_decode_sound(int64_t id, const char *data, int64_t n) {
  UiDecoder *d = ui_decoder_get(id);
  if (!d) return -1;
  pthread_mutex_lock(&d->mu);
  int64_t len = -1;
  if (d->sound && n > 0 && n < 1 << 24) {
    d->piece = data;
    d->size = n;
    d->len = 0;
    OSStatus bad = noErr;
    while (!bad) {
      UInt32 count = 4096;
      size_t want = d->len + (size_t)count * d->out.mBytesPerFrame;
      if (want > d->room) {
        d->made = realloc(d->made, want);
        if (!d->made) abort();
        d->room = want;
      }
      AudioBufferList to = { 1, { { d->out.mChannelsPerFrame, count * d->out.mBytesPerFrame, d->made + d->len } } };
      bad = AudioConverterFillComplexBuffer(d->sound, ui_sound_wants, d, &count, &to, NULL);
      if (bad && bad != UI_NO_MORE) break;
      d->len += (size_t)count * d->out.mBytesPerFrame;
      if (!count) break;
    }
    d->piece = NULL;
    if (!bad || bad == UI_NO_MORE) {
      if (d->out.mChannelsPerFrame > 2) d->len = ui_sound_folded((int16_t *)d->made, d->len / d->out.mBytesPerFrame, (int)d->out.mChannelsPerFrame);
      len = (int64_t)d->len;
    }
  }
  pthread_mutex_unlock(&d->mu);
  ui_decoder_drop(d);
  return len;
}
void limen_ui_decoded(int64_t id, char *to, int64_t n) {
  UiDecoder *d = ui_decoder_get(id);
  if (!d) return;
  pthread_mutex_lock(&d->mu);
  memcpy(to, d->made, (size_t)n < d->len ? (size_t)n : d->len);
  pthread_mutex_unlock(&d->mu);
  ui_decoder_drop(d);
}
/* The next piece is from elsewhere in the sound. */
void limen_ui_decoder_reset(int64_t id) {
  UiDecoder *d = ui_decoder_get(id);
  if (!d) return;
  pthread_mutex_lock(&d->mu);
  if (d->sound) AudioConverterReset(d->sound);
  pthread_mutex_unlock(&d->mu);
  ui_decoder_drop(d);
}
