// Decodes a video with FFmpeg's libraries, on a thread of its own. It opens no
// file and no address: the bytes of the video come from Limen, which is asked
// for them, so what may be read stays what its `Fs` allows.
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
#include <libswscale/swscale.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define AHEAD 4   // frames decoded before they are asked for
#define PIECE (256 * 1024)
// What video files are made of today. FFmpeg has hundreds more decoders, and a
// flaw in any would be ours: magicyuv had one in 2026 (CVE-2026-8461).
#define KINDS "h264,hevc,vp8,vp9,libvpx,libvpx-vp9,av1,libdav1d,mpeg4"
#define LARGEST 8192   // pixels a side

enum { ENDED = 0, FRAME = 1, WANTS = 2, FAILED = 3 };

typedef struct { uint8_t *px; double at; } Frame;

typedef struct {
  pthread_t thread;
  pthread_mutex_t mu;
  pthread_cond_t told, asks;   // the decoder waits for `told`, Limen for `asks`
  int stop, opened, ended, failed;
  char why[256];
  // the file
  int64_t size, pos;
  int wants;
  int64_t want_at, want_n, got_n;
  uint8_t piece[PIECE];
  // frames
  int64_t w, h;
  double fps, seconds;
  Frame q[AHEAD];
  int q_from, q_n;
  double seek;   // below 0: none asked for
} Video;

static int stopped(void *p) {
  Video *v = p;
  pthread_mutex_lock(&v->mu);
  int s = v->stop;
  pthread_mutex_unlock(&v->mu);
  return s;
}

static int read_piece(void *p, uint8_t *to, int n) {
  Video *v = p;
  if (v->pos >= v->size) return AVERROR_EOF;
  if (n > PIECE) n = PIECE;
  pthread_mutex_lock(&v->mu);
  v->want_at = v->pos; v->want_n = n; v->wants = 1;
  pthread_cond_signal(&v->asks);
  while (v->wants && !v->stop) pthread_cond_wait(&v->told, &v->mu);
  int64_t got = v->stop ? -1 : v->got_n;
  if (got > n) got = n;
  if (got > 0) memcpy(to, v->piece, (size_t)got);
  pthread_mutex_unlock(&v->mu);
  if (got < 0) return AVERROR(EIO);
  if (got == 0) return AVERROR_EOF;
  v->pos += got;
  return (int)got;
}

static int64_t seek_piece(void *p, int64_t to, int how) {
  Video *v = p;
  how &= ~AVSEEK_FORCE;
  if (how == AVSEEK_SIZE) return v->size;
  if (how == SEEK_CUR) to += v->pos;
  else if (how == SEEK_END) to += v->size;
  else if (how != SEEK_SET) return AVERROR(EINVAL);
  if (to < 0) return AVERROR(EINVAL);
  return v->pos = to;
}

// A playlist, or a file that names others, gets none of them.
static int open_none(AVFormatContext *f, AVIOContext **io, const char *url, int flags, AVDictionary **o) {
  (void)f; (void)io; (void)url; (void)flags; (void)o;
  return AVERROR(EPERM);
}

static void fail(Video *v, const char *what, int err) {
  char text[128] = "";
  if (err) av_strerror(err, text, sizeof text);
  pthread_mutex_lock(&v->mu);
  if (!v->failed) snprintf(v->why, sizeof v->why, "%s%s%s", what, err ? ": " : "", text);
  v->failed = 1;
  pthread_cond_signal(&v->asks);
  pthread_mutex_unlock(&v->mu);
}

static void keep(void *p, uint8_t *px) { (void)p; (void)px; }   // the queue owns its pixels

