// Where there is no player yet: each call says so. It lets a program that uses
// playback.lmn build, and run its tests, on Linux.
#include <stdint.h>

typedef void (*Tell)(int64_t what, double at, const char *why);
#define NO "no player on this system yet: macOS only"
void playback_open(const char *label, Tell t) { (void)label; t(2, 0, NO); }
const char *playback_set(const char *text, double at) { (void)text; (void)at; return NO; }
void playback_play(double rate) { (void)rate; }
void playback_seek(double to) { (void)to; }
const char *playback_probe(const char *path) { (void)path; return "{\"why\":\"" NO "\"}"; }
int64_t playback_still(const char *p, double at, double tall, uint8_t *out, int64_t cap) { (void)p; (void)at; (void)tall; (void)out; (void)cap; return 0; }
int32_t playback_frame(const char *p, double at, int64_t w, int64_t h, uint8_t *out, int64_t cap) { (void)p; (void)at; (void)w; (void)h; (void)out; (void)cap; return 0; }
int64_t playback_wave(const char *p, int64_t n, uint8_t *out) { (void)p; (void)n; (void)out; return -1; }
int64_t playback_mixed(const char *p, int64_t n, uint8_t *out) { (void)p; (void)n; (void)out; return -1; }
const char *playback_export(const char *p, const char *path) { (void)p; (void)path; return NO; }
double playback_exported(void) { return 0; }
void playback_stop_export(void) {}
