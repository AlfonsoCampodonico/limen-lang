/* The std `ui` module's own fixed-width font, one that the program brings,
   for the backends on Apple's systems; it is pasted into limen_ui_mac.m and
   limen_ui_ios.m (selfhost/sources.lmn).

   A program gives the files' bytes before its window opens. Core Text makes
   descriptors of them for this process alone: nothing is installed, and no
   file is opened, so the sandbox has no part in it. */
#include <CoreText/CoreText.h>
static CTFontDescriptorRef uf_faces[4];   /* bold is 1, italic 2; under uf_mu */
static pthread_mutex_t uf_mu = PTHREAD_MUTEX_INITIALIZER;

/* How many faces the bytes hold; none when they are not a font. */
int64_t limen_ui_font(const uint8_t *from, int64_t n) {
  CFDataRef data = CFDataCreate(NULL, from, (CFIndex)n);
  if (!data) return 0;
  CFArrayRef all = CTFontManagerCreateFontDescriptorsFromData(data);
  CFRelease(data);
  if (!all) return 0;
  CFIndex count = CFArrayGetCount(all);
  pthread_mutex_lock(&uf_mu);
  for (CFIndex i = 0; i < count; i++) {
    CTFontDescriptorRef d = CFArrayGetValueAtIndex(all, i);
    CTFontRef f = CTFontCreateWithFontDescriptor(d, 12, NULL);
    CTFontSymbolicTraits t = CTFontGetSymbolicTraits(f);
    CFRelease(f);
    int face = (t & kCTFontTraitBold ? 1 : 0) | (t & kCTFontTraitItalic ? 2 : 0);
    CFRetain(d);
    if (uf_faces[face]) CFRelease(uf_faces[face]);
    uf_faces[face] = d;
  }
  pthread_mutex_unlock(&uf_mu);
  CFRelease(all);
  return count;
}

/* The program's font so large, or NULL where it brought none with that face:
   then the system's is used. */
static CTFontRef ui_own_font(double size, int face) {
  pthread_mutex_lock(&uf_mu);
  CTFontDescriptorRef d = uf_faces[face & 3];
  CTFontRef f = d ? CTFontCreateWithFontDescriptor(d, size, NULL) : NULL;
  pthread_mutex_unlock(&uf_mu);
  return f;
}