// Puts a frame in the queue, when there is room. 0 when it is not wanted any more.
static int put(Video *v, struct SwsContext **sws, const AVFrame *f, double at) {
  if (f->width != v->w || f->height != v->h) return 1;   // (a stream may change its size: not shown)
  pthread_mutex_lock(&v->mu);
  while (v->q_n == AHEAD && !v->stop && v->seek < 0) pthread_cond_wait(&v->told, &v->mu);
  int go = !v->stop && v->seek < 0;
  uint8_t *px = go ? v->q[(v->q_from + v->q_n) % AHEAD].px : NULL;
  pthread_mutex_unlock(&v->mu);
  if (!go) return 0;
  if (!*sws) {
    struct SwsContext *s = sws_alloc_context();
    if (!s) return 0;
    av_opt_set_int(s, "srcw", f->width, 0); av_opt_set_int(s, "srch", f->height, 0); av_opt_set_int(s, "src_format", f->format, 0);
    av_opt_set_int(s, "dstw", f->width, 0); av_opt_set_int(s, "dsth", f->height, 0); av_opt_set_int(s, "dst_format", AV_PIX_FMT_RGBA, 0);
    av_opt_set_int(s, "sws_flags", SWS_BILINEAR, 0);
    av_opt_set_int(s, "threads", 0, 0);
    if (sws_init_context(s, NULL, NULL) < 0) { sws_freeContext(s); fail(v, "video: pixels of a kind it can't show", 0); return 0; }
    int hd = f->colorspace == AVCOL_SPC_UNSPECIFIED ? f->height >= 720 : f->colorspace == AVCOL_SPC_BT709;
    const int *how = sws_getCoefficients(f->colorspace == AVCOL_SPC_BT2020_NCL ? SWS_CS_BT2020 : hd ? SWS_CS_ITU709 : SWS_CS_ITU601);
    sws_setColorspaceDetails(s, how, f->color_range == AVCOL_RANGE_JPEG, how, 1, 0, 1 << 16, 1 << 16);
    *sws = s;
  }
  AVFrame *to = av_frame_alloc();
  if (!to) return 0;
  to->width = f->width; to->height = f->height; to->format = AV_PIX_FMT_RGBA;
  to->data[0] = px; to->linesize[0] = (int)v->w * 4;
  to->buf[0] = av_buffer_create(px, (size_t)(v->w * v->h * 4), keep, NULL, 0);
  int err = to->buf[0] ? sws_scale_frame(*sws, to, f) : AVERROR(ENOMEM);
  av_frame_free(&to);
  if (err < 0) { fail(v, "video: pixels", err); return 0; }
  pthread_mutex_lock(&v->mu);
  if (v->seek < 0) {
    v->q[(v->q_from + v->q_n) % AHEAD].at = at;
    v->q_n++;
    pthread_cond_signal(&v->asks);
  }
  pthread_mutex_unlock(&v->mu);
  return 1;
}

static void *decode(void *p) {
  Video *v = p;
  AVFormatContext *in = avformat_alloc_context();
  uint8_t *buf = av_malloc(PIECE);
  AVIOContext *io = in && buf ? avio_alloc_context(buf, PIECE, 0, v, read_piece, NULL, seek_piece) : NULL;
  AVCodecContext *c = NULL;
  AVPacket *pkt = av_packet_alloc();
  AVFrame *f = av_frame_alloc();
  struct SwsContext *sws = NULL;
  AVDictionary *how = NULL;
  int err, from_input = 0;
  if (!io || !pkt || !f) { fail(v, "video: no memory", 0); goto out; }
  in->pb = io;
  in->flags |= AVFMT_FLAG_CUSTOM_IO;
  in->io_open = open_none;
  in->interrupt_callback = (AVIOInterruptCB){ stopped, v };
  av_dict_set(&how, "format_whitelist", "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,avi,mpegts,ogg", 0);
  av_dict_set(&how, "codec_whitelist", KINDS, 0);
  av_dict_set(&how, "protocol_whitelist", "", 0);
  err = avformat_open_input(&in, NULL, NULL, &how);
  av_dict_free(&how);
  if (err < 0) { fail(v, "video: not a video it knows", err); goto out; }
  from_input = 1;
  if ((err = avformat_find_stream_info(in, NULL)) < 0) { fail(v, "video: nothing to play", err); goto out; }
  const AVCodec *codec = NULL;
  int si = av_find_best_stream(in, AVMEDIA_TYPE_VIDEO, -1, -1, &codec, 0);
  if (si < 0 || !codec) { fail(v, "video: no pictures in it that it can decode", 0); goto out; }
  AVStream *st = in->streams[si];
  c = avcodec_alloc_context3(codec);
  if (!c) { fail(v, "video: no memory", 0); goto out; }
  avcodec_parameters_to_context(c, st->codecpar);
  c->thread_count = 0;
  av_opt_set(c, "codec_whitelist", KINDS, 0);
  if ((err = avcodec_open2(c, codec, NULL)) < 0) { fail(v, "video: decoder", err); goto out; }
  for (unsigned i = 0; i < in->nb_streams; i++) in->streams[i]->discard = (int)i == si ? AVDISCARD_DEFAULT : AVDISCARD_ALL;
  if (c->width < 1 || c->height < 1 || c->width > LARGEST || c->height > LARGEST) { fail(v, "video: too large, or without a size", 0); goto out; }
  double unit = av_q2d(st->time_base), first = st->start_time == AV_NOPTS_VALUE ? 0 : (double)st->start_time * unit;
  AVRational rate = av_guess_frame_rate(in, st, NULL);
  pthread_mutex_lock(&v->mu);
  v->w = c->width; v->h = c->height;
  v->fps = rate.den ? av_q2d(rate) : 0;
  v->seconds = in->duration == AV_NOPTS_VALUE ? 0 : (double)in->duration / AV_TIME_BASE;
  int full = 1;
  for (int i = 0; i < AHEAD; i++) if (!(v->q[i].px = av_malloc((size_t)(v->w * v->h * 4 + 64)))) full = 0;
  v->opened = full;
  pthread_cond_signal(&v->asks);
  pthread_mutex_unlock(&v->mu);
  if (!full) { fail(v, "video: no memory", 0); goto out; }
  double after = -1, last = -1;   // frames before `after` are only decoded
  for (;;) {
    pthread_mutex_lock(&v->mu);
    while (v->ended && !v->stop && v->seek < 0) pthread_cond_wait(&v->told, &v->mu);
    if (v->stop) { pthread_mutex_unlock(&v->mu); break; }
    double to = v->seek;
    if (to >= 0) { v->seek = -1; v->ended = 0; v->q_n = 0; }
    pthread_mutex_unlock(&v->mu);
    if (to >= 0) {
      if ((err = av_seek_frame(in, si, (int64_t)((to + first) / unit), AVSEEK_FLAG_BACKWARD)) < 0) { fail(v, "video: can't go there", err); break; }
      avcodec_flush_buffers(c);
      after = to; last = -1;
    }
    err = av_read_frame(in, pkt);
    int over = err < 0;
    if (over && err != AVERROR_EOF) { if (!stopped(v)) fail(v, "video: read", err); break; }
    if (!over && pkt->stream_index != si) { av_packet_unref(pkt); continue; }
    // (a broken packet is skipped, as players do)
    avcodec_send_packet(c, over ? NULL : pkt);
    av_packet_unref(pkt);
    while (avcodec_receive_frame(c, f) >= 0) {
      double at = f->best_effort_timestamp == AV_NOPTS_VALUE ? last + (v->fps > 0 ? 1 / v->fps : 0.04) : (double)f->best_effort_timestamp * unit - first;
      last = at;
      int go = at + 0.001 < after || put(v, &sws, f, at);
      av_frame_unref(f);
      if (!go) break;
    }
    if (over) {
      pthread_mutex_lock(&v->mu);
      if (v->seek < 0) { v->ended = 1; pthread_cond_signal(&v->asks); }
      pthread_mutex_unlock(&v->mu);
    }
    if (v->failed) break;
  }
out:
  sws_freeContext(sws);
  avcodec_free_context(&c);
  if (from_input) avformat_close_input(&in); else avformat_free_context(in);
  if (io) { av_freep(&io->buffer); avio_context_free(&io); } else av_free(buf);
  av_packet_free(&pkt);
  av_frame_free(&f);
  return NULL;
}

// A video is known by a number, and not by its address: a task that is
// cancelled leaves its call in here behind, which may come after the end.
static struct { Video *v; int users; } *all;
static int64_t all_n;
static pthread_mutex_t all_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t all_less = PTHREAD_COND_INITIALIZER;

static Video *use(int64_t id) {
  pthread_mutex_lock(&all_mu);
  Video *v = id > 0 && id <= all_n ? all[id - 1].v : NULL;
  if (v) all[id - 1].users++;
  pthread_mutex_unlock(&all_mu);
  return v;
}
static void used(int64_t id) {
  pthread_mutex_lock(&all_mu);
  all[id - 1].users--;
  pthread_cond_broadcast(&all_less);
  pthread_mutex_unlock(&all_mu);
}

int64_t video_open(int64_t size) {
  Video *v = calloc(1, sizeof *v);
  if (!v) return 0;
  av_log_set_level(AV_LOG_QUIET);
  v->size = size; v->seek = -1;
  pthread_mutex_init(&v->mu, NULL);
  pthread_cond_init(&v->told, NULL); pthread_cond_init(&v->asks, NULL);
  pthread_mutex_lock(&all_mu);
  void *more = realloc(all, (size_t)(all_n + 1) * sizeof *all);
  int64_t id = 0;
  if (more) {
    all = more;
    if (!pthread_create(&v->thread, NULL, decode, v)) { id = ++all_n; all[id - 1].v = v; all[id - 1].users = 0; }
  }
  pthread_mutex_unlock(&all_mu);
  if (!id) free(v);
  return id;
}

// Waits for what is next: a frame to take, a piece of the file it wants, the
// end, or a failure. With `first`, a frame is not waited for, only its size.
int32_t video_wait(int64_t id, int32_t first, int64_t *from, int64_t *n) {
  Video *v = use(id);
  *from = *n = 0;
  if (!v) return FAILED;
  pthread_mutex_lock(&v->mu);
  int what;
  for (;;) {
    if (v->failed || v->stop) what = FAILED;
    else if (v->wants) { what = WANTS; *from = v->want_at; *n = v->want_n; }
    else if (first ? v->opened : v->seek < 0 && v->q_n > 0) what = FRAME;
    else if (v->ended && v->seek < 0) what = ENDED;
    else { pthread_cond_wait(&v->asks, &v->mu); continue; }
    break;
  }
  pthread_mutex_unlock(&v->mu);
  used(id);
  return what;
}

// The piece it wanted; `len` is below 0 when it could not be read.
void video_give(int64_t id, const uint8_t *data, int64_t len) {
  Video *v = use(id);
  if (!v) return;
  pthread_mutex_lock(&v->mu);
  if (v->wants) {
    if (len > PIECE) len = PIECE;
    if (len > 0) memcpy(v->piece, data, (size_t)len);
    v->got_n = len; v->wants = 0;
    pthread_cond_signal(&v->told);
  }
  pthread_mutex_unlock(&v->mu);
  used(id);
}

// Copies the next frame out and gives the second it is for, or -1 when `cap` is
// too small or there is none.
double video_take(int64_t id, uint8_t *out, int64_t cap) {
  Video *v = use(id);
  if (!v) return -1;
  double at = -1;
  pthread_mutex_lock(&v->mu);
  // (the lock is held while it copies, so that a seek can't empty the queue)
  if (v->q_n > 0 && v->seek < 0 && cap >= v->w * v->h * 4) {
    memcpy(out, v->q[v->q_from].px, (size_t)(v->w * v->h * 4));
    at = v->q[v->q_from].at;
    v->q_from = (v->q_from + 1) % AHEAD; v->q_n--;
    pthread_cond_signal(&v->told);
  }
  pthread_mutex_unlock(&v->mu);
  used(id);
  return at;
}

void video_info(int64_t id, int64_t *w, int64_t *h, double *fps, double *seconds) {
  Video *v = use(id);
  *w = *h = 0; *fps = *seconds = 0;
  if (!v) return;
  pthread_mutex_lock(&v->mu);
  *w = v->w; *h = v->h; *fps = v->fps; *seconds = v->seconds;
  pthread_mutex_unlock(&v->mu);
  used(id);
}

const char *video_why(int64_t id) {
  Video *v = use(id);
  if (!v) return "video: closed";
  static _Thread_local char why[sizeof v->why];
  pthread_mutex_lock(&v->mu);
  memcpy(why, v->why, sizeof why);
  pthread_mutex_unlock(&v->mu);
  used(id);
  return why;
}

void video_seek(int64_t id, double to) {
  Video *v = use(id);
  if (!v) return;
  pthread_mutex_lock(&v->mu);
  v->seek = to > 0 ? to : 0;
  pthread_cond_signal(&v->told);
  pthread_mutex_unlock(&v->mu);
  used(id);
}

void video_close(int64_t id) {
  Video *v = use(id);
  if (!v) return;
  pthread_mutex_lock(&all_mu);
  all[id - 1].v = NULL;   // nobody new
  pthread_mutex_unlock(&all_mu);
  pthread_mutex_lock(&v->mu);
  v->stop = 1;
  pthread_cond_broadcast(&v->told); pthread_cond_broadcast(&v->asks);
  pthread_mutex_unlock(&v->mu);
  pthread_mutex_lock(&all_mu);
  while (all[id - 1].users > 1) pthread_cond_wait(&all_less, &all_mu);
  pthread_mutex_unlock(&all_mu);
  pthread_join(v->thread, NULL);
  for (int i = 0; i < AHEAD; i++) av_free(v->q[i].px);
  pthread_cond_destroy(&v->told); pthread_cond_destroy(&v->asks);
  pthread_mutex_destroy(&v->mu);
  free(v);
}
